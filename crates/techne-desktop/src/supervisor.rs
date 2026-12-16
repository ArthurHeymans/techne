//! One policy owner. Only its inherited socket can submit placements. A
//! replacement gets a fresh socket and a complete list of surviving guests.
use crate::{
    Wake,
    scene::{Bounds, Placement, Scene},
};
use anyhow::Result;
use serde_json::json;
use smithay::reexports::calloop::{Interest, LoopHandle, Mode, PostAction, RegistrationToken, generic::Generic};
use std::{
    io,
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::{
            net::{UnixDatagram, UnixStream},
            process::CommandExt,
        },
    },
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};

type Tiles = Vec<(u64, i32, i32, i32, i32)>;

enum Life {
    Running { started: Instant, failures: usize },
    RestartRequested,
    Backoff(Instant),
}

pub struct Supervisor {
    file: Option<PathBuf>,
    child: Child,
    socket: UnixDatagram,
    registration: RegistrationToken,
    epoch: u64,
    sent: Option<Inventory>,
    pending: Option<(Instant, Vec<u8>)>,
    life: Life,
}

#[derive(PartialEq)]
struct Inventory {
    base: u64,
    apps: Vec<(u64, String)>,
    size: crate::scene::Extent,
}

pub fn client(dir: &Path, program: impl AsRef<std::ffi::OsStr>) -> Command {
    let mut c = Command::new(program);
    c.env("XDG_RUNTIME_DIR", dir)
        .env("WAYLAND_DISPLAY", "wayland-0")
        .env_remove("WAYLAND_SOCKET")
        .env_remove("DISPLAY")
        .env_remove("SWAYSOCK")
        .stdin(Stdio::null())
        .stdout(Stdio::null());
    // Do not replace the user's fonts in a nested interactive desktop.
    // The headless owner sets FONTCONFIG_FILE before starting us.
    if let Some(value) = std::env::var_os("TECHNE_SOFTWARE_VULKAN_DRIVER") {
        c.env("VK_DRIVER_FILES", value);
    }
    c
}

