// SPDX-License-Identifier: MPL-2.0
//! Design tokens for the Miyu desktop interface.
//!
//! "Pocket Library": one stable token set backs two palettes — a warm-paper
//! daylight theme and a warm-ink night theme — with a single vermilion accent.
//! Field names are shared API across views (player, settings and components
//! all compile against them); only the values change here. Text/caption
//! pairings target WCAG AA (>= 4.5:1) at the 10.5–15 px functional type scale
//! (`type_scale`); display serif headings and cover art sit outside it.

use gpui::{BoxShadow, Hsla, px, rgba};

use crate::settings::ThemeMode;

/// Primary UI typeface; bundled with the app and registered in `fonts::load`.
pub const FONT_SANS: &str = "HarmonyOS Sans SC";
/// Monospace typeface for labels, counters and keycaps; bundled with the app.
pub const FONT_MONO: &str = "Maple Mono NF CN";
/// Latin editorial display face for game titles and hero typography; bundled
/// with the app and registered in `fonts::load` (SIL OFL 1.1).
pub const FONT_SERIF: &str = "Fraunces";
/// CJK editorial display face paired with Fraunces for Chinese/Japanese
/// titles and headings; bundled and registered in `fonts::load` (SIL OFL 1.1).
pub const FONT_SERIF_CJK: &str = "Noto Serif SC";

/// Functional type scale in logical pixels.
///
/// Display serif titles, hero copy, cover plates and window-control glyphs keep
/// their own sizes; this scale governs reading and control copy across
/// Settings, Home, Library, File browser, Player and the shell. Tokens are
/// ordered, and every functional size in the views comes from this scale so a
/// future readability pass is a single-file change.
pub mod type_scale {
    /// Mono kickers, folios, cover tags and footer captions (smallest copy).
    pub const MICRO: f32 = 10.5;
    /// Filenames, timestamps, legend labels and dense captions.
    pub const CAPTION: f32 = 11.5;
    /// Secondary metadata, hints and compact controls.
    pub const META: f32 = 12.5;
    /// Settings descriptions, compact button labels and dense rows.
    pub const DETAIL: f32 = 13.5;
    /// Default functional body copy, navigation labels and list names.
    pub const BODY: f32 = 14.0;
    /// Setting row titles, section headers and primary CTA labels.
    pub const TITLE: f32 = 15.0;
    /// Empty-state headings and lead copy.
    pub const LEAD: f32 = 16.0;
    /// Player statistics readouts.
    pub const READOUT: f32 = 17.0;
    /// Standalone sub-view headings (empty file-browser state).
    pub const SUBHEAD: f32 = 18.0;
}

// ---------------------------------------------------------------------------
// Ink-rail tokens
// ---------------------------------------------------------------------------
//
// The 84 px navigation spine stays dark in both themes, so it does not vary
// with `Theme`. These tokens live here (rather than as private literals in
// `views::sidebar`) so the WCAG AA tests below can assert every rail label,
// icon and status dot against both rail backgrounds.

/// Rail in the warm-paper (light) theme.
pub const RAIL_LIGHT: u32 = 0x171512;
/// Rail in the warm-ink (dark) theme.
pub const RAIL_DARK: u32 = 0x090807;
/// Active/primary rail type ("miyu", selected destination, hovered label).
pub const RAIL_TEXT: u32 = 0xF4EFE5;
/// Inactive destination label (96.8% of the rail type contrast, still AA).
pub const RAIL_MUTED: u32 = 0x9B9387;
/// Inactive destination icon.
pub const RAIL_ICON: u32 = 0x8F887D;
/// Tiny "CORE READY/OFFLINE" caption at the rail foot.
pub const RAIL_STATUS_TEXT: u32 = 0x8C857A;
/// Single burnt-vermilion accent on the rail.
pub const RAIL_ACCENT: u32 = 0xFF7A4B;
/// Core-online status dot.
pub const RAIL_OK: u32 = 0x7ED7A2;
/// Core-offline status dot.
pub const RAIL_WARN: u32 = 0xF3C987;
/// White wash behind a hovered destination (0xFFFFFF at 5.9% alpha).
pub const RAIL_HOVER: u32 = 0xFFFFFF0F;

