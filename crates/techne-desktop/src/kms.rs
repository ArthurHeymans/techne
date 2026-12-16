//! A login seat. The session owns the devices, each scanout owns its own
//! swapchain, and only the active session can submit frames or deliver input.
use crate::{
    Wake,
    scene::{self, Bounds, Extent, Scene},
};
use anyhow::{Context, Result, bail, ensure};
use smithay::{
    backend::{
        allocator::{
            Fourcc,
            gbm::{GbmAllocator, GbmBufferFlags, GbmDevice},
        },
        drm::{DrmDevice, DrmDeviceFd, DrmEvent, GbmBufferedSurface},
        egl::{EGLContext, EGLDisplay},
        input::{AbsolutePositionEvent, ButtonState, InputEvent, KeyState, KeyboardKeyEvent, PointerButtonEvent, PointerMotionEvent},
        libinput::{LibinputInputBackend, LibinputSessionInterface},
        renderer::{Bind, gles::GlesRenderer},
        session::{Event as SessionEvent, Session, libseat::LibSeatSession},
    },
    reexports::{
        calloop::EventLoop,
        drm::control::{Device, Mode, ModeTypeFlags, connector, crtc},
        input::{Libinput, LibinputInterface},
    },
    utils::{Logical, Point, Transform},
};
use std::{
    cell::Cell,
    os::fd::OwnedFd,
    path::Path,
    rc::Rc,
    time::{Duration, Instant},
};
use techne_vm::{api::IntoValue, vm::Vm};

pub enum Event {
    Seat(SessionEvent),
    Drm(DrmEvent),
    Input(InputEvent<LibinputInputBackend>),
}

struct Scanout {
    connector: connector::Info,
    refresh: i32,
    surface: GbmBufferedSurface<GbmAllocator<DrmDeviceFd>, ()>,
    bounds: Bounds,
    flip: Flip,
}

// A successful modeset request is not a displayed frame. Only a flip
// completion on this CRTC makes its contents visible after a VT switch.
#[derive(Clone, Copy, PartialEq)]
enum Flip {
    Blank,
    FirstPending,
    Visible,
    UpdatePending,
}
impl Flip {
    fn pending(self) -> bool {
        matches!(self, Self::FirstPending | Self::UpdatePending)
    }
    fn visible(self) -> bool {
        matches!(self, Self::Visible | Self::UpdatePending)
    }
}

// A seat grant doesn't guarantee that either device has resumed. In
// particular, Smithay marks DRM active *before* resetting its state.
#[derive(Clone, Copy, PartialEq)]
enum Availability {
    Paused,
    Retry(Instant),
    Ready,
}
impl Availability {
    fn due(self) -> bool {
        matches!(self, Self::Retry(at) if Instant::now() >= at)
    }
    fn attempt(&mut self, name: &str, result: Result<()>) {
        *self = match result {
            Ok(()) => {
                eprintln!("techne: {name} resumed");
                Self::Ready
            }
            Err(e) => {
                eprintln!("techne: retrying {name} resume: {e:#}");
                Self::Retry(Instant::now() + Duration::from_millis(500))
            }
        };
    }
}

// libinput's udev backend ignores an individual device open error and
// reports success for the seat. Observe that failure at the seat boundary.
struct SeatOpener {
    seat: LibinputSessionInterface<LibSeatSession>,
    missed: Rc<Cell<bool>>,
}
impl LibinputInterface for SeatOpener {
    fn open_restricted(&mut self, path: &Path, flags: i32) -> Result<OwnedFd, i32> {
        let result = self.seat.open_restricted(path, flags);
        if result.is_err() {
            self.missed.set(true);
        }
        result
    }
    fn close_restricted(&mut self, fd: OwnedFd) {
        self.seat.close_restricted(fd);
    }
}

pub struct Console {
    scanout: Availability,
    devices: Availability,
    missed: Rc<Cell<bool>>,
    rescan: Option<Instant>,
    rescan_delay: Duration,
    heads: Vec<Scanout>,
    pub renderer: GlesRenderer,
    buttons: std::collections::HashSet<u32>,
    // Client delivery can be deferred while Scheme applies a selection.
    // VT switches must only consult keys physically held on the seat.
    keys: std::collections::HashSet<u32>,
    // Do not forward the tail of a chord begun while the screens were blank.
    blocked_chord: bool,
    device: DrmDevice,
    input: Libinput,
    session: LibSeatSession,
}

