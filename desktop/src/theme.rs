// SPDX-License-Identifier: MPL-2.0
//! Design tokens for the Miyu desktop interface.
//!
//! "Pocket Library": one stable token set backs two palettes — a warm-paper
//! daylight theme and a warm-ink night theme — with a single vermilion accent.
//! Field names are shared API across views (player, settings and components
//! all compile against them); only the values change here. Text/caption
//! pairings target WCAG AA (>= 4.5:1) at 12 px.

use gpui::{BoxShadow, Hsla, px, rgb, rgba};

use crate::settings::ThemeMode;

/// Primary UI typeface; bundled with the app and registered in `fonts::load`.
pub const FONT_SANS: &str = "HarmonyOS Sans SC";
/// Monospace typeface for labels, counters and keycaps; bundled with the app.
pub const FONT_MONO: &str = "Maple Mono NF CN";
/// Editorial display face for game titles and hero typography; bundled with
/// the app and registered in `fonts::load` (SIL OFL 1.1).
pub const FONT_SERIF: &str = "Instrument Serif";

/// Semantic color palette. Colors are stored as 0xRRGGBB (or 0xRRGGBBAA).
///
/// Field names are intentionally stable: player, settings and the shared
/// components all compile against this struct. Do not rename or remove fields.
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
    pub shadow: u32,
}

impl Theme {
    pub fn from_mode(mode: ThemeMode) -> Self {
        match mode {
            ThemeMode::Dark => Self::dark(),
            ThemeMode::Light => Self::light(),
        }
    }

    /// Warm ink: near-black espresso canvas, paper-ivory type and a warm coral
    /// accent. The darkest surfaces recede; controls sit one step above them.
    pub fn dark() -> Self {
        Self {
            dark: true,
            bg: 0x13110F,
            sidebar: 0x090807,
            surface: 0x1B1815,
            surface_hover: 0x27221D,
            surface_active: 0x322B24,
            surface_raised: 0x211D19,
            border: 0x2D2822,
            border_strong: 0x4C4339,
            text: 0xF3EDE1,
            text_muted: 0xA49C8F,
            text_faint: 0x867E72,
            accent: 0xFF7A4B,
            accent_soft: 0x352018,
            accent_text: 0x1A0B06,
            primary: 0xF4EEE2,
            primary_hover: 0xFFFFFF,
            primary_text: 0x1B1612,
            success: 0x7ED7A2,
            warning: 0xF3C987,
            danger: 0xF78A8C,
            danger_soft: 0x2A1719,
            overlay: 0x050406D9,
            viewport: 0x0B0912,
            viewport_border: 0x2A2532,
            glow_a: 0x2D1711,
            shadow: 0x000000AA,
        }
    }

    /// Warm paper: a soft uncoated-paper canvas, near-black ink and a deep
    /// burnt-vermilion accent. Rail and primary actions stay ink-dark in both
    /// themes, which gives the system its pocket-hardware contrast.
    pub fn light() -> Self {
        Self {
            dark: false,
            bg: 0xEFE9DE,
            sidebar: 0x171512,
            surface: 0xF8F4EC,
            surface_hover: 0xE7DFD2,
            surface_active: 0xDCD3C4,
            surface_raised: 0xFCF8F0,
            border: 0xD6CDBD,
            border_strong: 0xB9AE9C,
            text: 0x181513,
            text_muted: 0x6C655B,
            text_faint: 0x6F675B,
            accent: 0xB83A12,
            accent_soft: 0xF6D9CA,
            accent_text: 0xF5EFE3,
            primary: 0x181513,
            primary_hover: 0x2B2622,
            primary_text: 0xF5EFE3,
            success: 0x2B7350,
            warning: 0x9A5A12,
            danger: 0xB9383C,
            danger_soft: 0xFBE7E1,
            overlay: 0x1E1812B3,
            viewport: 0x0B0912,
            viewport_border: 0xC9BDAA,
            glow_a: 0xEBD9C9,
            shadow: 0x00000040,
        }
    }

    pub fn popover_shadow(&self) -> Vec<BoxShadow> {
        vec![BoxShadow::new(px(0.0), px(20.0), Hsla::from(rgba(self.shadow))).blur_radius(px(56.0))]
    }

