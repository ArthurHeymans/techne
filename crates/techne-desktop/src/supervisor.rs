//! One policy owner. Only its inherited socket can submit placements. A
//! replacement gets a fresh socket and a complete list of surviving guests.
use crate::{
    Wake,
    applications::{Applications, Launch, Report, client_place},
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

type Tiles = Vec<(u64, u64, i32, i32, i32, i32)>;

#[derive(serde::Deserialize)]
#[serde(untagged)]
enum Request {
    Place(u64, u64, Tiles),
    Launch(Launch),
}

struct Pending {
    retry: Instant,
    bytes: Vec<u8>,
    notice: Option<String>,
}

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
    selection: Option<(u64, Option<u64>)>,
    sent: Option<Inventory>,
    pending: Option<Pending>,
    life: Life,
    notices: std::collections::VecDeque<String>,
}

#[derive(PartialEq)]
struct Inventory {
    base: u64,
    apps: Vec<(u64, String)>,
    size: crate::scene::Extent,
}

impl Supervisor {
    pub fn spawn(dir: &Path, file: Option<PathBuf>, handle: &LoopHandle<'_, Wake>, s: &mut Scene) -> Result<Self> {
        let (socket, peer) = UnixDatagram::pair()?;
        socket.set_nonblocking(true)?;
        let place = client_place(dir);
        let mut cmd = Command::new(std::env::current_exe()?);
        cmd.envs(place.environment).stdout(Stdio::null());
        for name in place.removed {
            cmd.env_remove(name);
        }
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
            selection: None,
            sent: None,
            pending: None,
            life: Life::Running { started: Instant::now(), failures: 0 },
            notices: Default::default(),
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
    pub fn dispatch(&mut self, dir: &Path, handle: &LoopHandle<'_, Wake>, s: &mut Scene, guests: &mut Applications) -> Result<bool> {
        if let Some(status) = self.child.try_wait()? {
            let failures = match self.life {
                Life::Backoff(until) if Instant::now() < until => return Ok(true),
                Life::Backoff(_) => 0,
                _ => {
                    handle.remove(self.registration);
                    s.cancel_deferred_keys();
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
                        // The layout belongs to the old editor, but unacknowledged
                        // launch failures still belong to this desktop.
                        replacement.notices = std::mem::take(&mut self.notices);
                        if let Some(notice) = self.pending.take().and_then(|p| p.notice) {
                            replacement.notices.push_front(notice);
                        }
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
        for result in guests.results.try_iter() {
            use techne_process::Exit;
            let notice = match result {
                Report::Started(pid) => {
                    s.note("launch", pid.into());
                    continue;
                }
                Report::Failed(error) => {
                    s.note("launch-error", 0);
                    error
                }
                Report::Exited(pid, status) => {
                    s.note("exit", pid.into());
                    match status {
                        Exit::Code(0) => continue,
                        Exit::Code(code) => format!("Desktop process {pid} exited with status {code}"),
                        Exit::Signal(signal) => format!("Desktop process {pid} stopped by signal {signal}"),
                    }
                }
            };
            if self.notices.len() < 64 {
                self.notices.push_back(notice);
            }
        }
        if self.sent.as_ref() != Some(&current) || s.select.is_some() || (self.pending.is_none() && !self.notices.is_empty()) {
            self.epoch += 1;
            s.applied_epoch = None;
            // A resize or a newly mapped application can supersede an
            // unacknowledged click. Keep the specific view until delivery.
            self.selection = s.select.take().or(self.selection);
            let (select, view) = match self.selection {
                Some((id, view)) => (Some(id), view),
                None => (s.focus.filter(|id| *id != base), None),
            };
            // Carry failures through superseding layouts until the editor
            // acknowledges the snapshot that contains them.
            let notice = self.pending.take().and_then(|p| p.notice).or_else(|| self.notices.pop_front());
            let msg = json!({"epoch":self.epoch,"base":base,"apps":current.apps,"select":select,"view":view,"notice":notice});
            self.sent = Some(current);
            self.pending = Some(Pending { retry: Instant::now(), bytes: serde_json::to_vec(&msg)?, notice });
        }
        if let Some(pending) = &mut self.pending
            && Instant::now() >= pending.retry
        {
            // Retry until the editor *draws* the epoch. Its input backlog
            // is bounded and may have dropped the first notification.
            let _ = self.socket.send(&pending.bytes);
            pending.retry = Instant::now() + Duration::from_millis(500);
        }
        let mut buf = [0u8; 65536];
        for _ in 0..16 {
            let n = match self.socket.recv(&mut buf) {
                Ok(n) => n,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) => return Err(e.into()),
            };
            let (epoch, focus, tiles) = match serde_json::from_slice(&buf[..n]) {
                Ok(Request::Place(epoch, focus, tiles)) => (epoch, focus, tiles),
                Ok(Request::Launch(launch)) => {
                    if let Err(e) = guests.launch(launch)
                        && self.notices.len() < 64
                    {
                        self.notices.push_back(e.to_string());
                    }
                    continue;
                }
                Err(_) => continue,
            };
            if epoch != self.epoch || tiles.len() > 512 {
                continue;
            }
            let mut placed = std::collections::HashSet::new();
            if !tiles.iter().all(|&(id, view, x, y, w, h)| {
                placed.insert(view)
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
                self.selection = None;
                s.applied_epoch = Some(epoch);
                s.note("policy", epoch);
            }
            let mut changed = false;
            for w in s.windows.iter_mut().filter(|w| !w.base()) {
                // A Wayland client can be configured at only one size. The
                // largest pane sets it, independently of keyboard focus.
                let mut views = tiles
                    .iter()
                    .filter(|t| t.0 == w.id)
                    .map(|&(_, view, x, y, width, height)| (view, Bounds::new((x, y).into(), (width, height).into())))
                    .collect::<Vec<_>>();
                let (placement, rect) = if let Some((i, _)) = views.iter().enumerate().max_by_key(|(_, (_, r))| r.size.w * r.size.h) {
                    let (primary, rect) = views.remove(i);
                    (Placement::Views { primary, copies: views }, rect)
                } else {
                    (Placement::Hidden, w.rect)
                };
                if w.placement != placement || w.rect != rect {
                    changed = true;
                    w.placement = placement;
                    w.rect = rect;
                    if w.visible() {
                        w.configure(w.id == target);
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