/// Semantic color palette. Colors are stored as 0xRRGGBB (or 0xRRGGBBAA).
///
/// Field names are shared by the views and components that read these tokens.
/// Removed tokens must not linger as write-only fields in the palette.
#[derive(Clone, Copy, Debug)]
pub struct Theme {
    pub dark: bool,
    pub bg: u32,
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
    pub shadow: u32,
    /// Background of the always-dark navigation spine. Blended by `lerp` so
    /// the rail crossfades with the rest of the shell instead of snapping at
    /// the midpoint when `dark` flips.
    pub rail_bg: u32,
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
            shadow: 0x000000AA,
            rail_bg: RAIL_DARK,
        }
    }

    /// Warm paper: a soft uncoated-paper canvas, near-black ink and a deep
    /// burnt-vermilion accent. Rail and primary actions stay ink-dark in both
    /// themes, which gives the system its pocket-hardware contrast.
    pub fn light() -> Self {
        Self {
            dark: false,
            bg: 0xEFE9DE,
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
            shadow: 0x00000040,
            rail_bg: RAIL_LIGHT,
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
            let ch = |shift: u32| -> u32 {
                let x = ((a >> shift) & 0xFF) as f32;
                let y = ((b >> shift) & 0xFF) as f32;
                (x + (y - x) * t).round().clamp(0.0, 255.0) as u32
            };
            if a <= 0x00FF_FFFF && b <= 0x00FF_FFFF {
                (ch(16) << 16) | (ch(8) << 8) | ch(0)
            } else {
                (ch(24) << 24) | (ch(16) << 16) | (ch(8) << 8) | ch(0)
            }
        };
        Self {
            dark: if t < 0.5 { self.dark } else { other.dark },
            bg: mix(self.bg, other.bg),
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
            shadow: mix(self.shadow, other.shadow),
            rail_bg: mix(self.rail_bg, other.rail_bg),
        }
    }
}