impl Supervisor {
    pub fn spawn(dir: &Path, file: Option<PathBuf>, handle: &LoopHandle<'_, Wake>, s: &mut Scene) -> Result<Self> {
        let (socket, peer) = UnixDatagram::pair()?;
        socket.set_nonblocking(true)?;
        let mut cmd = client(dir, std::env::current_exe()?);
        cmd.args(["window", "--desktop-client"]).stdin(Stdio::from(OwnedFd::from(peer)));
        if let Some(path) = &file {
            cmd.arg(std::path::absolute(path)?);
        }
        let (server, client) = UnixStream::pair()?;
        s.connect_editor(server)?;
        cmd.env("WAYLAND_SOCKET", client.as_raw_fd().to_string());
        // SAFETY: only fcntl in the child after fork. The closure owns the
        // socket through exec; the parent never clears close-on-exec.
        unsafe {
            cmd.pre_exec(move || rustix::io::fcntl_setfd(&client, rustix::io::FdFlags::empty()).map_err(Into::into));
        }
        let registration =
            handle.insert_source(Generic::new(socket.try_clone()?, Interest::READ, Mode::Level), |_, _, _| Ok(PostAction::Continue))?;
        let child = cmd.spawn().inspect_err(|_| handle.remove(registration))?;
        s.managed = true;
        s.applied_epoch = None;
        s.note("editor-start", u64::from(child.id()));
        Ok(Self {
            file,
            child,
            socket,
            registration,
            epoch: 0,
            sent: None,
            pending: None,
            life: Life::Running { started: Instant::now(), failures: 0 },
        })
    }
    pub fn restart(&mut self) -> Result<()> {
        if let Life::Backoff(until) = &mut self.life {
            *until = Instant::now();
        } else {
            self.child.kill()?;
            self.life = Life::RestartRequested;
        }
        Ok(())
    }
    pub fn dispatch(&mut self, dir: &Path, handle: &LoopHandle<'_, Wake>, s: &mut Scene) -> Result<bool> {
        if let Some(status) = self.child.try_wait()? {
            let failures = match self.life {
                Life::Backoff(until) if Instant::now() < until => return Ok(true),
                Life::Backoff(_) => 0,
                _ => {
                    handle.remove(self.registration);
                    s.applied_epoch = None;
                    match self.life {
                        Life::Running { .. } if status.success() => return Ok(false),
                        Life::Running { started, failures } if started.elapsed() < Duration::from_secs(10) => failures + 1,
                        _ => 0,
                    }
                }
            };
            if failures <= 3 {
                match Self::spawn(dir, self.file.clone(), handle, s) {
                    Ok(mut replacement) => {
                        replacement.life = Life::Running { started: Instant::now(), failures };
                        *self = replacement;
                        return Ok(true);
                    }
                    Err(e) => eprintln!("could not restart editor: {e}"),
                }
            }
            // A broken build must never disconnect the other applications.
            self.life = Life::Backoff(Instant::now() + Duration::from_secs(10));
            s.note("editor-backoff", self.child.id().into());
            return Ok(true);
        }
        let Some(base) = s.windows.iter().find(|w| w.base() && w.mapped).map(|w| w.id) else { return Ok(true) };
        let apps = s.windows.iter().filter(|w| !w.base() && w.mapped).map(|w| (w.id, w.label())).collect();
        let current = Inventory { base, apps, size: s.size };
        if self.sent.as_ref() != Some(&current) || s.select.is_some() {
            self.epoch += 1;
            s.applied_epoch = None;
            let select = s.select.take().or(s.focus.filter(|id| *id != base));
            let msg = json!({"epoch":self.epoch,"base":base,"apps":current.apps,"select":select});
            self.sent = Some(current);
            self.pending = Some((Instant::now(), serde_json::to_vec(&msg)?));
        }
        if let Some((at, msg)) = &mut self.pending
            && Instant::now() >= *at
        {
            // Retry until the editor *draws* the epoch. Its input backlog
            // is bounded and may have dropped the first notification.
            let _ = self.socket.send(msg);
            *at = Instant::now() + Duration::from_millis(500);
        }
        let mut buf = [0u8; 65536];
        for _ in 0..16 {
            let n = match self.socket.recv(&mut buf) {
                Ok(n) => n,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) => return Err(e.into()),
            };
            let Ok((epoch, focus, tiles)) = serde_json::from_slice::<(u64, u64, Tiles)>(&buf[..n]) else { continue };
            if epoch != self.epoch || tiles.len() > s.windows.len() {
                continue;
            }
            let mut placed = std::collections::HashSet::new();
            if !tiles.iter().all(|&(id, x, y, w, h)| {
                placed.insert(id)
                    && x >= 0
                    && y >= 0
                    && w > 0
                    && h > 0
                    && x <= s.size.w - w
                    && y <= s.size.h - h
                    && s.windows.iter().any(|win| win.id == id && !win.base() && win.mapped)
            }) {
                continue;
            }
            let target = if focus == 0 {
                base
            } else if tiles.iter().any(|t| t.0 == focus) {
                focus
            } else {
                continue;
            };
            if self.pending.take().is_some() {
                s.applied_epoch = Some(epoch);
                s.note("policy", epoch);
            }
            let mut changed = false;
            for w in s.windows.iter_mut().filter(|w| !w.base()) {
                let tile = tiles.iter().find(|t| t.0 == w.id);
                let placement = if tile.is_some() { Placement::Tile } else { Placement::Hidden };
                changed |= w.placement != placement;
                w.placement = placement;
                if let Some(&(_, x, y, width, height)) = tile {
                    let rect = Bounds::new((x, y).into(), (width, height).into());
                    if w.rect != rect {
                        w.rect = rect;
                        w.configure(w.id == target);
                        changed = true;
                    }
                }
            }
            if changed {
                s.relayout();
            }
            s.focus(Some(target));
        }
        Ok(true)
    }
}
impl Drop for Supervisor {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
