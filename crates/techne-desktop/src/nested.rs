//! The host window is an output and an input device, not a second layout.
use crate::{
    Wake,
    render::Backend,
    scene::{self, Extent, Scene},
};
use anyhow::Result;
use smithay::{
    backend::{
        input::{AbsolutePositionEvent, Axis, ButtonState, InputEvent, KeyState, KeyboardKeyEvent, PointerAxisEvent, PointerButtonEvent},
        winit::{self, WinitEvent},
    },
    input::pointer::AxisFrame,
    reexports::{
        calloop::LoopHandle,
        winit::{dpi::PhysicalSize, window::Window},
    },
};

pub fn open(handle: &LoopHandle<'_, Wake>, size: Extent) -> Result<(Backend, Extent)> {
    let attrs = Window::default_attributes().with_title("Techne desktop").with_inner_size(PhysicalSize::new(size.w as u32, size.h as u32));
    let (backend, events) = winit::init_from_attributes(attrs).map_err(|e| anyhow::anyhow!("{e}"))?;
    handle.insert_source(events, |ev, _, wake| wake.input.push(ev)).map_err(|e| e.error)?;
    let size = backend.window_size();
    Ok((Backend::Nested(Box::new(backend)), scene::size(size.w, size.h)?))
}

pub fn handle(s: &mut Scene, event: WinitEvent) -> Result<bool> {
    match event {
        WinitEvent::CloseRequested => return Ok(false),
        WinitEvent::Redraw => s.dirty = true,
        WinitEvent::Resized { size, .. } => {
            if let Ok(valid) = scene::size(size.w, size.h) {
                s.resize(valid);
            }
        }
        WinitEvent::Focus(false) => {
            for k in s.seat.get_keyboard().unwrap().pressed_keys() {
                s.key(k, KeyState::Released);
            }
        }
        WinitEvent::Input(event) => match event {
            InputEvent::Keyboard { event } => s.host_key(event.key_code(), event.state()),
            InputEvent::PointerMotionAbsolute { event } => {
                let xy = event.position_transformed((s.size.w, s.size.h).into());
                s.motion(xy, None)?;
            }
            InputEvent::PointerButton { event } => {
                if event.state() == ButtonState::Pressed {
                    let pointer = s.seat.get_pointer().unwrap();
                    if !pointer.is_grabbed()
                        && let Some(id) = s.motion(pointer.current_location(), None)?
                    {
                        s.select_window(id);
                    }
                }
                s.button(event.button_code(), event.state());
            }
            InputEvent::PointerAxis { event } => {
                let mut frame = AxisFrame::new(s.start.elapsed().as_millis() as u32).source(event.source());
                for axis in [Axis::Horizontal, Axis::Vertical] {
                    if let Some(value) = event.amount(axis).or_else(|| event.amount_v120(axis).map(|a| a / 8.)) {
                        frame = frame.value(axis, value);
                    }
                    if let Some(value) = event.amount_v120(axis) {
                        frame = frame.v120(axis, value as i32);
                    }
                }
                let pointer = s.seat.get_pointer().unwrap();
                if !pointer.is_grabbed() {
                    s.motion(pointer.current_location(), None)?;
                }
                pointer.axis(s, frame);
                pointer.frame(s);
            }
            _ => {}
        },
        _ => {}
    }
    Ok(true)
}
