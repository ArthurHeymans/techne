//! Wayland object ownership and the committed scene. Window ids are never
//! reused during a display's lifetime, even if a client reuses a protocol id.
use crate::control::Command;
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use smithay::{
    backend::renderer::utils::{on_commit_buffer_handler, with_renderer_surface_state},
    delegate_compositor, delegate_data_device, delegate_output, delegate_seat, delegate_shm, delegate_xdg_decoration, delegate_xdg_shell,
    input::{Seat, SeatHandler, SeatState, pointer::CursorImageStatus},
    output::{Mode, Output, PhysicalProperties, Subpixel},
    reexports::{
        wayland_protocols::xdg::{
            decoration::zv1::server::zxdg_toplevel_decoration_v1::Mode as Decoration, shell::server::xdg_toplevel::State,
        },
        wayland_server::{
            Client, DisplayHandle, Resource,
            backend::ClientData,
            protocol::{wl_buffer::WlBuffer, wl_seat::WlSeat, wl_surface::WlSurface},
        },
    },
    utils::{Physical, Rectangle, SERIAL_COUNTER, Serial, Size},
    wayland::{
        buffer::BufferHandler,
        compositor::{CompositorClientState, CompositorHandler, CompositorState, with_states},
        output::OutputHandler,
        selection::{
            SelectionHandler,
            data_device::{ClientDndGrabHandler, DataDeviceHandler, DataDeviceState, ServerDndGrabHandler, set_data_device_focus},
        },
        shell::xdg::{
            PopupSurface, PositionerState, ToplevelSurface, XdgShellHandler, XdgShellState, XdgToplevelSurfaceData,
            decoration::{XdgDecorationHandler, XdgDecorationState},
        },
        shm::{ShmHandler, ShmState},
    },
};
use std::{collections::VecDeque, os::fd::OwnedFd, time::Instant};

pub type Bounds = Rectangle<i32, Physical>;
pub type Extent = Size<i32, Physical>;
pub fn size(w: i32, h: i32) -> Result<Extent> {
    ensure!((1..=8192).contains(&w) && (1..=8192).contains(&h) && w * h <= 16_777_216, "invalid output size");
    Ok((w, h).into())
}

#[derive(Default)]
pub struct ClientState(CompositorClientState);
impl ClientData for ClientState {}

pub struct Window {
    pub top: ToplevelSurface,
    pub rect: Bounds,
    pub id: u64,
    pub mapped: bool,
    pub commit: u64,
    pub drawn: u64,
}
impl Window {
    pub fn surface(&self) -> &WlSurface {
        self.top.wl_surface()
    }
    fn info(&self) -> Value {
        let r = self.rect;
        let app = with_states(self.surface(), |s| {
            s.data_map
                .get::<XdgToplevelSurfaceData>()
                .and_then(|a| a.lock().ok()?.app_id.as_ref().map(|s| s.chars().take(128).collect::<String>()))
        });
        json!({"id":self.id,"app":app,"rect":[r.loc.x,r.loc.y,r.size.w,r.size.h],"mapped":self.mapped,"commit":self.commit,"drawn":self.drawn})
    }
}

pub struct Scene {
    compositor: CompositorState,
    shell: XdgShellState,
    shm: ShmState,
    seats: SeatState<Self>,
    seat: Seat<Self>,
    data: DataDeviceState,
    dh: DisplayHandle,
    pub output: Output,
    pub size: Extent,
    pub windows: Vec<Window>,
    pub start: Instant,
    pub dirty: bool,
    pub seq: u64,
    pub frame: u64,
    history: VecDeque<Value>,
    focus: Option<u64>,
}
impl Scene {
    pub fn new(dh: &DisplayHandle, size: Extent) -> Result<Self> {
        let output = Output::new(
            "techne-1".into(),
            PhysicalProperties { size: (0, 0).into(), subpixel: Subpixel::Unknown, make: "Techne".into(), model: "Virtual".into() },
        );
        let mode = Mode { size, refresh: 60_000 };
        output.change_current_state(Some(mode), None, None, Some((0, 0).into()));
        output.set_preferred(mode);
        output.create_global::<Self>(dh);
        let mut seats = SeatState::new();
        let mut seat = seats.new_wl_seat(dh, "techne");
        seat.add_keyboard(Default::default(), 400, 25)?;
        seat.add_pointer();
        XdgDecorationState::new::<Self>(dh);
        Ok(Self {
            compositor: CompositorState::new::<Self>(dh),
            shell: XdgShellState::new::<Self>(dh),
            shm: ShmState::new::<Self>(dh, vec![]),
            seats,
            seat,
            data: DataDeviceState::new::<Self>(dh),
            dh: dh.clone(),
            output,
            size,
            windows: vec![],
            start: Instant::now(),
            dirty: true,
            seq: 0,
            frame: 0,
            history: VecDeque::new(),
            focus: None,
        })
    }
    pub fn note(&mut self, kind: &str, id: u64) {
        self.seq += 1;
        if self.history.len() == 32 {
            self.history.pop_front();
        }
        self.history.push_back(json!([self.seq, kind, id]));
    }
    pub fn state(&self) -> Value {
        json!({"seq":self.seq,"frame":self.frame,"size":[self.size.w,self.size.h],"focus":self.focus,"events":self.history,"windows":self.windows.iter().map(Window::info).collect::<Vec<_>>()})
    }
    pub fn execute(&mut self, _: &Command) -> Result<Value> {
        Ok(self.state())
    }
    pub fn refresh(&mut self) {
        let before = self.windows.len();
        self.windows.retain(|w| w.surface().is_alive() && w.top.alive());
        if before != self.windows.len() {
            self.dirty = true;
            self.note("destroy", 0);
        }
        if !self.windows.iter().any(|w| Some(w.id) == self.focus && w.mapped) {
            let target = self.windows.iter().rev().find(|w| w.mapped).map(|w| w.id);
            self.focus(target);
        }
    }
    fn focus(&mut self, id: Option<u64>) {
        if self.focus == id {
            return;
        }
        self.focus = id;
        let surface = self.windows.iter().find(|w| Some(w.id) == id).map(|w| w.surface().clone());
        self.seat.get_keyboard().unwrap().set_focus(self, surface, SERIAL_COUNTER.next_serial());
        self.note("focus", id.unwrap_or_default());
    }
}

