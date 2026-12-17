//! Validate the intended recipient and the entire sequence before pressing
//! anything. Dispatch a chord and its releases without yielding to clients.
use crate::scene::{Scene, View};
use anyhow::{Result, bail, ensure};
use smithay::{
    backend::input::{Axis, AxisSource, ButtonState, KeyState},
    desktop::WindowSurfaceType,
    input::{
        keyboard::{FilterResult, Keycode, ModifiersState, xkb},
        pointer::{AxisFrame, ButtonEvent, MotionEvent},
    },
    utils::{Logical, Point, SERIAL_COUNTER},
};

fn resolve(map: &xkb::Keymap, name: &str) -> Result<(Keycode, bool)> {
    ensure!(!name.contains('\0') && !name.is_empty(), "invalid key");
    let symbol = if name.chars().count() == 1 {
        xkb::utf32_to_keysym(name.chars().next().unwrap() as u32)
    } else {
        xkb::keysym_from_name(name, xkb::KEYSYM_NO_FLAGS)
    };
    ensure!(symbol.raw() != 0, "unknown key {name}");
    for level in 0..=1 {
        for code in map.min_keycode().raw()..=map.max_keycode().raw() {
            let code = Keycode::new(code);
            if map.key_get_syms_by_level(code, 0, level) == [symbol] {
                return Ok((code, level == 1));
            }
        }
    }
    bail!("key {name} not on this keyboard")
}

/// A key that leaves a focused application for the editor. Scheme sends
/// these from its keymaps; Shift is part of the resolved symbol.
#[derive(Clone, Copy)]
pub struct Escape {
    ctrl: bool,
    alt: bool,
    logo: bool,
    /// A character's symbol already says whether Shift was held. A named
    /// key's (F1, Left, Return) does not, so it must match Shift too.
    shift: Option<bool>,
    symbol: xkb::Keysym,
}
impl Escape {
    fn parse(mods: &str, name: &str) -> Option<Self> {
        let (symbol, shift) = match name.chars().collect::<Vec<_>>()[..] {
            [c] if !mods.contains('S') => (xkb::utf32_to_keysym(c as u32), None),
            [_] => return None,
            _ if !name.contains('\0') => (xkb::keysym_from_name(name, xkb::KEYSYM_NO_FLAGS), Some(mods.contains('S'))),
            _ => return None,
        };
        let valid = symbol.raw() != 0 && mods.chars().all(|m| matches!(m, 'C' | 'M' | 's' | 'S'));
        valid.then(|| Self { ctrl: mods.contains('C'), alt: mods.contains('M'), logo: mods.contains('s'), shift, symbol })
    }
    fn matches(&self, mods: &ModifiersState, symbol: xkb::Keysym) -> bool {
        (self.ctrl, self.alt, self.logo) == (mods.ctrl, mods.alt, mods.logo)
            && self.shift.is_none_or(|shift| shift == mods.shift)
            && self.symbol == symbol
    }
}

#[derive(Clone, Copy)]
pub struct PointerView {
    window: u64,
    start: View,
    origin: Point<f64, Logical>,
}

impl PointerView {
    fn local(self, scene: &Scene, point: Point<f64, Logical>) -> Point<f64, Logical> {
        // ClickGrab subtracts the surface origin it saved at press time.
        // Preserve that origin, but invert the transform used to paint the
        // grabbed copy now, even when the pointer has left its rectangle.
        let current = scene.windows.iter().find(|w| w.id == self.window).and_then(|w| {
            let view = w.views().find(|view| view.id == self.start.id)?;
            Some((view, Point::<i32, Logical>::from(w.origin(view.rect)).to_f64()))
        });
        let (view, origin) = current.unwrap_or((self.start, self.origin));
        view.grab_location(point, origin, self.origin)
    }
}

impl View {
    pub(crate) fn grab_location(
        self,
        point: Point<f64, Logical>,
        origin: Point<f64, Logical>,
        start: Point<f64, Logical>,
    ) -> Point<f64, Logical> {
        start + (self.local(point) - origin)
    }
    fn local(self, location: Point<f64, Logical>) -> Point<f64, Logical> {
        let at = Point::<f64, Logical>::from((self.rect.loc.x as f64, self.rect.loc.y as f64));
        at + (location - at).downscale(self.scale)
    }
}

