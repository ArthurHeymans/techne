//! Validate the intended recipient and the entire sequence before pressing
//! anything. Dispatch a chord and its releases without yielding to clients.
use crate::scene::Scene;
use anyhow::{Result, bail, ensure};
use smithay::{
    backend::input::{ButtonState, KeyState},
    desktop::WindowSurfaceType,
    input::{
        keyboard::{FilterResult, Keycode, xkb},
        pointer::{ButtonEvent, MotionEvent},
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

impl Scene {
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
            // Shift is already reflected in the resolved symbol for M-&.
            if matches!(
                (mods.ctrl, mods.alt, mods.logo, symbol),
                (true, _, _, xkb::Keysym::x)
                    | (_, true, _, xkb::Keysym::x)
                    | (false, true, false, xkb::Keysym::ampersand)
                    | (false, false, true, xkb::Keysym::d)
            ) {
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
        let local = |v: crate::scene::View| {
            let at = Point::<f64, Logical>::from((v.rect.loc.x as f64, v.rect.loc.y as f64));
            at + (location - at).downscale(v.scale)
        };
        let hit = self.windows.iter().rev().filter(|w| w.visible()).find_map(|w| {
            let view = w.views().find(|v| v.pane.to_f64().contains((location.x, location.y)))?;
            // A pane owns its padding, but there is no client pixel to
            // click there. Never fall through to the editor underneath it.
            let target = if view.rect.to_f64().contains((location.x, location.y)) {
                let point = local(view) - Point::<i32, Logical>::from(w.origin(view.rect)).to_f64();
                w.tree.surface_under(point, WindowSurfaceType::ALL).map(|(surface, offset)| (surface, point - offset.to_f64()))
            } else {
                None
            };
            (target.is_some() || view.id.is_some()).then_some((w.id, target, view))
        });
        let id = hit.as_ref().map(|v| v.0);
        ensure!(expected.is_none() || expected == id, "pointer target changed");
        let pointer = self.seat.get_pointer().unwrap();
        self.pointer_location = location;
        // An implicit drag keeps its starting surface and transform, even
        // when the pointer leaves the copy in which the drag started.
        if !pointer.is_grabbed() || self.popup_grab.is_some() {
            self.pointer_view = hit.as_ref().map(|v| v.2);
        }
        let location = self.pointer_view.map_or(location, local);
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
            self.select_window(id, self.pointer_view.and_then(|v| v.id));
        }
        Ok(())
    }
    pub fn scroll<B: smithay::backend::input::InputBackend>(
        &mut self,
        event: impl smithay::backend::input::PointerAxisEvent<B>,
    ) -> Result<()> {
        use smithay::{backend::input::Axis, input::pointer::AxisFrame};
        let mut frame = AxisFrame::new(self.start.elapsed().as_millis() as u32).source(event.source());
        for axis in [Axis::Horizontal, Axis::Vertical] {
            if let Some(value) = event.amount(axis).or_else(|| event.amount_v120(axis).map(|a| a / 8.)) {
                frame = frame.value(axis, value);
            }
            if let Some(value) = event.amount_v120(axis) {
                frame = frame.v120(axis, value as i32);
            }
        }
        let pointer = self.seat.get_pointer().unwrap();
        if !pointer.is_grabbed() {
            self.motion(self.pointer_location, None)?;
        }
        pointer.axis(self, frame);
        pointer.frame(self);
        Ok(())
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
        self.select_window(id, self.pointer_view.and_then(|v| v.id));
        self.button(0x110, ButtonState::Pressed);
        self.button(0x110, ButtonState::Released);
        self.note("click", id);
        Ok(())
    }
}
