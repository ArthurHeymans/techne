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

/// A placement is an array. Everything else names its kind, so a new
/// request can never be read as a launch.
#[derive(serde::Deserialize)]
#[serde(untagged)]
enum Request {
    Place(u64, usize, Option<u64>, Tiles),
    Control(Control),
}
#[derive(serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum Control {
    Launch(Launch),
    Frame(usize),
    Intercept(Vec<(String, String)>),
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
    frames: Vec<Option<Tiles>>,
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
        cmd.args(["window", "--desktop-client"]).arg(s.outputs.len().to_string()).stdin(Stdio::from(OwnedFd::from(peer)));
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
            frames: vec![None; s.outputs.len()],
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
        let Some(mut base) = s.canvas(s.active) else { return Ok(true) };
        if (0..s.outputs.len()).any(|i| s.canvas(i).is_none()) {
            return Ok(true);
        }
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
        self.publish(base, s)?;
        let mut buf = [0u8; 65536];
        for _ in 0..16 {
            let n = match self.socket.recv(&mut buf) {
                Ok(n) => n,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) => return Err(e.into()),
            };
            if let Some(next) = self.receive(&buf[..n], base, s, guests)? {
                base = next;
            }
        }
        Ok(true)
    }
    /// Send the editor a new epoch when what it places has changed, and
    /// resend the pending one until the editor draws it.
    fn publish(&mut self, base: u64, s: &mut Scene) -> Result<()> {
        let apps = s.windows.iter().filter(|w| !w.base() && w.mapped).map(|w| (w.id, w.label())).collect();
        let current = Inventory { base, apps, size: s.size };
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
            self.frames.fill(None);
            let msg = json!({"epoch":self.epoch,"base":base,"apps":current.apps,"active":s.active,"outputs":s.outputs.len(),
                             "select":select,"view":view,"notice":notice});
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
        Ok(())
    }
    /// Handle one datagram from the editor. Return the new base canvas
    /// if the request moved the keyboard to another output.
    fn receive(&mut self, bytes: &[u8], base: u64, s: &mut Scene, guests: &mut Applications) -> Result<Option<u64>> {
        {
            let (epoch, index, focus, mut tiles) = match serde_json::from_slice(bytes) {
                Ok(Request::Place(epoch, index, focus, tiles)) => (epoch, index, focus, tiles),
                Ok(Request::Control(Control::Launch(launch))) => {
                    if let Err(e) = guests.launch(launch)
                        && self.notices.len() < 64
                    {
                        self.notices.push_back(e.to_string());
                    }
                    return Ok(None);
                }
                // Scheme picks the frame. The new base starts an epoch, and
                // that frame's reply restores the pane it had selected.
                // Publish it before reading another reply: those still
                // name the old base. A click on the old output is void.
                Ok(Request::Control(Control::Frame(frame))) => {
                    if frame != s.active
                        && let Some(canvas) = s.canvas(frame)
                    {
                        s.active = frame;
                        s.focused_view = None;
                        s.applied_epoch = None;
                        s.select = None;
                        self.selection = None;
                        s.focus(Some(canvas));
                        self.publish(canvas, s)?;
                        return Ok(Some(canvas));
                    }
                    return Ok(None);
                }
                Ok(Request::Control(Control::Intercept(intercept))) => {
                    s.set_intercept(&intercept);
                    return Ok(None);
                }
                Err(_) => return Ok(None),
            };
            if epoch != self.epoch || tiles.len() > 512 {
                return Ok(None);
            }
            let Some((_, screen)) = s.outputs.get(index) else { return Ok(None) };
            let mut placed = std::collections::HashSet::new();
            if !tiles.iter().all(|&(id, view, x, y, w, h)| {
                placed.insert(view)
                    && x >= 0
                    && y >= 0
                    && w > 0
                    && h > 0
                    && x <= screen.size.w - w
                    && y <= screen.size.h - h
                    && s.windows.iter().any(|win| win.id == id && !win.base() && win.mapped)
            }) {
                return Ok(None);
            }
            let selected = focus.and_then(|view| tiles.iter().find(|t| t.1 == view).map(|t| (t.0, view)));
            if focus.is_some() && selected.is_none() {
                return Ok(None);
            }
            for (_, _, x, y, _, _) in &mut tiles {
                *x += screen.loc.x;
                *y += screen.loc.y;
            }
            // Never replay cached keyboard focus: an inactive frame can
            // redraw while a prefix borrows the active frame's keyboard.
            if index == s.active {
                s.focused_view = selected.map(|(_, view)| view);
                s.focus(Some(selected.map_or(base, |(id, _)| id)));
            }
            // Only combine geometry from frames that drew this inventory.
            self.frames[index] = Some(tiles);
            if self.frames.iter().any(Option::is_none) {
                return Ok(None);
            }
            let tiles = self.frames.iter().flatten().flatten().copied().collect::<Vec<_>>();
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
                let current_primary = match w.placement {
                    Placement::Views { primary, .. } => Some(primary),
                    _ => None,
                };
                let best = views.iter().enumerate().fold(None::<(usize, u64)>, |best, (i, &(view, r))| {
                    let area = r.size.w as u64 * r.size.h as u64;
                    match best {
                        None => Some((i, area)),
                        Some((_, best_area)) if area > best_area || (area == best_area && Some(view) == current_primary) => Some((i, area)),
                        _ => best,
                    }
                });
                let (placement, rect) = if let Some((i, _)) = best {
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
                        w.configure(Some(w.id) == s.focus);
                    }
                }
                if let Placement::Views { primary, .. } = w.placement {
                    w.present(primary);
                } else {
                    w.presented = None;
                }
            }
            if changed {
                s.relayout();
            }
        }
        Ok(None)
    }
}
impl Drop for Supervisor {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
