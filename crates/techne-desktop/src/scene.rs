//! Wayland object ownership and the committed scene. Window ids are never
//! reused during a display's lifetime, even if a client reuses a protocol id.
use crate::control::Command;
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use smithay::{
    backend::renderer::utils::{on_commit_buffer_handler, with_renderer_surface_state},
    delegate_compositor, delegate_data_device, delegate_fractional_scale, delegate_output, delegate_primary_selection, delegate_seat,
    delegate_shm, delegate_single_pixel_buffer, delegate_viewporter, delegate_xdg_decoration, delegate_xdg_shell,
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
        fractional_scale::{FractionalScaleHandler, FractionalScaleManagerState, with_fractional_scale},
        output::{OutputHandler, OutputManagerState},
        selection::{
            SelectionHandler, SelectionSource, SelectionTarget,
            data_device::{ClientDndGrabHandler, DataDeviceHandler, DataDeviceState, ServerDndGrabHandler, set_data_device_focus},
            primary_selection::{PrimarySelectionHandler, PrimarySelectionState, set_primary_focus},
        },
        shell::xdg::{
            PopupSurface, PositionerState, ToplevelSurface, XdgShellHandler, XdgShellState, XdgToplevelSurfaceData,
            decoration::{XdgDecorationHandler, XdgDecorationState},
        },
        shm::{ShmHandler, ShmState},
        single_pixel_buffer::SinglePixelBufferState,
        viewporter::ViewporterState,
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
pub struct ClientState {
    compositor: CompositorClientState,
    canvas: std::sync::atomic::AtomicBool,
}
impl ClientState {
    pub fn editor() -> Self {
        Self { canvas: true.into(), ..Self::default() }
    }
}
impl ClientData for ClientState {}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Placement {
    Canvas,
    Fullscreen,
    Tile,
    Hidden,
}

pub struct Window {
    pub top: ToplevelSurface,
    pub rect: Bounds,
    pub id: u64,
    pub mapped: bool,
    pub placement: Placement,
    pub commit: u64,
    pub drawn: u64,
}
impl Window {
    pub fn base(&self) -> bool {
        self.placement == Placement::Canvas
    }
    pub fn visible(&self) -> bool {
        self.mapped && self.placement != Placement::Hidden
    }
    pub fn surface(&self) -> &WlSurface {
        self.top.wl_surface()
    }
    /// A tile places the window geometry, not the top left of an optional
    /// drop shadow. Convert that location to the surface tree's origin for
    /// both rendering and hit testing. This output is at unit scale.
    pub fn origin(&self, rect: Bounds) -> (i32, i32) {
        use smithay::{desktop::utils::bbox_from_surface_tree, wayland::shell::xdg::SurfaceCachedState};
        let bbox = bbox_from_surface_tree(self.surface(), (0, 0));
        let geometry = with_states(self.surface(), |states| states.cached_state.get::<SurfaceCachedState>().current().geometry)
            .and_then(|geo| geo.intersection(bbox))
            .unwrap_or(bbox);
        (rect.loc.x.saturating_sub(geometry.loc.x), rect.loc.y.saturating_sub(geometry.loc.y))
    }
    pub fn label(&self) -> String {
        with_states(self.surface(), |s| {
            s.data_map
                .get::<XdgToplevelSurfaceData>()
                .and_then(|a| a.lock().ok()?.app_id.as_ref().map(|s| s.chars().filter(|c| !c.is_control()).take(128).collect::<String>()))
        })
        .unwrap_or_else(|| if self.base() { "techne" } else { "Application" }.into())
    }
    fn info(&self, layout: u64) -> Value {
        let r = self.rect;
        let app = self.label();
        let buffer = with_renderer_surface_state(self.surface(), |st| st.surface_size().map(|size| [size.w, size.h])).flatten();
        json!({"id":self.id, "app":app, "rect":[r.loc.x,r.loc.y,r.size.w,r.size.h], "buffer":buffer,
               "base":self.base(), "visible":self.visible(),
               "mapped":self.mapped, "commit":self.commit, "drawn":self.drawn, "layout":layout})
    }
    pub fn configure(&self, active: bool) {
        let size = self.rect.size;
        self.top.with_pending_state(|s| {
            if active {
                s.states.set(State::Activated);
            } else {
                s.states.unset(State::Activated);
            }
            if self.placement == Placement::Tile {
                s.states.unset(State::Maximized);
                for edge in [State::TiledTop, State::TiledRight, State::TiledBottom, State::TiledLeft] {
                    s.states.set(edge);
                }
            }
            s.size = Some((size.w, size.h).into());
        });
        if self.top.is_initial_configure_sent() {
            self.top.send_pending_configure();
        }
    }
}

pub struct Scene {
    compositor: CompositorState,
    shell: XdgShellState,
    shm: ShmState,
    seats: SeatState<Self>,
    pub seat: Seat<Self>,
    data: DataDeviceState,
    primary: PrimarySelectionState,
    dh: DisplayHandle,
    pub output: Output,
    pub size: Extent,
    pub windows: Vec<Window>,
    pub start: Instant,
    pub dirty: bool,
    pub seq: u64,
    pub frame: u64,
    history: VecDeque<Value>,
    pub focus: Option<u64>,
    pub managed: bool,
    pub applied_epoch: Option<u64>,
    pub select: Option<u64>,
    layout: u64,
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
        OutputManagerState::new_with_xdg_output::<Self>(dh);
        output.create_global::<Self>(dh);
        ViewporterState::new::<Self>(dh);
        FractionalScaleManagerState::new::<Self>(dh);
        SinglePixelBufferState::new::<Self>(dh);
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
            primary: PrimarySelectionState::new::<Self>(dh),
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
            managed: false,
            applied_epoch: None,
            select: None,
            layout: 0,
        })
    }
    pub fn connect_editor(&mut self, stream: std::os::unix::net::UnixStream) -> Result<()> {
        self.dh.insert_client(stream, std::sync::Arc::new(ClientState::editor()))?;
        Ok(())
    }
    pub fn note(&mut self, kind: &str, id: u64) {
        self.seq += 1;
        if self.history.len() == 32 {
            self.history.pop_front();
        }
        self.history.push_back(json!([self.seq, kind, id]));
    }
    pub fn state(&self) -> Value {
        json!({"seq":self.seq, "frame":self.frame, "layout":self.layout, "size":[self.size.w,self.size.h], "policy":self.applied_epoch,
               "focus":self.focus, "events":self.history, "windows":self.windows.iter().map(|w|w.info(self.layout)).collect::<Vec<_>>()})
    }
    pub fn relayout(&mut self) {
        self.layout += 1;
        self.note("layout", self.layout);
        self.dirty = true;
    }
    pub fn resize(&mut self, new: Extent) {
        if self.size == new {
            return;
        }
        let mode = Mode { size: new, refresh: 60_000 };
        self.output.change_current_state(Some(mode), None, None, None);
        self.output.set_preferred(mode);
        for w in &mut self.windows {
            if matches!(w.placement, Placement::Canvas | Placement::Fullscreen) {
                w.rect = Bounds::from_size(new);
                w.configure(Some(w.id) == self.focus);
            }
        }
        self.size = new;
        self.layout += 1;
        self.note("resize", self.layout);
        self.dirty = true;
    }
    pub fn execute(&mut self, cmd: &Command) -> Result<Value> {
        match *cmd {
            Command::Resize(w, h) => self.resize(size(w, h)?),
            Command::Focus(id) => {
                ensure!(self.windows.iter().any(|w| w.id == id && w.visible()), "window is not visible");
                self.select_window(id);
            }
            Command::Keys(id, generation, ref keys) => {
                ensure!(generation == self.layout, "stale layout");
                self.keys(id, keys)?;
            }
            Command::Click(id, generation, x, y) => {
                ensure!(generation == self.layout, "stale layout");
                self.click(id, x, y)?;
            }
            Command::Layout(generation, ref tiles) => {
                // Validate the entire proposal before sending a single configure.
                ensure!(generation == self.layout && tiles.len() == self.windows.len(), "stale layout");
                for (&(id, x, y, w, h), win) in tiles.iter().zip(&self.windows) {
                    ensure!(
                        id == win.id && x >= 0 && y >= 0 && w > 0 && h > 0 && x <= self.size.w - w && y <= self.size.h - h,
                        "invalid tile"
                    );
                }
                for (&(_, x, y, w, h), win) in tiles.iter().zip(&mut self.windows) {
                    win.placement = Placement::Tile;
                    win.rect = Bounds::new((x, y).into(), (w, h).into());
                    win.configure(Some(win.id) == self.focus);
                }
                self.relayout();
            }
            _ => {}
        }
        Ok(self.state())
    }
    pub fn refresh(&mut self) {
        let before = self.windows.len();
        self.windows.retain(|w| w.surface().is_alive() && w.top.alive());
        if before != self.windows.len() {
            self.dirty = true;
            self.layout += 1;
            self.note("destroy", 0);
        }
        if !self.windows.iter().any(|w| Some(w.id) == self.focus && w.visible()) {
            let target = self.windows.iter().rev().find(|w| w.visible()).map(|w| w.id);
            self.focus(target);
        }
    }
    pub fn select_window(&mut self, id: u64) {
        if self.focus != Some(id) {
            self.select = Some(id);
        }
        self.focus(Some(id));
    }
    pub fn focus(&mut self, id: Option<u64>) {
        if self.focus == id {
            return;
        }
        self.focus = id;
        for w in &self.windows {
            w.configure(Some(w.id) == id);
        }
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
        &c.get_data::<ClientState>().unwrap().compositor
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
            if self.focus.is_none() {
                s.states.set(State::Activated);
            }
            s.states.set(State::Maximized);
            s.size = Some((self.size.w, self.size.h).into());
        });
        self.layout += 1;
        self.note("create", self.seq + 1);
        // Only the first toplevel on the inherited connection is a canvas.
        let base = top.wl_surface().client().is_some_and(|client| {
            client.get_data::<ClientState>().is_some_and(|state| state.canvas.swap(false, std::sync::atomic::Ordering::Relaxed))
        });
        // Bound both the inventory datagram and the work of placing it.
        // Leave a slot for a replacement editor even at the guest limit.
        if !base && self.windows.iter().filter(|w| !w.base()).count() >= 64 {
            top.send_close();
            return;
        }
        let w = Window {
            top,
            rect: Bounds::from_size(self.size),
            id: self.seq,
            mapped: false,
            commit: 0,
            drawn: 0,
            placement: if base {
                Placement::Canvas
            } else if self.managed {
                Placement::Hidden
            } else {
                Placement::Fullscreen
            },
        };
        if base {
            self.windows.insert(0, w);
        } else {
            self.windows.push(w);
        }
    }
    fn toplevel_destroyed(&mut self, top: ToplevelSurface) {
        if let Some(index) = self.windows.iter().position(|w| w.top == top) {
            let w = self.windows.remove(index);
            self.layout += 1;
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
impl FractionalScaleHandler for Scene {
    fn new_fractional_scale(&mut self, surface: WlSurface) {
        // The nested window's host scale is not the scale of its clients.
        let preferred = self.output.current_scale().fractional_scale();
        with_states(&surface, |state| with_fractional_scale(state, |scale| scale.set_preferred_scale(preferred)));
    }
}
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
        let client = target.and_then(Resource::client);
        set_data_device_focus(&self.dh, seat, client.clone());
        set_primary_focus(&self.dh, seat, client);
    }
    fn cursor_image(&mut self, _: &Seat<Self>, _: CursorImageStatus) {}
}
impl SelectionHandler for Scene {
    type SelectionUserData = ();
    fn new_selection(&mut self, target: SelectionTarget, _: Option<SelectionSource>, _: Seat<Self>) {
        // Observe the offer change, never the clipboard contents.
        self.note(
            match target {
                SelectionTarget::Primary => "primary",
                SelectionTarget::Clipboard => "clipboard",
            },
            self.focus.unwrap_or_default(),
        );
    }
}
impl PrimarySelectionHandler for Scene {
    fn primary_selection_state(&self) -> &PrimarySelectionState {
        &self.primary
    }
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
delegate_viewporter!(Scene);
delegate_fractional_scale!(Scene);
delegate_single_pixel_buffer!(Scene);
delegate_seat!(Scene);
delegate_shm!(Scene);
delegate_data_device!(Scene);
delegate_primary_selection!(Scene);