fn plan(device: &DrmDevice) -> Result<Vec<(connector::Info, crtc::Handle, Mode)>> {
    let resources = device.resource_handles()?;
    let mut connected = Vec::new();
    let mut routes = Vec::new();
    let mut preferred = Vec::new();
    let mut names = Vec::new();
    for &handle in resources.connectors() {
        let info = device.get_connector(handle, true)?;
        if info.state() != connector::State::Connected || info.modes().is_empty() {
            continue;
        }
        let mut choices = Vec::new();
        for &encoder in info.encoders() {
            let possible = resources.filter_crtcs(device.get_encoder(encoder)?.possible_crtcs());
            for (index, crtc) in resources.crtcs().iter().enumerate() {
                if possible.contains(crtc) && !choices.contains(&index) {
                    choices.push(index);
                }
            }
        }
        names.push(info.to_string());
        preferred.push(
            info.modes().iter().map(|m| m.mode_type().intersects(ModeTypeFlags::PREFERRED | ModeTypeFlags::USERDEF)).collect::<Vec<_>>(),
        );
        routes.push(choices);
        connected.push(info);
    }
    let order = std::env::var("TECHNE_OUTPUTS").ok().map_or_else(Vec::new, |s| s.split(',').map(str::to_owned).collect());
    // Run startup policy before taking over the connectors. Only indices
    // cross the VM boundary. No file descriptors or kernel ids escape.
    let mut vm = Vm::new();
    let result = (|| -> Result<_, techne_vm::vm::Error> {
        vm.eval_source("(import (techne monitors))")?;
        let args =
            [names.into_value(&mut vm)?, routes.clone().into_value(&mut vm)?, preferred.into_value(&mut vm)?, order.into_value(&mut vm)?];
        let value = vm.call_global("monitor-plan", &args)?;
        vm.get::<Vec<Vec<usize>>>(&value)
    })()
    .map_err(|e| anyhow::anyhow!("monitor-plan: {}", e.msg))?;
    ensure!((1..=8).contains(&result.len()), "expected 1 to 8 outputs");
    let mut seen = std::collections::HashSet::new();
    let mut assigned = std::collections::HashSet::new();
    result
        .iter()
        .map(|row| {
            let &[index, route, mode] = row.as_slice() else { bail!("invalid monitor plan") };
            ensure!(seen.insert(index), "duplicate connector");
            let output = connected.get(index).context("unknown connector")?;
            ensure!(routes[index].contains(&route) && assigned.insert(route), "invalid controller for {output}");
            let crtc = resources.crtcs()[route];
            Ok((output.clone(), crtc, *output.modes().get(mode).context("unknown mode")?))
        })
        .collect()
}

impl Console {
    pub fn open(path: &Path, events: &mut EventLoop<Wake>, screens: &mut Vec<Bounds>) -> Result<(Self, Extent)> {
        let (mut session, notifier) = LibSeatSession::new().context("open login seat")?;
        let handle = events.handle();
        handle.insert_source(notifier, |event, _, wake| wake.native.push(Event::Seat(event))).map_err(|e| e.error)?;
        let deadline = Instant::now() + Duration::from_secs(30);
        while !session.is_active() {
            ensure!(Instant::now() < deadline, "waiting for the login seat to become active");
            events.dispatch(Some(deadline.saturating_duration_since(Instant::now())), &mut Wake::default())?;
        }
        let fd = session
            .open(path, rustix::fs::OFlags::RDWR | rustix::fs::OFlags::CLOEXEC)
            .with_context(|| format!("open {}", path.display()))?;
        let fd = DrmDeviceFd::new(fd.into());
        let (mut device, notifier) = DrmDevice::new(fd.clone(), false)?;
        let layout = plan(&device)?;
        let gbm = GbmDevice::new(fd)?;
        // SAFETY: the display owns the GBM device, the context is fresh,
        // and this loop is its only user for the renderer's entire lifetime.
        let renderer = unsafe {
            let display = EGLDisplay::new(gbm.clone())?;
            GlesRenderer::new(EGLContext::new(&display)?)?
        };
        let formats = renderer.egl_context().dmabuf_render_formats().clone();
        let mut heads = Vec::new();
        let (mut width, mut height) = (0, 0);
        // Validate the entire layout before disabling any connector.
        for (_, _, mode) in &layout {
            let (w, h) = mode.size();
            screens.push(Bounds::new((width, 0).into(), scene::size(w.into(), h.into())?));
            width += i32::from(w);
            height = height.max(i32::from(h));
        }
        let size = scene::size(width, height)
            .with_context(|| format!("desktop {width}x{height} too large, select fewer monitors with TECHNE_OUTPUTS"))?;
        device.reset_state()?;
        for ((connector, crtc, mode), &bounds) in layout.into_iter().zip(screens.iter()) {
            let (w, h) = mode.size();
            let drm = device.create_surface(crtc, mode, &[connector.handle()])?;
            let allocator = GbmAllocator::new(gbm.clone(), GbmBufferFlags::RENDERING | GbmBufferFlags::SCANOUT);
            let surface = GbmBufferedSurface::new(drm, allocator, &[Fourcc::Xrgb8888, Fourcc::Argb8888], formats.clone())?;
            let refresh = smithay::output::Mode::from(mode).refresh;
            eprintln!("techne: {connector} {w}x{h} @ {:.3} Hz, x={}", f64::from(refresh) / 1000., bounds.loc.x);
            heads.push(Scanout { connector, refresh, surface, bounds, flip: Flip::Blank });
        }
        handle.insert_source(notifier, |event, _, wake| wake.native.push(Event::Drm(event))).map_err(|e| e.error)?;
        let missed = Rc::new(Cell::new(false));
        let mut input = Libinput::new_with_udev(SeatOpener { seat: session.clone().into(), missed: missed.clone() });
        input.udev_assign_seat(&session.seat()).map_err(|()| anyhow::anyhow!("assign input seat"))?;
        handle
            .insert_source(LibinputInputBackend::new(input.clone()), |event, _, wake| wake.native.push(Event::Input(event)))
            .map_err(|e| e.error)?;
        Ok((
            Self {
                scanout: Availability::Ready,
                devices: Availability::Ready,
                missed,
                rescan: None,
                rescan_delay: Duration::from_secs(1),
                blocked_chord: false,
                heads,
                renderer,
                keys: Default::default(),
                buttons: Default::default(),
                device,
                input,
                session,
            },
            size,
        ))
    }

