// SPDX-License-Identifier: MPL-2.0
//! Win32 keyboard sampling for the CPUI player.
//!
//! The CPUI window does not deliver held key state to the emulation loop, so the player
//! worker polls `GetAsyncKeyState` at its own cadence. That keeps held game keys working
//! independently of CPUI's redraw cadence and of which window has focus. Key names are
//! resolved through [`crate::settings::KeyMap`] so the default bindings and any
//! `settings.json` remaps apply unchanged.
//!
//! Hotkeys are sampled the same way; the worker turns state *edges* into action counters
//! on [`crate::player::Shared`] which the CPUI `App::ui` consumes. A key explicitly bound
//! to a game button wins over the default shortcut (except Escape), matching the GPUI
//! player.

use crate::settings::{GameButton, KeyMap};

#[cfg(windows)]
#[link(name = "user32")]
unsafe extern "system" {
    fn GetAsyncKeyState(v_key: i32) -> i16;
}

/// Whether a virtual key is currently held, read from Win32's async key state.
/// Never takes focus and never consumes the key from another window.
pub fn is_key_down(vk: i32) -> bool {
    #[cfg(windows)]
    {
        // The high bit is set while the key is down; the low bit is the since-last-call
        // pressed flag, which is deliberately ignored so repeated polls are idempotent.
        // SAFETY: GetAsyncKeyState takes a plain integer virtual-key code and has no
        // pointer arguments or lifetime requirements.
        unsafe { (GetAsyncKeyState(vk) as u16 & 0x8000) != 0 }
    }
    #[cfg(not(windows))]
    {
        let _ = vk;
        false
    }
}

pub const VK_BACK: i32 = 0x08;
pub const VK_TAB: i32 = 0x09;
pub const VK_RETURN: i32 = 0x0D;
pub const VK_SHIFT: i32 = 0x10;
pub const VK_CONTROL: i32 = 0x11;
pub const VK_MENU: i32 = 0x12;
pub const VK_ESCAPE: i32 = 0x1B;
pub const VK_SPACE: i32 = 0x20;
pub const VK_PRIOR: i32 = 0x21;
pub const VK_NEXT: i32 = 0x22;
pub const VK_END: i32 = 0x23;
pub const VK_HOME: i32 = 0x24;
pub const VK_LEFT: i32 = 0x25;
pub const VK_UP: i32 = 0x26;
pub const VK_RIGHT: i32 = 0x27;
pub const VK_DOWN: i32 = 0x28;
pub const VK_INSERT: i32 = 0x2D;
pub const VK_DELETE: i32 = 0x2E;
pub const VK_F1: i32 = 0x70;
pub const VK_F11: i32 = 0x7A;
pub const VK_OEM_1: i32 = 0xBA;
pub const VK_OEM_PLUS: i32 = 0xBB;
pub const VK_OEM_COMMA: i32 = 0xBC;
pub const VK_OEM_MINUS: i32 = 0xBD;
pub const VK_OEM_PERIOD: i32 = 0xBE;
pub const VK_OEM_2: i32 = 0xBF;
pub const VK_OEM_3: i32 = 0xC0;
pub const VK_OEM_4: i32 = 0xDB;
pub const VK_OEM_5: i32 = 0xDC;
pub const VK_OEM_6: i32 = 0xDD;
pub const VK_OEM_7: i32 = 0xDE;

