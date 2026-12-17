//! The host window is an output and an input device, not a second layout.
use crate::{
    Wake,
    render::Backend,
    scene::{self, Extent, Scene},
};
use anyhow::Result;
use smithay::{
    backend::{
        input::{AbsolutePositionEvent, ButtonState, InputEvent, KeyState, KeyboardKeyEvent, PointerButtonEvent},
        winit::{self, WinitEvent},
    },
    reexports::{
        calloop::LoopHandle,
        winit::{dpi::PhysicalSize, window::Window},
    },
};

pub fn open(handle: &LoopHandle<'_, Wake>, size: Extent) -> Result<(Backend, Extent)> {
    let attrs = Window::default_attributes().with_title("Techne desktop").with_inner_size(PhysicalSize::new(size.w as u32, size.h as u32));
    let (backend, events) = winit::init_from_attributes(attrs).map_err(|e| anyhow::anyhow!("{e}"))?;
    handle.insert_source(events, |ev, _, wake| wake.input.push(ev)).map_err(|e| e.error)?;
    let actual = backend.window_size();
    let initial = accepted_size(backend.window(), actual, size);
    Ok((Backend::Nested { host: Box::new(backend), preview: None }, initial))
}

// A window manager can ignore a resize request or apply it asynchronously.
// Keep the last accepted scene and suspend binding and pointer transforms
// until the actual EGL window and scene have the same size again.
fn accepted_size(window: &Window, actual: Extent, previous: Extent) -> Extent {
    if let Ok(valid) = scene::size(actual.w, actual.h) {
        return valid;
    }
    if !actual.is_empty() {
        let requested = PhysicalSize::new(previous.w as u32, previous.h as u32);
        if let Some(new) = window.request_inner_size(requested)
            && let Ok(valid) = scene::size(new.width as i32, new.height as i32)
        {
            return valid;
        }
    }
    previous
}

pub fn handle(s: &mut Scene, backend: &Backend, event: WinitEvent) -> Result<bool> {
    let Backend::Nested { host, .. } = backend else { unreachable!("only a nested output has host events") };
    match event {
        WinitEvent::CloseRequested => return Ok(false),
        WinitEvent::Redraw => s.dirty = true,
        WinitEvent::Resized { size, .. } => {
            s.resize(accepted_size(host.window(), size, s.size));
            s.dirty = true;
        }
        WinitEvent::Focus(false) => {
            s.cancel_deferred_keys();
            for k in s.seat.get_keyboard().unwrap().pressed_keys() {
                s.key(k, KeyState::Released);
            }
        }
        WinitEvent::Input(event) => match event {
            InputEvent::Keyboard { event } => s.host_key(event.key_code(), event.state()),
            InputEvent::PointerButton { event } if event.state() == ButtonState::Released => s.button(event.button_code(), event.state()),
            _ if !backend.ready(s) => {}
            InputEvent::PointerMotionAbsolute { event } => {
                let actual = host.window_size();
                let view = s.preview(actual);
                let xy = event.position_transformed((actual.w, actual.h).into());
                s.motion((xy - smithay::utils::Point::from((view.rect.loc.x as f64, view.rect.loc.y as f64))).downscale(view.scale), None)?;
            }
            InputEvent::PointerButton { event } => {
                if event.state() == ButtonState::Pressed {
                    s.select_pointer()?;
                }
                s.button(event.button_code(), event.state());
            }
            InputEvent::PointerAxis { event } => s.scroll(event)?,
            _ => {}
        },
        _ => {}
    }
    Ok(true)
}