impl CompositorHandler for Scene {
    fn compositor_state(&mut self) -> &mut CompositorState {
        &mut self.compositor
    }
    fn client_compositor_state<'a>(&self, c: &'a Client) -> &'a CompositorClientState {
        &c.get_data::<ClientState>().unwrap().0
    }
    fn commit(&mut self, s: &WlSurface) {
        on_commit_buffer_handler::<Self>(s);
        self.dirty = true;
        if let Some(w) = self.windows.iter_mut().find(|w| w.surface() == s) {
            if !w.top.is_initial_configure_sent() {
                w.top.send_configure();
            }
            let mapped = with_renderer_surface_state(s, |st| st.buffer().is_some()).unwrap_or_default();
            let kind = match (w.mapped, mapped) {
                (false, true) => {
                    self.output.enter(s);
                    "map"
                }
                (true, false) => {
                    self.output.leave(s);
                    w.drawn = 0;
                    "unmap"
                }
                _ => "commit",
            };
            w.mapped = mapped;
            w.commit = self.seq + 1;
            let id = w.id;
            self.note(kind, id);
        }
    }
}
impl XdgShellHandler for Scene {
    fn xdg_shell_state(&mut self) -> &mut XdgShellState {
        &mut self.shell
    }
    fn new_toplevel(&mut self, top: ToplevelSurface) {
        top.with_pending_state(|s| {
            s.states.set(State::Activated);
            s.states.set(State::Maximized);
            s.size = Some((self.size.w, self.size.h).into());
        });
        self.note("create", self.seq + 1);
        self.windows.push(Window { top, rect: Bounds::from_size(self.size), id: self.seq, mapped: false, commit: 0, drawn: 0 });
    }
    fn toplevel_destroyed(&mut self, top: ToplevelSurface) {
        if let Some(index) = self.windows.iter().position(|w| w.top == top) {
            let w = self.windows.remove(index);
            self.note("destroy", w.id);
            self.dirty = true;
        }
    }
    fn new_popup(&mut self, p: PopupSurface, _: PositionerState) {
        p.send_popup_done();
    }
    fn grab(&mut self, _: PopupSurface, _: WlSeat, _: Serial) {}
    fn reposition_request(&mut self, _: PopupSurface, _: PositionerState, _: u32) {}
}
impl XdgDecorationHandler for Scene {
    fn new_decoration(&mut self, top: ToplevelSurface) {
        top.with_pending_state(|s| s.decoration_mode = Some(Decoration::ServerSide));
    }
    fn request_mode(&mut self, top: ToplevelSurface, _: Decoration) {
        self.new_decoration(top);
    }
    fn unset_mode(&mut self, top: ToplevelSurface) {
        self.new_decoration(top);
    }
}
impl OutputHandler for Scene {}
impl BufferHandler for Scene {
    fn buffer_destroyed(&mut self, _: &WlBuffer) {}
}
impl ShmHandler for Scene {
    fn shm_state(&self) -> &ShmState {
        &self.shm
    }
}
impl SeatHandler for Scene {
    type KeyboardFocus = WlSurface;
    type PointerFocus = WlSurface;
    type TouchFocus = WlSurface;
    fn seat_state(&mut self) -> &mut SeatState<Self> {
        &mut self.seats
    }
    fn focus_changed(&mut self, seat: &Seat<Self>, target: Option<&WlSurface>) {
        set_data_device_focus(&self.dh, seat, target.and_then(Resource::client));
    }
    fn cursor_image(&mut self, _: &Seat<Self>, _: CursorImageStatus) {}
}
impl SelectionHandler for Scene {
    type SelectionUserData = ();
}
impl DataDeviceHandler for Scene {
    fn data_device_state(&self) -> &DataDeviceState {
        &self.data
    }
}
impl ClientDndGrabHandler for Scene {}
impl ServerDndGrabHandler for Scene {
    fn send(&mut self, _: String, _: OwnedFd, _: Seat<Self>) {}
}
delegate_compositor!(Scene);
delegate_xdg_shell!(Scene);
delegate_xdg_decoration!(Scene);
delegate_output!(Scene);
delegate_seat!(Scene);
delegate_shm!(Scene);
delegate_data_device!(Scene);