/// Resolve a `settings::KeyMap` key name (`"x"`, `"enter"`, `"left"`, `"f11"`, ...)
/// to a Win32 virtual-key code. Case-insensitive; unknown names return `None`.
pub fn vk_for_key(name: &str) -> Option<i32> {
    // `KeyMap` stores the space bar as a literal `" "`; keep it before trimming.
    if name == " " {
        return Some(VK_SPACE);
    }
    let raw = name.trim();
    let lower = raw.to_ascii_lowercase();
    let named = match lower.as_str() {
        "" => return None,
        "backspace" | "back" => VK_BACK,
        "tab" => VK_TAB,
        "enter" | "return" => VK_RETURN,
        "shift" => VK_SHIFT,
        "ctrl" | "control" => VK_CONTROL,
        "alt" | "menu" | "option" => VK_MENU,
        "esc" | "escape" => VK_ESCAPE,
        "space" | "spacebar" => VK_SPACE,
        "pageup" | "pgup" => VK_PRIOR,
        "pagedown" | "pgdn" => VK_NEXT,
        "end" => VK_END,
        "home" => VK_HOME,
        "left" | "arrowleft" => VK_LEFT,
        "up" | "arrowup" => VK_UP,
        "right" | "arrowright" => VK_RIGHT,
        "down" | "arrowdown" => VK_DOWN,
        "insert" | "ins" => VK_INSERT,
        "delete" | "del" => VK_DELETE,
        "f1" => VK_F1,
        "f2" => 0x71,
        "f3" => 0x72,
        "f4" => 0x73,
        "f5" => 0x74,
        "f6" => 0x75,
        "f7" => 0x76,
        "f8" => 0x77,
        "f9" => 0x78,
        "f10" => 0x79,
        "f11" => VK_F11,
        "f12" => 0x7B,
        ";" | ":" | "semicolon" => VK_OEM_1,
        "=" | "+" | "plus" | "equal" => VK_OEM_PLUS,
        "," | "<" | "comma" => VK_OEM_COMMA,
        "-" | "_" | "minus" => VK_OEM_MINUS,
        "." | ">" | "period" => VK_OEM_PERIOD,
        "/" | "?" | "slash" => VK_OEM_2,
        "`" | "~" | "grave" | "backquote" => VK_OEM_3,
        "[" | "{" | "bracketleft" => VK_OEM_4,
        "\\" | "|" | "backslash" => VK_OEM_5,
        "]" | "}" | "bracketright" => VK_OEM_6,
        "'" | "\"" | "quote" | "apostrophe" => VK_OEM_7,
        _ => {
            if lower.len() == 1 {
                let ch = lower.as_bytes()[0];
                if ch.is_ascii_lowercase() {
                    return Some(i32::from(ch.to_ascii_uppercase()));
                }
                if ch.is_ascii_digit() {
                    return Some(i32::from(ch));
                }
                return None;
            }
            // numpad0..numpad9
            if let Some(rest) = lower.strip_prefix("numpad")
                && rest.len() == 1
                && rest.as_bytes()[0].is_ascii_digit()
            {
                return Some(0x60 + i32::from(rest.as_bytes()[0] - b'0'));
            }
            let _ = raw;
            return None;
        }
    };
    Some(named)
}

/// One emulated button bound to a virtual key.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KeyBinding {
    pub mask: u16,
    pub vk: i32,
}

/// The keymap after resolving names to virtual keys.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ResolvedKeymap {
    pub bindings: Vec<KeyBinding>,
    /// Bindings whose stored key name this build cannot map to a virtual key.
    pub unmapped: Vec<String>,
}

/// Resolve every button of `map` to its virtual key. Unknown or empty bindings are
/// skipped and reported in `unmapped`.
pub fn resolve_keymap(map: &KeyMap) -> ResolvedKeymap {
    let mut resolved = ResolvedKeymap::default();
    for button in GameButton::ALL {
        let name = map.get(button);
        match vk_for_key(name) {
            Some(vk) => resolved.bindings.push(KeyBinding {
                mask: button.mask(),
                vk,
            }),
            None => {
                if !name.trim().is_empty() {
                    resolved.unmapped.push(format!("{}={name}", button.label()));
                }
            }
        }
    }
    resolved
}

/// OR together the masks of every binding whose key is down.
pub fn mask_from(bindings: &[KeyBinding], down: impl Fn(i32) -> bool) -> u16 {
    let mut mask = 0u16;
    for binding in bindings {
        if down(binding.vk) {
            mask |= binding.mask;
        }
    }
    mask
}

/// Which of the player's own hotkeys are currently held.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct HotkeyState {
    pub esc: bool,
    pub pause: bool,
    pub tab: bool,
    pub fullscreen: bool,
    pub fast_forward: bool,
    pub overlay: bool,
}

impl HotkeyState {
    /// Reads hotkeys through `down`, making the mapping testable without the OS.
    pub fn read(down: impl Fn(i32) -> bool) -> HotkeyState {
        HotkeyState {
            esc: down(VK_ESCAPE),
            pause: down(VK_SPACE),
            tab: down(VK_TAB),
            fullscreen: down(VK_F11),
            fast_forward: down('F' as i32),
            overlay: down('O' as i32),
        }
    }
}