    pub fn card_shadow(&self) -> Vec<BoxShadow> {
        vec![BoxShadow::new(px(0.0), px(12.0), Hsla::from(rgba(self.shadow))).blur_radius(px(32.0))]
    }

    /// Blend two palettes channel-wise for the dark <-> light crossfade.
    ///
    /// `t = 0.0` returns `self`, `t = 1.0` returns `other`. Six-digit RGB fields
    /// stay six-digit; eight-digit RGBA fields (`overlay`, `shadow`) stay
    /// eight-digit, so the result can be fed to the same `rgb`/`rgba` helpers.
    pub fn lerp(self, other: Theme, t: f32) -> Self {
        let t = t.clamp(0.0, 1.0);
        let mix = |a: u32, b: u32| -> u32 {
            if a <= 0x00FF_FFFF && b <= 0x00FF_FFFF {
                let ch = |shift: u32| -> u32 {
                    let x = ((a >> shift) & 0xFF) as f32;
                    let y = ((b >> shift) & 0xFF) as f32;
                    (x + (y - x) * t).round().clamp(0.0, 255.0) as u32
                };
                (ch(16) << 16) | (ch(8) << 8) | ch(0)
            } else {
                let ch = |shift: u32| -> u32 {
                    let x = ((a >> shift) & 0xFF) as f32;
                    let y = ((b >> shift) & 0xFF) as f32;
                    (x + (y - x) * t).round().clamp(0.0, 255.0) as u32
                };
                (ch(24) << 24) | (ch(16) << 16) | (ch(8) << 8) | ch(0)
            }
        };
        Self {
            dark: if t < 0.5 { self.dark } else { other.dark },
            bg: mix(self.bg, other.bg),
            sidebar: mix(self.sidebar, other.sidebar),
            surface: mix(self.surface, other.surface),
            surface_hover: mix(self.surface_hover, other.surface_hover),
            surface_active: mix(self.surface_active, other.surface_active),
            surface_raised: mix(self.surface_raised, other.surface_raised),
            border: mix(self.border, other.border),
            border_strong: mix(self.border_strong, other.border_strong),
            text: mix(self.text, other.text),
            text_muted: mix(self.text_muted, other.text_muted),
            text_faint: mix(self.text_faint, other.text_faint),
            accent: mix(self.accent, other.accent),
            accent_soft: mix(self.accent_soft, other.accent_soft),
            accent_text: mix(self.accent_text, other.accent_text),
            primary: mix(self.primary, other.primary),
            primary_hover: mix(self.primary_hover, other.primary_hover),
            primary_text: mix(self.primary_text, other.primary_text),
            success: mix(self.success, other.success),
            warning: mix(self.warning, other.warning),
            danger: mix(self.danger, other.danger),
            danger_soft: mix(self.danger_soft, other.danger_soft),
            overlay: mix(self.overlay, other.overlay),
            viewport: mix(self.viewport, other.viewport),
            viewport_border: mix(self.viewport_border, other.viewport_border),
            glow_a: mix(self.glow_a, other.glow_a),
            shadow: mix(self.shadow, other.shadow),
        }
    }

