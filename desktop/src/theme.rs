// SPDX-License-Identifier: MPL-2.0
//! Design tokens for the Codex-inspired Miyu desktop interface.

use gpui::{BoxShadow, Hsla, px, rgb, rgba};

use crate::settings::ThemeMode;

/// Primary UI typeface; bundled with the app and registered in `fonts::load`.
pub const FONT_SANS: &str = "HarmonyOS Sans SC";
/// Monospace typeface for labels, counters and keycaps; bundled with the app.
pub const FONT_MONO: &str = "Maple Mono NF CN";

/// Semantic color palette. Colors are stored as 0xRRGGBB (or 0xRRGGBBAA).
#[derive(Clone, Copy, Debug)]
pub struct Theme {
    pub dark: bool,
    pub bg: u32,
    pub sidebar: u32,
    pub surface: u32,
    pub surface_hover: u32,
    pub surface_active: u32,
    pub surface_raised: u32,
    pub border: u32,
    pub border_strong: u32,
    pub text: u32,
    pub text_muted: u32,
    pub text_faint: u32,
    pub accent: u32,
    pub accent_soft: u32,
    pub accent_text: u32,
    pub primary: u32,
    pub primary_hover: u32,
    pub primary_text: u32,
    pub success: u32,
    pub warning: u32,
    pub danger: u32,
    pub danger_soft: u32,
    pub overlay: u32,
    pub viewport: u32,
    pub viewport_border: u32,
    pub glow_a: u32,
    pub glow_b: u32,
    pub scrollbar: u32,
    pub shadow: u32,
}

impl Theme {
    pub fn from_mode(mode: ThemeMode) -> Self {
        match mode {
            ThemeMode::Dark => Self::dark(),
            ThemeMode::Light => Self::light(),
        }
    }

    pub fn dark() -> Self {
        Self {
            dark: true,
            bg: 0x0E0E10,
            sidebar: 0x111113,
            surface: 0x161618,
            surface_hover: 0x1D1D20,
            surface_active: 0x25252A,
            surface_raised: 0x1B1B1E,
            border: 0x252529,
            border_strong: 0x34343A,
            text: 0xF4F4F5,
            text_muted: 0xA1A1AA,
            text_faint: 0x6E6E78,
            accent: 0x9BE8BE,
            accent_soft: 0x16271F,
            accent_text: 0x0C2017,
            primary: 0xF4F4F5,
            primary_hover: 0xFFFFFF,
            primary_text: 0x111113,
            success: 0x8BE3AF,
            warning: 0xF3C987,
            danger: 0xF78A8C,
            danger_soft: 0x2A1719,
            overlay: 0x050507CC,
            viewport: 0x070708,
            viewport_border: 0x242428,
            glow_a: 0x1A3A2B,
            glow_b: 0x0E0E10,
            scrollbar: 0x333338,
            shadow: 0x00000088,
        }
    }

    pub fn light() -> Self {
        Self {
            dark: false,
            bg: 0xFAFAF9,
            sidebar: 0xF4F4F2,
            surface: 0xFFFFFF,
            surface_hover: 0xF1F1EF,
            surface_active: 0xE8E8E4,
            surface_raised: 0xFFFFFF,
            border: 0xE6E6E1,
            border_strong: 0xD2D2CC,
            text: 0x18181B,
            text_muted: 0x64646C,
            text_faint: 0x97979F,
            accent: 0x1E8A5C,
            accent_soft: 0xE3F3EA,
            accent_text: 0xFFFFFF,
            primary: 0x18181B,
            primary_hover: 0x2A2A2E,
            primary_text: 0xFAFAF9,
            success: 0x1E8A5C,
            warning: 0xA15C13,
            danger: 0xBE3B3F,
            danger_soft: 0xFCECEC,
            overlay: 0x1C1C1E80,
            viewport: 0x0B0B0C,
            viewport_border: 0xDADAD5,
            glow_a: 0xDDF3E6,
            glow_b: 0xFAFAF9,
            scrollbar: 0xC7C7C1,
            shadow: 0x00000033,
        }
    }

    pub fn text_alpha(&self, alpha: f32) -> Hsla {
        Hsla::from(rgb(self.text)).opacity(alpha)
    }

    pub fn popover_shadow(&self) -> Vec<BoxShadow> {
        vec![BoxShadow::new(px(0.0), px(18.0), Hsla::from(rgba(self.shadow))).blur_radius(px(48.0))]
    }

    pub fn card_shadow(&self) -> Vec<BoxShadow> {
        vec![BoxShadow::new(px(0.0), px(10.0), Hsla::from(rgba(self.shadow))).blur_radius(px(30.0))]
    }

    pub fn platform_tint(&self, platform: crate::library::Platform) -> (Hsla, Hsla) {
        use crate::library::Platform;
        match platform {
            Platform::Gba => (
                Hsla::from(rgb(if self.dark { 0x9DB8FF } else { 0x2451C9 })),
                Hsla::from(rgb(if self.dark { 0x172038 } else { 0xE8EEFF })),
            ),
            Platform::Gbc => (
                Hsla::from(rgb(if self.dark { 0xCAB2FF } else { 0x6435C4 })),
                Hsla::from(rgb(if self.dark { 0x211A32 } else { 0xEFE8FF })),
            ),
            Platform::Gb => (
                Hsla::from(rgb(if self.dark { 0xEED28A } else { 0x8A5A0A })),
                Hsla::from(rgb(if self.dark { 0x2B2417 } else { 0xFFF4D6 })),
            ),
            Platform::Sgb => (
                Hsla::from(rgb(if self.dark { 0xF0A9C4 } else { 0xA63365 })),
                Hsla::from(rgb(if self.dark { 0x2C1B22 } else { 0xFFE8F0 })),
            ),
        }
    }
}