impl Scene {
    /// Replace the escape keys. Drop names this keyboard library cannot
    /// resolve rather than the whole list.
    pub fn set_intercept(&mut self, keys: &[(String, String)]) {
        self.intercept = keys.iter().take(64).filter_map(|(mods, name)| Escape::parse(mods, name)).collect();
        self.note("intercept", self.intercept.len() as u64);
    }
    pub fn keys(&mut self, id: u64, keys: &[Vec<String>]) -> Result<()> {
        let keyboard = self.seat.get_keyboard().unwrap();
        let popup = self.popup_grab.as_ref().and_then(|g| g.current_grab());
        ensure!(
            self.focus == Some(id)
                && self
                    .windows
                    .iter()
                    .any(|w| w.id == id && w.visible() && Some(popup.as_ref().unwrap_or(w.surface())) == keyboard.current_focus().as_ref()),
            "target not focused"
        );
        ensure!(
            keyboard.pressed_keys().is_empty()
                && (!keyboard.is_grabbed() || self.popup_grab.as_ref().is_some_and(|g| keyboard.has_grab(g.serial()))),
            "keyboard busy"
        );
        ensure!(!keys.is_empty() && keys.len() <= 256, "expected 1 to 256 chords");
        let chords = keyboard.with_xkb_state(self, |state| -> Result<Vec<Vec<Keycode>>> {
            let guard = state.xkb().lock().unwrap();
            // SAFETY: only numeric keycodes escape this locked XKB context.
            let map = unsafe { guard.keymap() };
            keys.iter()
                .map(|chord| {
                    ensure!(!chord.is_empty() && chord.len() <= 5, "invalid chord");
                    let mut codes = vec![];
                    for name in chord {
                        let (key, shift) = resolve(map, name)?;
                        if shift {
                            let (modifier, _) = resolve(map, "Shift_L")?;
                            if !codes.contains(&modifier) {
                                codes.push(modifier);
                            }
                        }
                        ensure!(!codes.contains(&key), "duplicate key in chord");
                        codes.push(key);
                    }
                    Ok(codes)
                })
                .collect()
        })?;
        for chord in chords {
            for k in &chord {
                self.key(*k, KeyState::Pressed);
            }
            for k in chord.into_iter().rev() {
                self.key(k, KeyState::Released);
            }
        }
        self.note("keys", id);
        Ok(())
    }
    /// A physical prefix can switch to editor command entry. Targeted input
    /// never follows this path: it must not be redirected to another client.
    pub fn host_key(&mut self, key: Keycode, state: KeyState) {
        if !self.deferred_keys.is_empty() {
            if self.deferred_keys.len() >= 256 {
                self.cancel_deferred_keys();
            } else {
                self.deferred_keys.push((key, state));
            }
            return;
        }
        if state == KeyState::Pressed
            && let Some(base) = self.canvas(self.active)
            && self.focus != Some(base)
        {
            let keyboard = self.seat.get_keyboard().unwrap();
            let mods = keyboard.modifier_state();
            let symbol = keyboard.with_xkb_state(self, |state| {
                let guard = state.xkb().lock().unwrap();
                // SAFETY: the keysym is copied while the keymap is locked.
                unsafe { guard.state() }.key_get_one_sym(key)
            });
            if self.intercept.iter().any(|escape| escape.matches(&mods, symbol)) {
                // The click goes over the policy socket and keys over
                // Wayland. Don't let a shortcut overtake its selection.
                if self.select.is_some() || self.applied_epoch.is_none() {
                    self.deferred_keys.push((key, state));
                    return;
                }
                self.focus(Some(base));
            }
        }
        self.key(key, state);
    }
    pub fn resume_keys(&mut self) {
        if self.applied_epoch.is_some() && self.select.is_none() {
            for (key, state) in std::mem::take(&mut self.deferred_keys) {
                self.host_key(key, state);
            }
        }
    }
    pub fn cancel_deferred_keys(&mut self) {
        if !self.deferred_keys.is_empty() {
            self.deferred_keys.clear();
            // The modifier preceding the prefix was already delivered.
            for key in self.seat.get_keyboard().unwrap().pressed_keys() {
                self.key(key, KeyState::Released);
            }
        }
    }
    pub fn key(&mut self, key: Keycode, state: KeyState) {
        let time = self.start.elapsed().as_millis() as u32;
        let serial = SERIAL_COUNTER.next_serial();
        let keyboard = self.seat.get_keyboard().unwrap();
        keyboard.input::<(), _>(self, key, state, serial, time, |_, _, _| FilterResult::Forward);
        self.record_input(serial, keyboard.current_focus());
    }
    pub fn motion(&mut self, location: Point<f64, Logical>, expected: Option<u64>) -> Result<Option<u64>> {
        let hit = self.windows.iter().rev().filter(|w| w.visible()).find_map(|w| {
            let view = w.views().find(|v| v.rect.to_f64().contains((location.x, location.y)))?;
            let origin = Point::<i32, Logical>::from(w.origin(view.rect)).to_f64();
            let point = view.local(location) - origin;
            let target = w.tree.surface_under(point, WindowSurfaceType::ALL).map(|(surface, offset)| (surface, point - offset.to_f64()));
            (target.is_some() || view.id.is_some()).then_some((w.id, target, PointerView { window: w.id, start: view, origin }))
        });
        let id = hit.as_ref().map(|v| v.0);
        ensure!(expected.is_none() || expected == id, "pointer target changed");
        let pointer = self.seat.get_pointer().unwrap();
        self.pointer_location = location;
        let location = if !pointer.is_grabbed() || self.popup_grab.is_some() {
            if self.scrolling.contains(&true) && pointer.current_focus().as_ref() != hit.as_ref().and_then(|v| v.1.as_ref().map(|t| &t.0)) {
                self.end_scroll();
            }
            self.pointer_view = hit.as_ref().map(|v| v.2);
            self.pointer_view.map_or(location, |v| v.start.local(location))
        } else {
            self.pointer_view.map_or(location, |v| v.local(self, location))
        };
        let event = MotionEvent { location, serial: SERIAL_COUNTER.next_serial(), time: self.start.elapsed().as_millis() as u32 };
        // Smithay keeps this destination for DnD and for focus restoration
        // after a drag. Express its origin in the event's coordinate space,
        // even if the drag started in a differently scaled view.
        let focus = hit.and_then(|v| v.1).map(|(surface, point)| (surface, location - point));
        pointer.motion(self, focus, &event);
        pointer.frame(self);
        Ok(id)
    }
    pub fn select_pointer(&mut self) -> Result<()> {
        if !self.seat.get_pointer().unwrap().is_grabbed()
            && let Some(id) = self.motion(self.pointer_location, None)?
        {
            self.select_window(id, self.pointer_view.and_then(|v| v.start.id));
        }
        Ok(())
    }
    pub fn scroll<B: smithay::backend::input::InputBackend>(
        &mut self,
        event: impl smithay::backend::input::PointerAxisEvent<B>,
    ) -> Result<()> {
        let pointer = self.seat.get_pointer().unwrap();
        if !pointer.is_grabbed() {
            self.motion(self.pointer_location, None)?;
        }
        if event.source() != AxisSource::Finger {
            self.end_scroll();
        }
        let mut frame = AxisFrame::new(self.start.elapsed().as_millis() as u32).source(event.source());
        for (active, axis) in self.scrolling.iter_mut().zip([Axis::Horizontal, Axis::Vertical]) {
            if let Some(value) = event.amount(axis).or_else(|| event.amount_v120(axis).map(|a| a / 8.)) {
                *active = value != 0. && event.source() == AxisSource::Finger;
                frame = if value == 0. && event.source() == AxisSource::Finger { frame.stop(axis) } else { frame.value(axis, value) };
            }
            if let Some(value) = event.amount_v120(axis) {
                frame = frame.v120(axis, value as i32);
            }
        }
        pointer.axis(self, frame);
        pointer.frame(self);
        Ok(())
    }
    pub fn end_scroll(&mut self) {
        if !self.scrolling.contains(&true) {
            return;
        }
        let mut frame = AxisFrame::new(self.start.elapsed().as_millis() as u32).source(AxisSource::Finger);
        for (active, axis) in std::mem::take(&mut self.scrolling).into_iter().zip([Axis::Horizontal, Axis::Vertical]) {
            if active {
                frame = frame.stop(axis);
            }
        }
        let pointer = self.seat.get_pointer().unwrap();
        pointer.axis(self, frame);
        pointer.frame(self);
    }
    pub fn button(&mut self, button: u32, state: ButtonState) {
        let pointer = self.seat.get_pointer().unwrap();
        let event = ButtonEvent { button, state, serial: SERIAL_COUNTER.next_serial(), time: self.start.elapsed().as_millis() as u32 };
        let recipient = pointer.current_focus();
        pointer.button(self, &event);
        self.record_input(event.serial, recipient);
        pointer.frame(self);
    }
    pub fn click(&mut self, id: u64, x: i32, y: i32) -> Result<()> {
        let pointer = self.seat.get_pointer().unwrap();
        ensure!(
            !pointer.is_grabbed() || (self.focus == Some(id) && self.popup_grab.as_ref().is_some_and(|g| pointer.has_grab(g.serial()))),
            "pointer busy"
        );
        self.motion((f64::from(x), f64::from(y)).into(), Some(id))?;
        self.select_window(id, self.pointer_view.and_then(|v| v.start.id));
        self.button(0x110, ButtonState::Pressed);
        self.button(0x110, ButtonState::Released);
        self.note("click", id);
        Ok(())
    }
}