/// Poll the player hotkeys from Win32's async key state.
pub fn poll_hotkeys() -> HotkeyState {
    HotkeyState::read(is_key_down)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_keymap_resolves_completely() {
        let resolved = resolve_keymap(&KeyMap::default());
        assert!(resolved.unmapped.is_empty(), "{:?}", resolved.unmapped);
        assert_eq!(resolved.bindings.len(), 10);
        let vk = |mask: u16| {
            resolved
                .bindings
                .iter()
                .find(|b| b.mask == mask)
                .unwrap()
                .vk
        };
        assert_eq!(vk(GameButton::A.mask()), i32::from(b'X'));
        assert_eq!(vk(GameButton::B.mask()), i32::from(b'Z'));
        assert_eq!(vk(GameButton::Select.mask()), VK_BACK);
        assert_eq!(vk(GameButton::Start.mask()), VK_RETURN);
        assert_eq!(vk(GameButton::Right.mask()), VK_RIGHT);
        assert_eq!(vk(GameButton::Left.mask()), VK_LEFT);
        assert_eq!(vk(GameButton::Up.mask()), VK_UP);
        assert_eq!(vk(GameButton::Down.mask()), VK_DOWN);
        assert_eq!(vk(GameButton::R.mask()), i32::from(b'S'));
        assert_eq!(vk(GameButton::L.mask()), i32::from(b'A'));
    }

    #[test]
    fn key_names_are_case_and_alias_insensitive() {
        assert_eq!(vk_for_key("Enter"), Some(VK_RETURN));
        assert_eq!(vk_for_key("return"), Some(VK_RETURN));
        assert_eq!(vk_for_key("Esc"), Some(VK_ESCAPE));
        assert_eq!(vk_for_key("escape"), Some(VK_ESCAPE));
        assert_eq!(vk_for_key(" "), Some(VK_SPACE));
        assert_eq!(vk_for_key("ArrowUp"), Some(VK_UP));
        assert_eq!(vk_for_key("F11"), Some(VK_F11));
        assert_eq!(vk_for_key("0"), Some(0x30));
        assert_eq!(vk_for_key("numpad7"), Some(0x67));
        assert_eq!(vk_for_key("not-a-key"), None);
        assert_eq!(vk_for_key(""), None);
    }

    #[test]
    fn mask_from_ors_shared_bindings_and_ignores_unpressed_keys() {
        let map = KeyMap {
            a: "x".into(),
            b: "x".into(),
            select: "backspace".into(),
            start: "enter".into(),
            right: "right".into(),
            left: "left".into(),
            up: "up".into(),
            down: "down".into(),
            r: "s".into(),
            l: "a".into(),
        };
        let resolved = resolve_keymap(&map);
        let mask = mask_from(&resolved.bindings, |vk| {
            vk == i32::from(b'X') || vk == VK_RIGHT
        });
        assert_eq!(
            mask,
            GameButton::A.mask() | GameButton::B.mask() | GameButton::Right.mask()
        );
        assert_eq!(mask_from(&resolved.bindings, |_| false), 0);
    }

    #[test]
    fn unknown_bindings_are_reported_not_dropped_silently() {
        let map = KeyMap {
            a: "not-a-key".into(),
            ..KeyMap::default()
        };
        let resolved = resolve_keymap(&map);
        assert_eq!(resolved.unmapped, vec!["A=not-a-key".to_string()]);
        assert_eq!(resolved.bindings.len(), 9);
    }

    #[test]
    fn hotkey_read_maps_physical_keys() {
        let state = HotkeyState::read(|vk| {
            [
                VK_ESCAPE,
                VK_SPACE,
                VK_TAB,
                VK_F11,
                i32::from(b'F'),
                i32::from(b'O'),
            ]
            .contains(&vk)
        });
        assert_eq!(
            state,
            HotkeyState {
                esc: true,
                pause: true,
                tab: true,
                fullscreen: true,
                fast_forward: true,
                overlay: true,
            }
        );
        assert_eq!(HotkeyState::read(|_| false), HotkeyState::default());
    }
}
