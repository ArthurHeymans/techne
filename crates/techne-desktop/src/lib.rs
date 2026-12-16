//! Techne's private Wayland display. The owner has the other ends of
//! stdin/stdout. Clients get only the Wayland socket, not a control socket.
mod control;
mod input;
mod nested;
mod render;
mod scene;

use anyhow::{Result, bail};
use control::{Command, Request};
use scene::{ClientState, Scene};
use smithay::reexports::{
    calloop::{EventLoop, Interest, Mode, PostAction, channel, generic::Generic},
    wayland_server::{Display, ListeningSocket},
};
use std::{
    os::fd::AsFd,
    process::ExitCode,
    sync::Arc,
    time::{Duration, Instant},
};

pub fn main(args: Vec<String>) -> ExitCode {
    match run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("techne desktop: {err:#}");
            ExitCode::FAILURE
        }
    }
}

#[derive(Default)]
struct Wake {
    control: Option<Request>,
    closed: bool,
    input: Vec<smithay::backend::winit::WinitEvent>,
}

fn run(args: &[String]) -> Result<()> {
    let [mode, width, height] = args else { bail!("usage: techne desktop --headless WIDTH HEIGHT (controlled by (techne desktop))") };
    if mode != "--headless" && mode != "--nested-control" {
        bail!("expected --headless or --nested-control")
    }
    let size = scene::size(width.parse()?, height.parse()?)?;
    let dir = tempfile::Builder::new().prefix("techne-desktop-").tempdir()?;
    let socket = ListeningSocket::bind_absolute(dir.path().join("wayland-0"))?;
    let mut display = Display::<Scene>::new()?;
    let mut events = EventLoop::<Wake>::try_new()?;
    let handle = events.handle();
    let (mut renderer, size) = if mode == "--headless" { (render::Backend::headless()?, size) } else { nested::open(&handle, size)? };
    let mut scene = Scene::new(&display.handle(), size)?;
    // Keep ownership of the display in this loop. No mutable aliases to
    // Wayland state, even in event callbacks.
    for fd in [socket.as_fd(), display.as_fd()] {
        handle.insert_source(Generic::new(fd.try_clone_to_owned()?, Interest::READ, Mode::Level), |_, _, _| Ok(PostAction::Continue))?;
    }
    let (tx, rx) = channel::channel();
    handle
        .insert_source(rx, |event, _, wake| match event {
            channel::Event::Msg(request) => wake.control = Some(request),
            channel::Event::Closed => wake.closed = true,
        })
        .map_err(|e| e.error)?;
    control::start(tx, dir.path())?;
    let mut wake = Wake::default();
    let mut next_frame = Instant::now();
    let mut waiting: Option<(u64, Instant, Request)> = None;
    loop {
        let deadline = scene.dirty.then_some(next_frame).into_iter().chain(waiting.as_ref().map(|w| w.1)).min();
        events.dispatch(deadline.map(|d| d.saturating_duration_since(Instant::now())), &mut wake)?;
        if wake.closed {
            return Ok(());
        }
        while let Some(stream) = socket.accept()? {
            display.handle().insert_client(stream, Arc::new(ClientState::default()))?;
        }
        display.dispatch_clients(&mut scene)?;
        scene.refresh();
        for event in wake.input.drain(..) {
            if !nested::handle(&mut scene, event)? {
                return Ok(());
            }
        }
        if scene.dirty && Instant::now() >= next_frame {
            renderer.draw(&mut scene, false)?;
            next_frame = Instant::now() + Duration::from_millis(16);
        }
        if waiting.as_ref().is_some_and(|(seq, deadline, _)| scene.seq != *seq || Instant::now() >= *deadline) {
            wake.control = waiting.take().map(|w| w.2);
        }
        if let Some(req) = wake.control.take() {
            match req.cmd {
                Command::Next(seq, ms) if seq == scene.seq && ms != 0 => {
                    waiting = Some((seq, Instant::now() + Duration::from_millis(ms.min(1000)), req));
                }
                Command::Look(_) => {
                    let pixels = renderer.draw(&mut scene, true)?;
                    req.answer(Ok(scene.state()), pixels);
                }

                Command::Resize(..) if matches!(renderer, render::Backend::Nested(_)) => {
                    req.answer(Err(anyhow::anyhow!("resize the host window")), None)
                }
                _ => req.answer(scene.execute(&req.cmd), None),
            }
        }
        display.flush_clients()?;
    }
}
