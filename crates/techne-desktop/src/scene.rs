//! Wayland object ownership and the committed scene. Window ids are never
//! reused during a display's lifetime, even if a client reuses a protocol id.
use crate::control::Command;
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use smithay::{
    backend::renderer::utils::{on_commit_buffer_handler, with_renderer_surface_state},
    delegate_compositor, delegate_data_device, delegate_fractional_scale, delegate_kde_decoration, delegate_output,
    delegate_primary_selection, delegate_seat, delegate_shm, delegate_single_pixel_buffer, delegate_viewporter, delegate_xdg_decoration,
    delegate_xdg_shell,
    desktop::{
        PopupGrab, PopupKeyboardGrab, PopupKind, PopupManager, PopupPointerGrab, PopupUngrabStrategy, find_popup_root_surface,
        get_popup_toplevel_coords,
    },
    input::{
        Seat, SeatHandler, SeatState,
        pointer::{CursorImageStatus, Focus},
    },
    output::{Mode, Output, PhysicalProperties, Subpixel},
    reexports::{
        wayland_protocols::xdg::{
            decoration::zv1::server::zxdg_toplevel_decoration_v1::Mode as Decoration, shell::server::xdg_toplevel::State,
        },
        wayland_protocols_misc::server_decoration::server::{
            org_kde_kwin_server_decoration, org_kde_kwin_server_decoration_manager::Mode as KdeDefaultMode,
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
        compositor::{CompositorClientState, CompositorHandler, CompositorState, get_parent, with_states},
        fractional_scale::{FractionalScaleHandler, FractionalScaleManagerState, with_fractional_scale},
        output::{OutputHandler, OutputManagerState},
        selection::{
            SelectionHandler, SelectionSource, SelectionTarget,
            data_device::{ClientDndGrabHandler, DataDeviceHandler, DataDeviceState, ServerDndGrabHandler, set_data_device_focus},
            primary_selection::{PrimarySelectionHandler, PrimarySelectionState, set_primary_focus},
        },
        shell::{
            kde::decoration::{KdeDecorationHandler, KdeDecorationState},
            xdg::{
                PopupSurface, PositionerState, ToplevelSurface, XdgShellHandler, XdgShellState, XdgToplevelSurfaceData,
                decoration::{XdgDecorationHandler, XdgDecorationState},
            },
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
    canvases: std::sync::atomic::AtomicUsize,
}
impl ClientState {
    pub fn editor(count: usize) -> Self {
        Self { canvases: count.into(), ..Self::default() }
    }
}
impl ClientData for ClientState {}

#[derive(Debug, PartialEq, Eq)]
pub enum Placement {
    Canvas(usize),
    Fullscreen,
    Tile,
    Views { primary: u64, copies: Vec<(u64, Bounds)> },
    Hidden,
}

/// The visible rectangle and the transform shared by painting and input.
#[derive(Clone, Copy)]
pub struct View {
    pub id: Option<u64>,
    pub rect: Bounds,
    pub scale: smithay::utils::Scale<f64>,
}
impl View {
    pub fn single(rect: Bounds) -> Self {
        Self { id: None, rect, scale: 1.0.into() }
    }
    // Copies fill the pane. Keep the client's top left visible and clip
    // overflow at the right or bottom edge, never stretching the image.
    fn copy(id: u64, rect: Bounds, size: Extent) -> Self {
        let scale = (rect.size.w as f64 / size.w as f64).max(rect.size.h as f64 / size.h as f64);
        Self { id: Some(id), rect, scale: scale.into() }
    }
    // Only the nested host preview must show the whole desktop.
    fn preview(pane: Bounds, size: Extent) -> Self {
        let mut rect = pane;
        let scale = (rect.size.w as f64 / size.w as f64).min(rect.size.h as f64 / size.h as f64);
        let width = ((size.w as f64 * scale).round() as i32).max(1);
        let height = ((size.h as f64 * scale).round() as i32).max(1);
        // Fit to whole pixels first. A subpixel axis must still paint and
        // accept input across the entire remaining row or column.
        let scale = (width as f64 / size.w as f64, height as f64 / size.h as f64).into();
        rect.loc.x += (rect.size.w - width) / 2;
        rect.loc.y += (rect.size.h - height) / 2;
        rect.size = (width, height).into();
        Self { id: None, rect, scale }
    }
}

pub struct Window {
    pub tree: smithay::desktop::Window,
    pub rect: Bounds,
    pub id: u64,
    pub mapped: bool,
    pub placement: Placement,
    pub presented: Option<u64>,
    pub commit: u64,
    pub drawn: u64,
}
impl Window {
    pub fn base(&self) -> bool {
        matches!(self.placement, Placement::Canvas(_))
    }
    pub fn visible(&self) -> bool {
        self.mapped && self.placement != Placement::Hidden
    }
    pub fn presents(&self, id: u64) -> bool {
        self.presented == Some(id)
    }
    pub fn synced(&self) -> bool {
        let committed = self.top().current_state().size;
        let configured =
            with_states(self.surface(), |states| states.data_map.get::<XdgToplevelSurfaceData>()?.lock().ok()?.current_server_state().size);
        committed == configured
    }
    pub fn present(&mut self, primary: u64) {
        if self.presented.is_none() || self.synced() {
            self.presented = Some(primary);
        }
    }
    pub fn views(&self) -> impl Iterator<Item = View> + '_ {
        let buffer = self.tree.geometry().size;
        let buffer_extent = if buffer.is_empty() { self.rect.size } else { (buffer.w, buffer.h).into() };
        let (primary, copies) = match &self.placement {
            Placement::Views { primary, copies } => (Some(*primary), copies.as_slice()),
            _ => (None, &[][..]),
        };
        let first = match primary {
            Some(id) if !self.presents(id) => View::copy(id, self.rect, buffer_extent),
            id => View { id, ..View::single(self.rect) },
        };
        std::iter::once(first).chain(copies.iter().map(move |&(id, rect)| {
            if self.presents(id) { View { id: Some(id), ..View::single(rect) } } else { View::copy(id, rect, buffer_extent) }
        }))
    }
    fn top(&self) -> &ToplevelSurface {
        self.tree.toplevel().expect("only Wayland windows")
    }
    pub fn surface(&self) -> &WlSurface {
        self.top().wl_surface()
    }
    /// A tile places the window geometry, not the top left of an optional
    /// drop shadow. Convert that location to the surface tree's origin for
    /// both rendering and hit testing. This output is at unit scale.
    pub fn origin(&self, rect: Bounds) -> (i32, i32) {
        let geometry = self.tree.geometry();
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
        let popups = PopupManager::popups_for_surface(self.surface())
            .filter_map(|(popup, at)| {
                let size = with_renderer_surface_state(popup.wl_surface(), |st| st.surface_size()).flatten()?;
                let geom = popup.geometry();
                let (width, height) = if geom.size.is_empty() { (size.w, size.h) } else { (geom.size.w, geom.size.h) };
                Some([r.loc.x.saturating_add(at.x), r.loc.y.saturating_add(at.y), width, height])
            })
            .collect::<Vec<_>>();
        json!({"id":self.id, "app":app, "rect":[r.loc.x,r.loc.y,r.size.w,r.size.h], "buffer":buffer,"popups":popups,
               "views":self.views().filter_map(|v| {let r = v.rect; Some((v.id?, r.loc.x, r.loc.y, r.size.w, r.size.h))}).collect::<Vec<_>>(),
               "base":self.base(), "visible":self.visible(),
               "mapped":self.mapped, "commit":self.commit, "drawn":self.drawn, "layout":layout})
    }
    pub fn configure(&self, active: bool) {
        let size = self.rect.size;
        self.top().with_pending_state(|s| {
            if active {
                s.states.set(State::Activated);
            } else {
                s.states.unset(State::Activated);
            }
            if matches!(self.placement, Placement::Tile | Placement::Views { .. }) {
                s.states.set(State::Maximized);
                for edge in [State::TiledTop, State::TiledRight, State::TiledBottom, State::TiledLeft] {
                    s.states.unset(edge);
                }
            }
            s.size = Some((size.w, size.h).into());
        });
        if self.top().is_initial_configure_sent() {
            self.top().send_pending_configure();
        }
    }
}

pub struct Scene {
    compositor: CompositorState,
    shell: XdgShellState,
    kde_decoration: KdeDecorationState,
    popups: PopupManager,
    pub popup_grab: Option<PopupGrab<Self>>,
    // GTK may request a grab on release, after later events in the same
    // dispatch batch. These serials belong only to the current focus.
    delivered: VecDeque<Serial>,
    shm: ShmState,
    seats: SeatState<Self>,
    pub seat: Seat<Self>,
    data: DataDeviceState,
    primary: PrimarySelectionState,
    dh: DisplayHandle,
    pub outputs: Vec<(Output, Bounds)>,
    pub active: usize,
    pub size: Extent,
    pub windows: Vec<Window>,
    pub start: Instant,
    pub dirty: bool,
    pub seq: u64,
    pub frame: u64,
    history: VecDeque<Value>,
    pub focus: Option<u64>,
    pub focused_view: Option<u64>,
    pub managed: bool,
    pub applied_epoch: Option<u64>,
    pub select: Option<(u64, Option<u64>)>,
    pub pointer_location: smithay::utils::Point<f64, smithay::utils::Logical>,
    pub pointer_view: Option<crate::input::PointerView>,
    pub scrolling: [bool; 2],
    pub deferred_keys: Vec<(smithay::input::keyboard::Keycode, smithay::backend::input::KeyState)>,
    // Survives an editor restart until the replacement sends its own.
    pub intercept: Vec<crate::input::Escape>,
    layout: u64,
}
impl Scene {
    pub fn new(dh: &DisplayHandle, size: Extent, screens: &[Bounds], backend: &crate::render::Backend) -> Result<Self> {
        OutputManagerState::new_with_xdg_output::<Self>(dh);
        let outputs = screens
            .iter()
            .enumerate()
            .map(|(i, &rect)| {
                let (name, mm, refresh) = match backend {
                    #[cfg(feature = "kms")]
                    crate::render::Backend::Console(console) => console.monitor(i),
                    _ => (format!("techne-{}", i + 1), (0, 0), 60_000),
                };
                let output = Output::new(
                    name.clone(),
                    PhysicalProperties { size: mm.into(), subpixel: Subpixel::Unknown, make: "Techne".into(), model: name },
                );
                let mode = Mode { size: rect.size, refresh };
                output.change_current_state(Some(mode), None, None, Some((rect.loc.x, rect.loc.y).into()));
                output.set_preferred(mode);
                output.create_global::<Self>(dh);
                (output, rect)
            })
            .collect();
        ViewporterState::new::<Self>(dh);
        FractionalScaleManagerState::new::<Self>(dh);
        SinglePixelBufferState::new::<Self>(dh);
        let mut seats = SeatState::new();
        let mut seat = seats.new_wl_seat(dh, "techne");
        seat.add_keyboard(Default::default(), 400, 25)?;
        seat.add_pointer();
        XdgDecorationState::new::<Self>(dh);
        let kde_decoration = KdeDecorationState::new::<Self>(dh, KdeDefaultMode::Server);
        Ok(Self {
            compositor: CompositorState::new::<Self>(dh),
            shell: XdgShellState::new::<Self>(dh),
            kde_decoration,
            popups: PopupManager::default(),
            popup_grab: None,
            delivered: VecDeque::new(),
            shm: ShmState::new::<Self>(dh, vec![]),
            seats,
            seat,
            data: DataDeviceState::new::<Self>(dh),
            primary: PrimarySelectionState::new::<Self>(dh),
            dh: dh.clone(),
            outputs,
            active: 0,
            size,
            windows: vec![],
            start: Instant::now(),
            dirty: true,
            seq: 0,
            frame: 0,
            history: VecDeque::new(),
            focus: None,
            focused_view: None,
            managed: false,
            applied_epoch: None,
            select: None,
            pointer_location: (0., 0.).into(),
            pointer_view: None,
            scrolling: [false; 2],
            deferred_keys: Vec::new(),
            intercept: Vec::new(),
            layout: 0,
        })
    }
    pub fn connect_editor(&mut self, stream: std::os::unix::net::UnixStream) -> Result<()> {
        self.dh.insert_client(stream, std::sync::Arc::new(ClientState::editor(self.outputs.len())))?;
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
               "outputs":self.outputs.iter().map(|(_, r)| [r.loc.x, r.loc.y, r.size.w, r.size.h]).collect::<Vec<_>>(), "active":self.active,
               "focus":self.focus, "events":self.history, "windows":self.windows.iter().map(|w|w.info(self.layout)).collect::<Vec<_>>()})
    }
    pub fn relayout(&mut self) {
        self.layout += 1;
        self.note("layout", self.layout);
        self.dirty = true;
    }
    pub fn preview(&self, actual: Extent) -> View {
        View::preview(Bounds::from_size(actual), self.size)
    }
    pub fn resize(&mut self, new: Extent) {
        if self.size == new || self.outputs.len() > 1 {
            return;
        }
        let mode = Mode { size: new, refresh: 60_000 };
        self.outputs[0].0.set_preferred(mode);
        self.outputs[0].0.change_current_state(Some(mode), None, None, None);
        self.outputs[0].1 = Bounds::from_size(new);
        for w in &mut self.windows {
            if matches!(w.placement, Placement::Canvas(_) | Placement::Fullscreen) {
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
            Command::Resize(w, h) => {
                ensure!(self.outputs.len() == 1, "cannot resize a fixed output layout");
                self.resize(size(w, h)?);
            }
            Command::Focus(id) => {
                ensure!(self.windows.iter().any(|w| w.id == id && w.visible()), "window is not visible");
                self.select_window(id, None);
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
        self.windows.retain(|w| w.surface().is_alive() && w.top().alive());
        self.popups.cleanup();
        if let Some(grab) = &self.popup_grab {
            // A disappearing submenu can reveal another grabbed popup, not
            // just the toplevel. Restore focus before validating input.
            let target = grab.current_grab().filter(Resource::is_alive);
            if grab.has_ended() {
                self.end_popup_grab();
            }
            let keyboard = self.seat.get_keyboard().unwrap();
            if keyboard.current_focus() != target {
                keyboard.set_focus(self, target, SERIAL_COUNTER.next_serial());
            }
        }
        if before != self.windows.len() {
            self.dirty = true;
            self.layout += 1;
            self.note("destroy", 0);
        }
        if !self.windows.iter().any(|w| Some(w.id) == self.focus && w.visible()) {
            let target = self.canvas(self.active).or_else(|| self.windows.iter().rev().find(|w| w.visible()).map(|w| w.id));
            self.focus(target);
        }
    }
    pub fn canvas(&self, index: usize) -> Option<u64> {
        self.windows.iter().find(|w| w.placement == Placement::Canvas(index) && w.mapped).map(|w| w.id)
    }
    pub fn select_window(&mut self, id: u64, view: Option<u64>) {
        let rect = self.windows.iter().find(|w| w.id == id).map(|w| w.views().find(|v| v.id == view).map_or(w.rect, |v| v.rect));
        let output = rect.and_then(|r| self.outputs.iter().position(|(_, screen)| screen.contains(r.loc))).unwrap_or(self.active);
        if self.focus != Some(id) || (view.is_some() && view != self.focused_view) || self.active != output {
            self.cancel_deferred_keys();
            self.focused_view = view;
            self.active = output;
            self.applied_epoch = None;
            self.select = Some((id, view));
        }
        self.focus(Some(id));
    }
    pub fn focus(&mut self, id: Option<u64>) {
        if self.focus == id {
            return;
        }
        self.cancel_deferred_keys();
        self.end_popup_grab();
        self.delivered.clear();
        self.focus = id;
        for w in &self.windows {
            w.configure(Some(w.id) == id);
        }
        let surface = self.windows.iter().find(|w| Some(w.id) == id).map(|w| w.surface().clone());
        self.seat.get_keyboard().unwrap().set_focus(self, surface, SERIAL_COUNTER.next_serial());
        self.note("focus", id.unwrap_or_default());
    }
    pub fn record_input(&mut self, serial: Serial, recipient: Option<WlSurface>) {
        let Some(mut surface) = recipient else { return };
        while let Some(parent) = get_parent(&surface) {
            surface = parent;
        }
        if let Some(popup) = self.popups.find_popup(&surface) {
            let Ok(root) = find_popup_root_surface(&popup) else { return };
            surface = root;
        }
        if self.windows.iter().any(|w| Some(w.id) == self.focus && w.surface() == &surface) {
            if self.delivered.len() == 32 {
                self.delivered.pop_front();
            }
            self.delivered.push_back(serial);
        }
    }
    fn end_popup_grab(&mut self) {
        let Some(mut grab) = self.popup_grab.take() else { return };
        if !grab.has_ended() {
            grab.ungrab(PopupUngrabStrategy::All);
        }
        let keyboard = self.seat.get_keyboard().unwrap();
        let pointer = self.seat.get_pointer().unwrap();
        if keyboard.has_grab(grab.serial()) {
            keyboard.unset_grab(self);
        }
        if pointer.has_grab(grab.serial()) {
            pointer.unset_grab(self, SERIAL_COUNTER.next_serial(), self.start.elapsed().as_millis() as u32);
        }
    }
    fn position_popup(&self, p: &PopupSurface, pos: PositionerState) -> bool {
        let kind = PopupKind::Xdg(p.clone());
        let Ok(root) = find_popup_root_surface(&kind) else { return false };
        let Some(w) = self.windows.iter().find(|w| w.surface() == &root) else { return false };
        // The positioner speaks parent geometry coordinates, including when
        // that parent is itself a popup. Keep every level inside the tile.
        let parent = get_popup_toplevel_coords(&kind);
        let target = Rectangle::new((parent.x.saturating_neg(), parent.y.saturating_neg()).into(), (w.rect.size.w, w.rect.size.h).into());
        p.with_pending_state(|state| {
            state.geometry = pos.get_unconstrained_geometry(target);
            state.positioner = pos;
        });
        true
    }
    pub fn update_surfaces(&self) {
        use smithay::desktop::utils::output_update;
        for w in &self.windows {
            let popups: Vec<_> = PopupManager::popups_for_surface(w.surface()).collect();
            for (output, bounds) in &self.outputs {
                // wl_surface.enter/leave refer to client coordinates, even
                // when only a smaller copy appears on this output.
                let clip = w
                    .visible()
                    .then(|| {
                        w.views().find_map(|v| {
                            let part = v.rect.intersection(*bounds)?;
                            Some(if v.id.is_some() { w.rect } else { part })
                        })
                    })
                    .flatten();
                let overlap = |origin: (i32, i32)| {
                    clip.map(|rect| {
                        Rectangle::new(
                            (rect.loc.x.saturating_sub(origin.0), rect.loc.y.saturating_sub(origin.1)).into(),
                            (rect.size.w, rect.size.h).into(),
                        )
                    })
                };
                output_update(output, overlap(w.origin(w.rect)), w.surface());
                for (popup, at) in &popups {
                    let offset = *at - popup.geometry().loc;
                    output_update(
                        output,
                        overlap((w.rect.loc.x.saturating_add(offset.x), w.rect.loc.y.saturating_add(offset.y))),
                        popup.wl_surface(),
                    );
                }
            }
            // Smithay returns children first. Parent commits trigger another
            // pass, so a submenu follows its parent's acknowledged position.
            for (popup, _) in popups.into_iter().rev() {
                if let PopupKind::Xdg(p) = popup
                    && p.is_initial_configure_sent()
                {
                    let pos = p.with_pending_state(|state| state.positioner);
                    if pos.reactive && self.position_popup(&p, pos) {
                        let _ = p.send_pending_configure();
                    }
                }
            }
        }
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
        self.popups.commit(s);
        let mut root = s.clone();
        while let Some(parent) = get_parent(&root) {
            root = parent;
        }
        if let Some(popup) = self.popups.find_popup(&root) {
            if let PopupKind::Xdg(p) = &popup
                && !p.is_initial_configure_sent()
                && p.send_configure().is_err()
            {
                return;
            }
            if let Ok(top) = find_popup_root_surface(&popup)
                && let Some(w) = self.windows.iter_mut().find(|w| w.surface() == &top)
            {
                self.seq += 1;
                w.commit = self.seq;
            }
            return;
        }
        if let Some(w) = self.windows.iter_mut().find(|w| w.surface() == &root) {
            w.tree.on_commit();
            if let Placement::Views { primary, .. } = w.placement {
                w.present(primary);
            }
            if root != *s {
                return;
            }
            if !w.top().is_initial_configure_sent() {
                w.top().send_configure();
            }
            let mapped = with_renderer_surface_state(s, |st| st.buffer().is_some()).unwrap_or_default();
            let kind = match (w.mapped, mapped) {
                (false, true) => "map",
                (true, false) => {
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
        // Only the inherited connection may create an editor canvas.
        // Winit creates these in output order on one event loop.
        let canvas = top.wl_surface().client().and_then(|client| {
            let state = client.get_data::<ClientState>()?;
            use std::sync::atomic::Ordering::Relaxed;
            state.canvases.try_update(Relaxed, Relaxed, |n| n.checked_sub(1)).ok().map(|n| self.outputs.len() - n)
        });
        let rect = if let Some(i) = canvas { self.outputs[i].1 } else { self.outputs[self.active].1 };
        top.with_pending_state(|s| {
            if self.focus.is_none() {
                s.states.set(State::Activated);
            }
            s.states.set(State::Maximized);
            s.size = Some((rect.size.w, rect.size.h).into());
        });
        self.layout += 1;
        self.note("create", self.seq + 1);
        let base = canvas.is_some();
        // Bound both the inventory datagram and the work of placing it.
        // Leave a slot for a replacement editor even at the guest limit.
        if !base && self.windows.iter().filter(|w| !w.base()).count() >= 64 {
            top.send_close();
            return;
        }
        let w = Window {
            tree: smithay::desktop::Window::new_wayland_window(top),
            rect,
            id: self.seq,
            mapped: false,
            presented: None,
            commit: 0,
            drawn: 0,
            placement: if let Some(index) = canvas {
                Placement::Canvas(index)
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
        if let Some(index) = self.windows.iter().position(|w| w.top() == &top) {
            let w = self.windows.remove(index);
            self.layout += 1;
            self.note("destroy", w.id);
            self.dirty = true;
        }
    }
    fn new_popup(&mut self, p: PopupSurface, pos: PositionerState) {
        if !self.position_popup(&p, pos) || self.popups.track_popup(p.clone().into()).is_err() {
            p.send_popup_done();
        }
    }
    fn popup_destroyed(&mut self, _: PopupSurface) {
        self.dirty = true;
    }
    fn grab(&mut self, p: PopupSurface, seat: WlSeat, serial: Serial) {
        let kind = PopupKind::Xdg(p.clone());
        let Ok(root) = find_popup_root_surface(&kind) else {
            p.send_popup_done();
            return;
        };
        let keyboard = self.seat.get_keyboard().unwrap();
        let pointer = self.seat.get_pointer().unwrap();
        if Seat::from_resource(&seat).as_ref() != Some(&self.seat)
            || !self.windows.iter().any(|w| w.surface() == &root && w.visible() && Some(w.id) == self.focus)
            || !(self.delivered.contains(&serial) || self.popup_grab.as_ref().is_some_and(|g| g.serial() == serial))
            || (pointer.is_grabbed() && !pointer.has_grab(serial) && self.popup_grab.is_none())
        {
            let _ = PopupManager::dismiss_popup(&root, &kind);
            return;
        }
        if let Ok(grab) = self.popups.grab_popup(root, kind, &self.seat, serial) {
            keyboard.set_focus(self, grab.current_grab(), serial);
            keyboard.set_grab(self, PopupKeyboardGrab::new(&grab), serial);
            pointer.set_grab(self, PopupPointerGrab::new(&grab), serial, Focus::Keep);
            self.popup_grab = Some(grab);
        }
    }
    fn reposition_request(&mut self, p: PopupSurface, pos: PositionerState, token: u32) {
        if self.position_popup(&p, pos) {
            p.send_repositioned(token);
        }
    }
}
impl XdgDecorationHandler for Scene {
    fn new_decoration(&mut self, top: ToplevelSurface) {
        top.with_pending_state(|s| s.decoration_mode = Some(Decoration::ServerSide));
        if top.is_initial_configure_sent() {
            top.send_configure();
        }
    }
    fn request_mode(&mut self, top: ToplevelSurface, _: Decoration) {
        XdgDecorationHandler::new_decoration(self, top);
    }
    fn unset_mode(&mut self, top: ToplevelSurface) {
        XdgDecorationHandler::new_decoration(self, top);
    }
}
// Keep the default request_mode (which echoes client requests) for GTK compatibility, matching EWM.
impl KdeDecorationHandler for Scene {
    fn kde_decoration_state(&self) -> &KdeDecorationState {
        &self.kde_decoration
    }
    fn new_decoration(&mut self, _surface: &WlSurface, decoration: &org_kde_kwin_server_decoration::OrgKdeKwinServerDecoration) {
        decoration.mode(org_kde_kwin_server_decoration::Mode::Server);
    }
}
impl OutputHandler for Scene {}
impl FractionalScaleHandler for Scene {
    fn new_fractional_scale(&mut self, surface: WlSurface) {
        // The nested window's host scale is not the scale of its clients.
        let preferred = self.outputs[self.active].0.current_scale().fractional_scale();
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
delegate_kde_decoration!(Scene);
delegate_output!(Scene);
delegate_viewporter!(Scene);
delegate_fractional_scale!(Scene);
delegate_single_pixel_buffer!(Scene);
delegate_seat!(Scene);
delegate_shm!(Scene);
delegate_data_device!(Scene);
delegate_primary_selection!(Scene);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drag_follows_a_resized_copy_without_moving_the_grab_origin() {
        // The pane moved 100 pixels right and now shows a 200x200 client
        // at half size. Its center must still address client pixel 100.
        let copy = View::copy(1, Bounds::new((120, 10).into(), (100, 100).into()), (200, 200).into());
        let start = (20., 10.).into();
        let event = copy.grab_location((170., 60.).into(), (120., 10.).into(), start);
        assert_eq!(event - start, (100., 100.).into());
    }

    #[test]
    fn thin_copies_fill_the_pane_but_previews_show_the_whole_display() {
        for (size, pane, expected) in [((1200, 24), (16, 300), (16, 1)), ((24, 1200), (300, 16), (1, 16))] {
            let rect = Bounds::new((30, 20).into(), pane.into());
            let view = View::copy(1, rect, size.into());
            assert_eq!(view.rect, rect);
            assert_eq!(view.scale.x, view.scale.y);
            let drawn: Extent = Extent::from(size).to_f64().upscale(view.scale).to_i32_round();
            assert!(drawn.w >= pane.0 && drawn.h >= pane.1);
            let preview = View::preview(rect, size.into());
            assert_eq!(preview.rect.size, expected.into());
            assert_eq!(preview.rect.size, Extent::from(size).to_f64().upscale(preview.scale).to_i32_round());
        }
    }
}
