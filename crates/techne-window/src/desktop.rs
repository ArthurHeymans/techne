//! The supervised window inherits a private datagram socket as stdin.
//! Geometry can be sent repeatedly. Launch requests are separate datagrams
//! and must never be replayed as part of drawing or restoring a session.
use crate::{Wake, layout::Rect, screen::Shown};
use std::{
    io,
    os::{fd::AsFd, unix::net::UnixDatagram},
    time::Duration,
};
use techne_editor::{
    attach,
    present::{Input, Snapshot},
};
use winit::event_loop::EventLoopProxy;

fn send(socket: &UnixDatagram, request: &serde_json::Value) -> Result<(), String> {
    let bytes = serde_json::to_vec(request).map_err(|e| e.to_string())?;
    if bytes.len() > 65536 {
        return Err("Desktop request is too long".into());
    }
    socket.send(&bytes).map(|_| ()).map_err(|e| format!("Desktop request: {e}"))
}

pub(super) struct Link {
    index: usize,
    socket: std::sync::Arc<UnixDatagram>,
    state: Option<String>,
    last: Vec<u8>,
}
impl Link {
    pub fn open(proxy: EventLoopProxy<Wake>, count: usize) -> io::Result<Self> {
        let socket = UnixDatagram::from(io::stdin().as_fd().try_clone_to_owned()?);
        socket.peer_addr()?;
        socket.set_write_timeout(Some(Duration::from_millis(1)))?;
        let reader = socket.try_clone()?;
        std::thread::Builder::new().name("desktop-events".into()).spawn(move || {
            let mut buf = vec![0; 65536];
            while let Ok(n) = reader.recv(&mut buf) {
                let Ok(mut state) = serde_json::from_slice::<serde_json::Value>(&buf[..n]) else { break };
                for index in 0..count {
                    state["frame"] = index.into();
                    if proxy.send_event(Wake::Desktop(index, state.to_string())).is_err() {
                        return;
                    }
                }
            }
        })?;
        Ok(Self { index: 0, socket: socket.into(), state: None, last: Vec::new() })
    }
    pub fn frame(&self, index: usize) -> Self {
        Self { index, socket: self.socket.clone(), state: None, last: Vec::new() }
    }
    pub fn launcher(&self) -> impl Fn(Vec<String>, Option<String>) -> Result<(), String> + Send + Sync + Clone + 'static {
        let socket = self.socket.clone();
        move |argv, directory| {
            let (program, args) = argv.split_first().ok_or("Missing program")?;
            send(&socket, &serde_json::json!({ "launch": { "program": program, "args": args, "directory": directory } }))
        }
    }
    pub fn frame_selector(&self) -> impl Fn(i64) -> Result<(), String> + Send + Sync + Clone + 'static {
        let socket = self.socket.clone();
        move |frame| {
            let frame = usize::try_from(frame).map_err(|_| "Invalid frame")?;
            send(&socket, &serde_json::json!({ "frame": frame }))
        }
    }
    /// Each key is a pair of modifier letters (C, M, s) and an XKB name.
    pub fn interceptor(&self) -> impl Fn(Vec<Vec<String>>) -> Result<(), String> + Send + Sync + Clone + 'static {
        let socket = self.socket.clone();
        move |keys| {
            if keys.len() > 64 || keys.iter().any(|key| key.len() != 2) {
                return Err("Expected at most 64 (modifiers key) pairs".into());
            }
            send(&socket, &serde_json::json!({ "intercept": keys }))
        }
    }
    pub fn update(&mut self, state: String, host: &mut attach::Link) {
        self.state = Some(state);
        self.restore(host);
    }
    pub fn restore(&mut self, host: &mut attach::Link) {
        self.last.clear();
        if let Some(state) = &self.state {
            host.send(Input::Desktop { state: state.clone() });
        }
    }
    pub fn place(
        &mut self,
        snap: &Snapshot,
        shown: &[Shown],
        (pad, gap, scale): (f32, f32, f32),
        (w, h): (f32, f32),
        answered_input: bool,
    ) {
        let output = Rect { x: 0., y: 0., w, h };
        let Some(active) = snap.panes.get(snap.focus).and_then(|p| p.display.desktop) else { return };
        let epoch = active.epoch;
        let editing = active.prefix || snap.minibuffer.is_some() || !snap.key_hints.is_empty();
        let mut tiles = Vec::new();
        for (pane, shown) in snap.panes.iter().zip(shown) {
            let Some(place) = pane.display.desktop else { return };
            let id = place.window;
            if place.epoch != epoch {
                return;
            }
            if id == 0 {
                continue;
            }
            let a = shown.area;
            let pane_left = pad + a.left;
            let left = if a.left > 0.0 { (pane_left - gap / 2.0 + scale / 2.0).ceil() } else { 0.0 };
            let right = if a.gap { (pane_left + a.width + gap / 2.0 - scale / 2.0).floor() } else { w };
            let top = a.top.round();
            let bottom = (a.top + a.text).round();
            let tile = Rect { x: left, y: top, w: (right - left).max(0.0), h: (bottom - top).max(0.0) };
            if let Some(r) = tile.intersect(output) {
                tiles.push((id, pane.view, r.x as i32, r.y as i32, r.w as i32, r.h as i32));
            }
        }
        let selected = snap.panes[snap.focus].view;
        let focus = (!editing && tiles.iter().any(|tile| tile.1 == selected)).then_some(selected);
        let bytes = serde_json::to_vec(&(epoch, self.index, focus, tiles)).unwrap();
        // A prefix can borrow keyboard focus and return it between draws.
        // Count answers from the entire frame: the final snapshot alone can
        // be an unrelated focus notification with no answers of its own.
        if (bytes != self.last || answered_input) && self.socket.send(&bytes).is_ok() {
            self.last = bytes;
        }
    }
}
