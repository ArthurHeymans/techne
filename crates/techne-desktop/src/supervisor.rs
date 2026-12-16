//! One policy owner. Only its inherited socket can submit placements. A
//! replacement gets a fresh socket and a complete list of surviving guests.
use crate::{
    Wake,
    scene::{Bounds, Scene},
};
use anyhow::{Result, ensure};
use serde_json::json;
use smithay::reexports::calloop::{Interest, LoopHandle, Mode, PostAction, RegistrationToken, generic::Generic};
use std::{
    io,
    os::{fd::OwnedFd, unix::net::UnixDatagram},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};

type Tiles = Vec<(u64, i32, i32, i32, i32)>;

pub struct Supervisor {
    file: Option<PathBuf>,
    child: Child,
    socket: UnixDatagram,
    registration: RegistrationToken,
    epoch: u64,
    sent: Option<(Vec<u64>, i32, i32)>,
    retry: Option<Instant>,
    select: Option<u64>,
    started: Instant,
    failures: usize,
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
    for (name, src) in [("VK_DRIVER_FILES", "TECHNE_SOFTWARE_VULKAN_DRIVER"), ("FONTCONFIG_FILE", "TECHNE_HEADLESS_FONTCONFIG")] {
        if let Some(value) = std::env::var_os(src) {
            c.env(name, value);
        }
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
        let registration =
            handle.insert_source(Generic::new(socket.try_clone()?, Interest::READ, Mode::Level), |_, _, _| Ok(PostAction::Continue))?;
        let child = cmd.spawn()?;
        s.editor_pid = Some(child.id());
        s.applied_epoch = None;
        s.note("editor-start", u64::from(child.id()));
        Ok(Self {
            file,
            child,
            socket,
            registration,
            epoch: 0,
            sent: None,
            retry: None,
            select: None,
            started: Instant::now(),
            failures: 0,
        })
    }
    pub fn restart(&mut self) -> Result<()> {
        self.child.kill()?;
        Ok(())
    }
    pub fn dispatch(&mut self, dir: &Path, handle: &LoopHandle<'_, Wake>, s: &mut Scene) -> Result<bool> {
        if let Some(status) = self.child.try_wait()? {
            handle.remove(self.registration);
            if status.success() {
                return Ok(false);
            }
            let failures = if self.started.elapsed() < Duration::from_secs(10) { self.failures + 1 } else { 0 };
            ensure!(failures <= 3, "editor repeatedly exited: {status}");
            *self = Self::spawn(dir, self.file.clone(), handle, s)?;
            self.failures = failures;
        }
        let Some(base) = s.windows.iter().find(|w| w.base && w.mapped).map(|w| w.id) else { return Ok(true) };
        let ids: Vec<_> = s.windows.iter().filter(|w| !w.base && w.mapped).map(|w| w.id).collect();
        let current = (ids, s.size.w, s.size.h);
        if self.sent.as_ref() != Some(&current) || s.select.is_some() {
            self.epoch += 1;
            s.applied_epoch = None;
            self.select = s.select.take().or(s.focus.filter(|id| *id != base));
            self.sent = Some(current);
            self.retry = Some(Instant::now());
        }
        if self.retry.is_some_and(|at| Instant::now() >= at) {
            let apps = s.windows.iter().filter(|w| !w.base && w.mapped).map(|w| (w.id, w.label())).collect::<Vec<_>>();
            let msg = json!({"epoch":self.epoch,"apps":apps,"select":self.select}).to_string();
            ensure!(msg.len() < 65536, "too many desktop windows");
            // Retry an unacknowledged snapshot, never block Wayland on Lisp.
            let _ = self.socket.send(msg.as_bytes());
            self.retry = Some(Instant::now() + Duration::from_millis(500));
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
            if !tiles.iter().all(|&(id, x, y, w, h)| {
                x >= 0
                    && y >= 0
                    && w > 0
                    && h > 0
                    && x <= s.size.w - w
                    && y <= s.size.h - h
                    && s.windows.iter().any(|win| win.id == id && !win.base && win.mapped)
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
            if self.retry.take().is_some() {
                s.applied_epoch = Some(epoch);
                s.note("policy", epoch);
            }
            let mut changed = false;
            for w in s.windows.iter_mut().filter(|w| !w.base) {
                let tile = tiles.iter().find(|t| t.0 == w.id);
                changed |= w.visible != tile.is_some();
                w.visible = tile.is_some();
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