/// WCAG 2.x relative luminance of an opaque `0xRRGGBB` token.
#[cfg(test)]
pub(crate) fn relative_luminance(color: u32) -> f32 {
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

/// WCAG 2.x contrast ratio between two opaque `0xRRGGBB` tokens.
#[cfg(test)]
pub(crate) fn contrast_ratio(a: u32, b: u32) -> f32 {
    let (x, y) = (relative_luminance(a), relative_luminance(b));
    (x.max(y) + 0.05) / (x.min(y) + 0.05)
}

/// Composite a translucent foreground token over an opaque background, as the
/// renderer does for hover washes and half-opacity keycaps. Used by the tests
/// that verify small text still clears AA on those blended surfaces.
#[cfg(test)]
pub(crate) fn blend_over(fg: u32, bg: u32, alpha: f32) -> u32 {
    let alpha = alpha.clamp(0.0, 1.0);
    let mix = |shift: u32| {
        let f = ((fg >> shift) & 0xFF) as f32;
        let b = ((bg >> shift) & 0xFF) as f32;
        (f * alpha + b * (1.0 - alpha)).round().clamp(0.0, 255.0) as u32
    };
    (mix(16) << 16) | (mix(8) << 8) | mix(0)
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
        assert_eq!(a.rail_bg, RAIL_DARK);
        assert_eq!(b.bg, light.bg);
        assert_eq!(b.text, light.text);
        assert_eq!(b.shadow, light.shadow);
        assert_eq!(b.accent, light.accent);
        assert_eq!(b.rail_bg, RAIL_LIGHT);
        // The rail blends with the palette rather than snapping at t = 0.5.
        let mid_rail = dark.lerp(light, 0.5).rail_bg;
        for shift in [16u32, 8, 0] {
            let low = (RAIL_DARK >> shift) & 0xFF;
            let high = (RAIL_LIGHT >> shift) & 0xFF;
            let channel = (mid_rail >> shift) & 0xFF;
            assert!((low.min(high)..=low.max(high)).contains(&channel));
            assert!(
                channel != low && channel != high,
                "rail jumped instead of blending"
            );
        }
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
            mid.surface_hover,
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
                let ratio = contrast_ratio(theme.bg, fg);
                assert!(
                    ratio >= 4.5,
                    "{name} on bg has contrast {ratio:.2} in dark={}",
                    theme.dark
                );
            }
            // Accent-bed labels (selected controls, badges) also stay legible.
            assert!(contrast_ratio(theme.accent, theme.accent_text) >= 4.5);
            assert!(contrast_ratio(theme.primary, theme.primary_text) >= 4.5);
        }
    }

    #[test]
    fn rail_tokens_stay_wcag_aa_on_both_rail_backgrounds() {
        for rail in [RAIL_LIGHT, RAIL_DARK] {
            for (name, fg) in [
                ("text", RAIL_TEXT),
                ("muted nav label", RAIL_MUTED),
                ("inactive icon", RAIL_ICON),
                ("status caption", RAIL_STATUS_TEXT),
                ("accent", RAIL_ACCENT),
                ("core ok", RAIL_OK),
                ("core warn", RAIL_WARN),
            ] {
                let ratio = contrast_ratio(rail, fg);
                assert!(
                    ratio >= 4.5,
                    "rail {name} has contrast {ratio:.2} on {rail:#08X}"
                );
            }
            // A hovered destination lightens the rail by 5.9% white; the
            // inactive label must still clear AA on that wash, and the icon
            // (a non-text graphic) stays above 3:1.
            let hovered = blend_over(0xFFFFFF, rail, 0x0F as f32 / 255.0);
            let label = contrast_ratio(RAIL_MUTED, hovered);
            assert!(
                label >= 4.5,
                "rail muted nav label has contrast {label:.2} on hovered {rail:#08X}"
            );
            let icon = contrast_ratio(RAIL_ICON, hovered);
            assert!(
                icon >= 3.0,
                "rail icon has contrast {icon:.2} on hovered {rail:#08X}"
            );
        }
    }

    #[test]
    fn interactive_surfaces_and_toasts_keep_text_legible() {
        for theme in [Theme::dark(), Theme::light()] {
            // Labels on cards/surfaces and on a fully hovered control.
            assert!(contrast_ratio(theme.text_muted, theme.surface) >= 4.5);
            assert!(contrast_ratio(theme.text_muted, theme.surface_raised) >= 4.5);
            assert!(contrast_ratio(theme.text, theme.surface_hover) >= 4.5);
            // Toast copy: info on surface_raised, success on accent_soft (the
            // icon is success on accent_soft, a 3:1 non-text graphic), error on
            // danger_soft.
            assert!(contrast_ratio(theme.text, theme.surface_raised) >= 4.5);
            assert!(contrast_ratio(theme.text, theme.accent_soft) >= 4.5);
            assert!(contrast_ratio(theme.success, theme.accent_soft) >= 3.0);
            assert!(contrast_ratio(theme.danger, theme.danger_soft) >= 4.5);
            // The theme button's hovered icon is a non-text graphic: 3:1.
            assert!(contrast_ratio(theme.text_muted, theme.surface_hover) >= 3.0);
        }
    }

    #[test]
    fn functional_type_scale_is_ordered_and_raised() {
        use type_scale::*;
        // The 2026-12-23 readability pass raised every functional size: even
        // the smallest mono caption is now 10.5 logical px, and body copy is
        // 14 px. Display serif sizes are deliberately outside this scale.
        // Read through a runtime value so the ordering assertions are real
        // test checks rather than clippy-flagged constant expressions.
        let scale = std::hint::black_box([
            MICRO, CAPTION, META, DETAIL, BODY, TITLE, LEAD, READOUT, SUBHEAD,
        ]);
        assert_eq!(
            scale,
            [10.5, 11.5, 12.5, 13.5, 14.0, 15.0, 16.0, 17.0, 18.0]
        );
        assert!(scale[0] >= 10.0, "MICRO must stay at least 10 logical px");
        for pair in scale.windows(2) {
            assert!(
                pair[0] < pair[1],
                "type scale is not strictly ordered: {} then {}",
                pair[0],
                pair[1]
            );
        }
    }
}