    pub fn platform_tint(&self, platform: crate::library::Platform) -> (Hsla, Hsla) {
        use crate::library::Platform;
        match platform {
            Platform::Gba => (
                Hsla::from(rgb(if self.dark { 0xA8BFFF } else { 0x2850B8 })),
                Hsla::from(rgb(if self.dark { 0x1B2238 } else { 0xE7ECFC })),
            ),
            Platform::Gbc => (
                Hsla::from(rgb(if self.dark { 0xFFB08C } else { 0xB23C15 })),
                Hsla::from(rgb(if self.dark { 0x382219 } else { 0xF9E2D5 })),
            ),
            Platform::Gb => (
                Hsla::from(rgb(if self.dark { 0xD6DF9B } else { 0x5F721D })),
                Hsla::from(rgb(if self.dark { 0x262B1A } else { 0xEEF1D7 })),
            ),
            Platform::Sgb => (
                Hsla::from(rgb(if self.dark { 0xF3B1C8 } else { 0x9E3760 })),
                Hsla::from(rgb(if self.dark { 0x311E26 } else { 0xFCE8EF })),
            ),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lerp_endpoints_match_source_palettes() {
        let dark = Theme::dark();
        let light = Theme::light();
        let a = dark.lerp(light, 0.0);
        let b = dark.lerp(light, 1.0);
        assert_eq!(a.bg, dark.bg);
        assert_eq!(a.text, dark.text);
        assert_eq!(a.overlay, dark.overlay);
        assert_eq!(a.accent, dark.accent);
        assert_eq!(b.bg, light.bg);
        assert_eq!(b.text, light.text);
        assert_eq!(b.shadow, light.shadow);
        assert_eq!(b.accent, light.accent);
        assert!(a.dark);
        assert!(!b.dark);
    }

    #[test]
    fn lerp_midpoint_stays_in_place_and_keeps_color_format() {
        let dark = Theme::dark();
        let light = Theme::light();
        let mid = dark.lerp(light, 0.5);
        // RGB fields stay six-digit so they can still be passed to rgb().
        for value in [
            mid.bg,
            mid.sidebar,
            mid.surface,
            mid.text,
            mid.accent,
            mid.border,
        ] {
            assert!(value <= 0x00FF_FFFF, "RGB field leaked alpha: {value:#08X}");
        }
        // RGBA fields (overlay, shadow) blend all four channels including alpha,
        // so they remain valid 0xRRGGBBAA values for rgba() even when the
        // resulting alpha byte is small.
        assert_eq!(mid.overlay, 0x120E0CC6);
        assert_eq!(mid.shadow, 0x00000075);
        assert_eq!(mid.overlay & 0xFF, 198);
        assert_eq!(mid.shadow & 0xFF, 117);
        assert_eq!(mid.shadow >> 24, 0);
        // Every blended channel sits between the two endpoints (inclusive).
        let between = |v: u32, a: u32, b: u32| v >= a.min(b) && v <= a.max(b);
        assert!(between(
            (mid.bg >> 16) & 0xFF,
            (dark.bg >> 16) & 0xFF,
            (light.bg >> 16) & 0xFF
        ));
        assert!(between(
            mid.accent & 0xFF,
            dark.accent & 0xFF,
            light.accent & 0xFF
        ));
        // Clamping keeps out-of-range t safe.
        assert_eq!(dark.lerp(light, -1.0).bg, dark.bg);
        assert_eq!(dark.lerp(light, 2.0).bg, light.bg);
    }

    #[test]
    fn palettes_keep_tokens_distinct_enough_to_layer() {
        for theme in [Theme::dark(), Theme::light()] {
            assert_ne!(theme.bg, theme.surface, "cards should lift off the canvas");
            assert_ne!(
                theme.surface, theme.surface_hover,
                "hover should be visible"
            );
            assert_ne!(theme.surface_hover, theme.surface_active);
            assert_ne!(theme.text, theme.text_muted);
            assert_ne!(theme.text_muted, theme.text_faint);
            assert_ne!(theme.accent, theme.accent_soft);
            assert_ne!(theme.border, theme.border_strong);
        }
    }

    #[test]
    fn paper_and_ink_text_pairings_stay_wcag_aa() {
        fn luminance(color: u32) -> f32 {
            let channel = |shift: u32| {
                let c = ((color >> shift) & 0xFF) as f32 / 255.0;
                if c <= 0.04045 {
                    c / 12.92
                } else {
                    ((c + 0.055) / 1.055).powf(2.4)
                }
            };
            0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
        }
        fn contrast(a: u32, b: u32) -> f32 {
            let (x, y) = (luminance(a), luminance(b));
            (x.max(y) + 0.05) / (x.min(y) + 0.05)
        }
        for theme in [Theme::dark(), Theme::light()] {
            for (name, fg) in [
                ("text", theme.text),
                ("muted", theme.text_muted),
                ("faint", theme.text_faint),
                ("accent", theme.accent),
                ("success", theme.success),
                ("warning", theme.warning),
                ("danger", theme.danger),
            ] {
                let ratio = contrast(theme.bg, fg);
                assert!(
                    ratio >= 4.5,
                    "{name} on bg has contrast {ratio:.2} in dark={}",
                    theme.dark
                );
            }
            // Accent-bed labels (selected controls, badges) also stay legible.
            assert!(contrast(theme.accent, theme.accent_text) >= 4.5);
            assert!(contrast(theme.primary, theme.primary_text) >= 4.5);
        }
    }
}
