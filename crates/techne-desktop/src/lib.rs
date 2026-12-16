//! Techne's private Wayland display. The owner has the other ends of
//! stdin/stdout. Clients get only the Wayland socket, not a control socket.
mod applications;
mod control;
mod input;
#[cfg(feature = "kms")]
mod kms;
mod nested;
mod render;
mod scene;
mod supervisor;
use supervisor::Supervisor;

use anyhow::{Result, bail};
use control::{Command, Request};
use scene::{ClientState, Scene};
use smithay::reexports::{
    calloop::{EventLoop, Interest, Mode as Trigger, PostAction, channel, generic::Generic},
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
    #[cfg(feature = "kms")]
    native: Vec<kms::Event>,
    control: Option<Request>,
    closed: bool,
    input: Vec<smithay::backend::winit::WinitEvent>,
}

fn run(args: &[String]) -> Result<()> {
    const USAGE: &str = "usage: techne desktop --kms /dev/dri/cardN [FILE] [-- PROGRAM ARG...]\n       techne desktop [--outputs WxH,WxH] --nested [FILE] [-- PROGRAM ARG...]\n       techne desktop --headless WIDTH HEIGHT (controlled by (techne desktop))";
    let (outputs, args) = match args {
        [flag, spec, rest @ ..] if flag == "--outputs" => (Some(spec), rest),
        _ => (None, args),
    };
    enum Mode<'a> {
        Headless,
        Nested,
        Console(&'a str),
    }
    let (mode, size, interactive) = match args {
        [mode, w, h] if mode == "--headless" || mode == "--nested-control" => {
            let backend = if mode == "--headless" { Mode::Headless } else { Mode::Nested };
            (backend, scene::size(w.parse()?, h.parse()?)?, None)
        }
        [mode, card, rest @ ..] if mode == "--kms" && outputs.is_none() => (Mode::Console(card), scene::Extent::default(), Some(rest)),
        [mode, rest @ ..] if mode == "--nested" => (Mode::Nested, scene::size(1280, 800)?, Some(rest)),
        [help] if help == "--help" => {
            println!("{USAGE}");
            return Ok(());
        }
        _ => bail!(USAGE),
    };
    let start = if let Some(rest) = interactive {
        let mut parts = rest.splitn(2, |arg| arg == "--");
        let files = parts.next().unwrap();
        if files.len() > 1 {
            bail!(USAGE)
        }
        Some((files.first(), parts.next()))
    } else {
        None
    };
    let mut screens = Vec::new();
    let size = if let Some(spec) = outputs {
        let mut width = 0;
        let mut height = 0;
        for part in spec.split(',') {
            if screens.len() == 8 {
                bail!("at most eight outputs");
            }
            let Some((w, h)) = part.split_once('x') else { bail!(USAGE) };
            let extent = scene::size(w.parse()?, h.parse()?)?;
            screens.push(scene::Bounds::new((width, 0).into(), extent));
            width += extent.w;
            height = height.max(extent.h);
        }
        scene::size(width, height)?
    } else {
        size
    };
    let dir = tempfile::Builder::new().prefix("techne-desktop-").tempdir()?;
    let socket = ListeningSocket::bind_absolute(dir.path().join("wayland-0"))?;
    let mut display = Display::<Scene>::new()?;
    let mut events = EventLoop::<Wake>::try_new()?;
    let handle = events.handle();
    let (mut renderer, size) = match mode {
        Mode::Headless => (render::Backend::headless()?, size),
        #[cfg(feature = "kms")]
        Mode::Console(card) => {
            let (console, extent) = kms::Console::open(card.as_ref(), &mut events, &mut screens)?;
            (render::Backend::Console(Box::new(console)), extent)
        }
        #[cfg(not(feature = "kms"))]
        Mode::Console(card) => bail!("to drive {card}, build techne-cli with --features kms"),
        Mode::Nested => {
            let (renderer, actual) = nested::open(&handle, size)?;
            (renderer, if screens.len() > 1 { size } else { actual })
        }
    };
    if screens.len() <= 1 {
        screens = vec![scene::Bounds::from_size(size)];
    }
    let mut scene = Scene::new(&display.handle(), size, &screens, &renderer)?;
    // Keep ownership of the display in this loop. No mutable aliases to
    // Wayland state, even in event callbacks.
    for fd in [socket.as_fd(), display.as_fd()] {
        handle.insert_source(Generic::new(fd.try_clone_to_owned()?, Interest::READ, Trigger::Level), |_, _, _| Ok(PostAction::Continue))?;
    }
    let mut supervisor = None;
    let mut guests = applications::Applications::new(dir.path())?;
    if let Some((file, program)) = start {
        supervisor = Some(Supervisor::spawn(dir.path(), file.map(Into::into), &handle, &mut scene)?);
        if let Some([name, args @ ..]) = program {
            guests.launch(applications::Launch { program: name.clone(), args: args.to_vec(), directory: None })?;
        }
    } else {
        let (tx, rx) = channel::channel();
        handle
            .insert_source(rx, |event, _, wake| match event {
                channel::Event::Msg(request) => wake.control = Some(request),
                channel::Event::Closed => wake.closed = true,
            })
            .map_err(|e| e.error)?;
        control::start(tx, dir.path())?;
    }
    let mut wake = Wake::default();
    let mut next_frame = Instant::now();
    let mut waiting: Option<(u64, Instant, Request)> = None;
    loop {
        let reap = supervisor.as_ref().map(|_| Instant::now() + Duration::from_millis(200));
        let redraw = (scene.dirty && renderer.ready(&scene)).then_some(next_frame);
        let deadline = redraw.into_iter().chain(waiting.as_ref().map(|w| w.1)).chain(reap).min();
        events.dispatch(deadline.map(|d| d.saturating_duration_since(Instant::now())), &mut wake)?;
        if wake.closed {
            return Ok(());
        }
        while let Some(stream) = socket.accept()? {
            display.handle().insert_client(stream, Arc::new(ClientState::default()))?;
        }
        display.dispatch_clients(&mut scene)?;
        scene.refresh();
        #[cfg(feature = "kms")]
        if let render::Backend::Console(console) = &mut renderer {
            for event in wake.native.drain(..) {
                if let Err(e) = console.dispatch(&mut scene, event) {
                    eprintln!("techne: seat event: {e:#}");
                    scene.dirty = true;
                }
            }
            console.recover(&mut scene);
        }
        for event in wake.input.drain(..) {
            if !nested::handle(&mut scene, &renderer, event)? {
                return Ok(());
            }
        }

        if let Some(owner) = &mut supervisor
            && !owner.dispatch(dir.path(), &handle, &mut scene, &mut guests)?
        {
            return Ok(());
        }
        if scene.dirty && renderer.ready(&scene) && Instant::now() >= next_frame {
            match renderer.draw(&mut scene, false) {
                // Losing DRM master may precede the seat notification. Do
                // not disconnect every client for a failed page flip.
                Err(e) if matches!(mode, Mode::Console(_)) => {
                    eprintln!("techne: scanout: {e:#}");
                    next_frame = Instant::now() + Duration::from_millis(250);
                }
                Err(e) => return Err(e),
                Ok(_) if matches!(mode, Mode::Console(_)) => next_frame = Instant::now(),
                Ok(_) => next_frame = Instant::now() + Duration::from_millis(16),
            }
        }
        scene.resume_keys();
        if waiting.as_ref().is_some_and(|(seq, deadline, _)| scene.seq != *seq || Instant::now() >= *deadline) {
            // A deadline is a reply too. Re-dispatching Next here would arm
            // the same wait forever on an idle display.
            if let Some((_, _, req)) = waiting.take() {
                req.answer(Ok(scene.state()), None);
            }
        }
        if let Some(req) = wake.control.take() {
            match req.cmd {
                Command::Next(seq, ms) if seq == scene.seq && ms != 0 => {
                    waiting = Some((seq, Instant::now() + Duration::from_millis(ms.min(1000)), req));
                }
                Command::Editor(ref file) if supervisor.is_none() => {
                    let file = (!file.is_empty()).then(|| file.into());
                    let result = Supervisor::spawn(dir.path(), file, &handle, &mut scene).map(|owner| {
                        supervisor = Some(owner);
                        scene.state()
                    });
                    req.answer(result, None);
                }
                Command::Restart => {
                    let result = supervisor
                        .as_mut()
                        .ok_or_else(|| anyhow::anyhow!("no supervised editor"))
                        .and_then(Supervisor::restart)
                        .map(|()| scene.state());
                    req.answer(result, None);
                }
                Command::Editor(_) => req.answer(Err(anyhow::anyhow!("editor already running")), None),
                Command::Layout(..) if supervisor.is_some() => req.answer(Err(anyhow::anyhow!("editor owns layout")), None),
                Command::Look(..) | Command::Click(..) if !renderer.ready(&scene) => {
                    req.answer(Err(anyhow::anyhow!("host resize pending")), None);
                }
                Command::Look(_, id) => {
                    let capture = renderer
                        .draw(&mut scene, id == 0)
                        .and_then(|pixels| if id == 0 { Ok(pixels) } else { renderer.isolate(&scene, id).map(Some) });
                    match capture {
                        Ok(image) => req.answer(Ok(scene.state()), image),
                        Err(e) => req.answer(Err(e), None),
                    }
                }

                Command::Resize(..) if matches!(renderer, render::Backend::Nested { .. }) => {
                    req.answer(Err(anyhow::anyhow!("resize the host window")), None)
                }
                _ => req.answer(scene.execute(&req.cmd), None),
            }
        }
        display.flush_clients()?;
    }
}
