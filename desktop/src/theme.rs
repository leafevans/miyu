// SPDX-License-Identifier: MPL-2.0
//! Design tokens for the Miyu desktop interface.
//!
//! "Warm ink + botanical mint": one stable token set backs two palettes — a
//! warm-neutral ink dark theme and a soft paper light theme — with mint/emerald
//! as the single, restrained accent. Field names are shared API across views
//! (player, settings and components all compile against them); only the values
//! change here. Text/caption pairings target WCAG AA (>= 4.5:1) at 12 px.

use gpui::{BoxShadow, Hsla, px, rgb, rgba};

use crate::settings::ThemeMode;

/// Primary UI typeface; bundled with the app and registered in `fonts::load`.
pub const FONT_SANS: &str = "HarmonyOS Sans SC";
/// Monospace typeface for labels, counters and keycaps; bundled with the app.
pub const FONT_MONO: &str = "Maple Mono NF CN";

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

    /// Warm ink: a quiet near-black canvas, cards lifted by eight RGB steps so
    /// layers separate without glare, warm ivory type and a luminous mint accent.
    pub fn dark() -> Self {
        Self {
            dark: true,
            bg: 0x0D0D0F,
            sidebar: 0x101012,
            surface: 0x151517,
            surface_hover: 0x1E1E22,
            surface_active: 0x28282D,
            surface_raised: 0x1B1B1F,
            border: 0x27272C,
            border_strong: 0x3A3A42,
            text: 0xF5F5F6,
            text_muted: 0xB2B2BC,
            text_faint: 0x8C8C98,
            accent: 0xA7F3C8,
            accent_soft: 0x172A21,
            accent_text: 0x0B1F17,
            primary: 0xF4F4F5,
            primary_hover: 0xFFFFFF,
            primary_text: 0x111113,
            success: 0x8BE3AF,
            warning: 0xF3C987,
            danger: 0xF78A8C,
            danger_soft: 0x2A1719,
            overlay: 0x050608D9,
            viewport: 0x08080A,
            viewport_border: 0x27272C,
            glow_a: 0x173327,
            shadow: 0x000000AA,
        }
    }

    /// Warm paper: a soft off-white canvas, clean white cards and a deeper
    /// emerald accent, with lifted faint/muted inks so 12 px captions stay AA.
    pub fn light() -> Self {
        Self {
            dark: false,
            bg: 0xF7F7F5,
            sidebar: 0xF1F1EE,
            surface: 0xFFFFFF,
            surface_hover: 0xF0F0EC,
            surface_active: 0xE5E5E0,
            surface_raised: 0xFFFFFF,
            border: 0xE4E4DE,
            border_strong: 0xCECEC7,
            text: 0x17171A,
            text_muted: 0x55555E,
            text_faint: 0x6B6B75,
            accent: 0x177A50,
            accent_soft: 0xE1F2E9,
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
            shadow: 0x0000002E,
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
                Hsla::from(rgb(if self.dark { 0xD4BCFF } else { 0x6334BC })),
                Hsla::from(rgb(if self.dark { 0x241D3A } else { 0xEEE8FB })),
            ),
            Platform::Gb => (
                Hsla::from(rgb(if self.dark { 0xEED18C } else { 0x805A10 })),
                Hsla::from(rgb(if self.dark { 0x2E2718 } else { 0xFBF2D9 })),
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
        // resulting alpha byte is small (e.g. shadow 0xAA -> 0x6C).
        assert_eq!(mid.overlay, 0x111113AD);
        assert_eq!(mid.shadow, 0x0000006C);
        assert_eq!(mid.overlay & 0xFF, 173);
        assert_eq!(mid.shadow & 0xFF, 108);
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
}
