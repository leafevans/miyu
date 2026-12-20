// SPDX-License-Identifier: MPL-2.0
//! Maps Miyu's "Pocket Library" palette onto CPUI's theme tokens.
//!
//! CPUI owns the actual colors; this module only picks the base (`Theme::dark`/`light`),
//! applies Miyu's warm vermilion accent, and names the bundled font families used by the
//! the frontend (Home, Library, Settings, player). The HUD uses this
//! theme today; later views should read `app.theme` and `app.lang` instead of adding
//! their own palettes.

use cpui::{Color, Theme};

use crate::settings::{Settings, ThemeMode};

/// Miyu's night accent (warm coral).
pub const ACCENT_DARK: u32 = 0xFF7A_4B;
/// Miyu's day accent (deep burnt vermilion).
pub const ACCENT_LIGHT: u32 = 0xB8_3A12;
/// Miyu's warm-ink canvas (`desktop/src/theme.rs::Theme::dark().bg`).
pub const BG_DARK: u32 = 0x13_11_0F;
/// Miyu's warm-paper canvas (`desktop/src/theme.rs::Theme::light().bg`).
pub const BG_LIGHT: u32 = 0xEF_E9_DE;

/// Whether the given settings select the dark palette.
pub fn is_dark(settings: &Settings) -> bool {
    matches!(settings.theme, ThemeMode::Dark)
}

/// The CPUI theme for the current settings: CPUI's dark or light base theme with Miyu's
/// accent and canvas color applied.
pub fn cpui_theme(settings: &Settings) -> Theme {
    let theme = match settings.theme {
        ThemeMode::Dark => Theme::dark(),
        ThemeMode::Light => Theme::light(),
    };
    let accent = if is_dark(settings) {
        ACCENT_DARK
    } else {
        ACCENT_LIGHT
    };
    theme.with_accent(Color::hex(accent))
}

/// The canvas color behind the player chrome (also used for letterbox bars in `--fit`).
pub fn canvas_color(settings: &Settings) -> Color {
    Color::hex(if is_dark(settings) { BG_DARK } else { BG_LIGHT })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn theme_follows_settings_mode_and_uses_miyu_accent() {
        let dark = Settings {
            theme: ThemeMode::Dark,
            ..Settings::default()
        };
        let light = Settings {
            theme: ThemeMode::Light,
            ..Settings::default()
        };
        let t = cpui_theme(&dark);
        assert!(t.is_dark());
        assert_eq!(t.accent, cpui::Color::hex(ACCENT_DARK));
        let t = cpui_theme(&light);
        assert!(!t.is_dark());
        assert_eq!(t.accent, cpui::Color::hex(ACCENT_LIGHT));
    }
}