    pub fn monitor(&self, index: usize) -> (String, (i32, i32), i32) {
        let head = &self.heads[index];
        let (w, h) = head.connector.size().unwrap_or_default();
        (head.connector.to_string(), (w as i32, h as i32), head.refresh)
    }
    pub fn ready(&self) -> bool {
        self.scanout == Availability::Ready && self.session.is_active() && self.heads.iter().all(|head| !head.flip.pending())
    }
    fn visible(&self) -> bool {
        self.scanout == Availability::Ready && self.heads.iter().all(|head| head.flip.visible())
    }
    fn restore_scanout(&mut self) -> Result<()> {
        // activate(true) skips the reset when a previous reset failed and
        // left the active bit set. Always retry the actual reset.
        self.device.activate(false)?;
        self.device.reset_state()?;
        for head in &mut self.heads {
            if head.flip.pending() {
                head.surface.frame_submitted()?;
            }
            head.flip = Flip::Blank;
            head.surface.reset_buffers();
        }
        Ok(())
    }
    // The supervisor wakes this loop at least every 200 ms even when
    // neither the paused input devices nor the display produces events.
    pub fn recover(&mut self, scene: &mut Scene) {
        if !self.session.is_active() {
            return;
        }
        if self.scanout.due() {
            let result = self.restore_scanout();
            self.scanout.attempt("DRM", result);
            scene.dirty = true;
        }
        // udev_input_enable returns immediately for a live monitor. A
        // suspend/resume pair is needed to enumerate skipped devices again.
        // Leave working devices available until the seat is idle and back
        // off if a permanently inaccessible device keeps failing.
        if self.missed.take() && self.rescan.is_none() {
            self.rescan = Some(Instant::now() + self.rescan_delay);
            self.rescan_delay = (2 * self.rescan_delay).min(Duration::from_secs(30));
        }
        if self.devices == Availability::Ready
            && self.rescan.is_some_and(|at| Instant::now() >= at)
            && self.keys.is_empty()
            && self.buttons.is_empty()
            && !scene.scrolling.contains(&true)
        {
            self.input.suspend();
            self.devices = Availability::Retry(Instant::now());
        }
        if self.devices.due() {
            self.rescan = None;
            let result = self.input.resume().map_err(|()| anyhow::anyhow!("failed to resume input seat"));
            if result.is_ok() && !self.missed.get() {
                self.rescan_delay = Duration::from_secs(1);
            }
            self.devices.attempt("libinput", result);
        }
    }
    pub fn draw(&mut self, scene: &Scene) -> Result<()> {
        for head in &mut self.heads {
            let (mut buffer, _) = head.surface.next_buffer()?;
            let mut target = self.renderer.bind(&mut buffer)?;
            let sync = crate::render::compose(scene, &mut self.renderer, &mut target, Transform::Normal, head.bounds, None, true)?;
            drop(target);
            head.surface.queue_buffer(Some(sync), None, ())?;
            head.flip = if head.flip.visible() { Flip::UpdatePending } else { Flip::FirstPending };
        }
        Ok(())
    }
    pub fn dispatch(&mut self, s: &mut Scene, event: Event) -> Result<()> {
        match event {
            Event::Seat(SessionEvent::PauseSession) => {
                s.end_scroll();
                if self.devices == Availability::Ready {
                    self.input.suspend();
                }
                self.device.pause();
                self.scanout = Availability::Paused;
                self.devices = Availability::Paused;
                for button in self.buttons.drain() {
                    s.button(button, ButtonState::Released);
                }
                self.keys.clear();
                self.blocked_chord = false;
                self.rescan = None;
                self.rescan_delay = Duration::from_secs(1);
                self.missed.set(false);
                s.cancel_deferred_keys();
                for key in s.seat.get_keyboard().unwrap().pressed_keys() {
                    s.key(key, KeyState::Released);
                }
                eprintln!("techne: seat paused");
            }
            Event::Seat(SessionEvent::ActivateSession) => {
                self.scanout = Availability::Retry(Instant::now());
                self.devices = Availability::Retry(Instant::now());
            }
            Event::Drm(DrmEvent::VBlank(crtc)) => {
                if let Some(head) = self.heads.iter_mut().find(|h| h.surface.crtc() == crtc && h.flip.pending()) {
                    head.surface.frame_submitted()?;
                    let first = head.flip == Flip::FirstPending;
                    head.flip = Flip::Visible;
                    if first && self.visible() {
                        eprintln!("techne: first frame displayed on all outputs");
                    }
                }
            }
            Event::Drm(DrmEvent::Error(e)) => return Err(e.into()),
            Event::Input(input) if self.devices == Availability::Ready && self.session.is_active() => self.input(s, input)?,
            _ => {}
        }
        Ok(())
    }
    fn input(&mut self, s: &mut Scene, input: InputEvent<LibinputInputBackend>) -> Result<()> {
        match input {
            InputEvent::Keyboard { event } => {
                let code = event.key_code();
                let state = event.state();
                if event.count() != u32::from(state == KeyState::Pressed) {
                    return Ok(());
                }
                let ctrl = self.keys.contains(&37) || self.keys.contains(&105);
                let alt = self.keys.contains(&64) || self.keys.contains(&108);
                // libinput reports XKB keycodes (evdev codes plus eight).
                let vt = match code.raw() {
                    67..=76 => Some(code.raw() - 66),
                    95..=96 => Some(code.raw() - 84),
                    _ => None,
                };
                if let Some(vt) = vt
                    && state == KeyState::Pressed
                    && ctrl
                    && alt
                {
                    if let Err(e) = self.session.change_vt(vt as i32) {
                        eprintln!("switch VT: {e}");
                    }
                } else {
                    match state {
                        KeyState::Pressed => {
                            self.keys.insert(code.raw());
                        }
                        KeyState::Released if !self.keys.remove(&code.raw()) => return Ok(()),
                        KeyState::Released => {}
                    }
                    if self.blocked_chord || !self.visible() {
                        self.blocked_chord = !self.keys.is_empty();
                    } else {
                        s.host_key(code, state);
                    }
                }
            }
            _ if !self.visible() => {}
            InputEvent::PointerMotion { event } => self.motion(s, s.pointer_location + event.delta())?,
            InputEvent::PointerMotionAbsolute { event } => self.motion(s, event.position_transformed((s.size.w, s.size.h).into()))?,
            InputEvent::PointerButton { event } => {
                if event.seat_button_count() != u32::from(event.state() == ButtonState::Pressed) {
                    return Ok(());
                }
                let code = event.button_code();
                if event.state() == ButtonState::Pressed {
                    if !self.buttons.insert(code) {
                        return Ok(());
                    }
                    s.select_pointer()?;
                } else if !self.buttons.remove(&code) {
                    return Ok(());
                }
                s.button(code, event.state());
            }
            InputEvent::PointerAxis { event } => s.scroll(event)?,
            _ => {}
        }
        Ok(())
    }
    fn motion(&self, s: &mut Scene, point: Point<f64, Logical>) -> Result<()> {
        let x = point.x.clamp(0., f64::from(s.size.w - 1));
        let head = self.heads.iter().find(|h| x < f64::from(h.bounds.loc.x + h.bounds.size.w)).unwrap();
        let y = point.y.clamp(0., f64::from(head.bounds.size.h - 1));
        s.motion((x, y).into(), None)?;
        s.dirty = true;
        Ok(())
    }
}
