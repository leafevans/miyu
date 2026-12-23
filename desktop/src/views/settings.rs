// SPDX-License-Identifier: MPL-2.0
//! Settings — "Pocket Library": an editorial left column (mono eyebrow, large
//! serif heading, numbered section index) beside a quiet right column of
//! compact, hairline-separated setting rows. No boxed cards: hierarchy comes
//! from type, spacing and a single vermilion accent, in paper and ink alike.

use std::cell::Cell;
use std::time::Duration;

use gpui::prelude::*;
use gpui::{
    Anchor, Animation, AnimationExt as _, AnyElement, Bounds, BoxShadow, ClickEvent, Context, Div,
    ElementId, FontWeight, Hsla, IntoElement, MouseButton, MouseDownEvent, MouseMoveEvent,
    MouseUpEvent, ParentElement, Rgba, ScrollEvent, ScrollHandle, SharedString, Stateful, Styled,
    Window, anchored, deferred, div, ease_out_quint, point, px, relative, rgb, rgba, size,
};

use crate::app::{
    AppView, FAST_FORWARD_SPEEDS, MAIN_PAD_BOTTOM, MAIN_PAD_X, SIDEBAR_WIDTH, TITLEBAR_HEIGHT,
};
use crate::browser::BrowserMode;
use crate::components::{
    Segment, anchor_bounds, anchor_probe, animated_segments, animated_toggle, keycap,
};
use crate::i18n::{self, Language};
use crate::icons::{self, icon_c};
use crate::settings::{FillMode, GameButton, ThemeMode, pretty_key};
use crate::theme::{FONT_MONO, FONT_SANS, Theme, type_scale};

/// Sections listed in the editorial index: appearance, audio, controls, library
/// folders and about. Each one is a direct child of the scrolling panel, so the
/// index can jump to it and the highlight can follow the scroll position.
const SECTION_COUNT: usize = 5;
/// Mono folio printed at the right edge of every section header.
const FOLIOS: [&str; SECTION_COUNT] = ["01 / 05", "02 / 05", "03 / 05", "04 / 05", "05 / 05"];
/// Keyboard shortcuts shown in the Controls section (fixed for now).
const SHORTCUTS: [(&str, &str); 9] = [
    ("Ctrl O", "Open ROM"),
    ("Space", "Pause / resume"),
    ("F12", "Screenshot to PNG"),
    ("Tab", "Fast-forward while held"),
    ("F5", "Save slot 1"),
    ("F9", "Load slot 1"),
    ("Ctrl R", "Reset console"),
    ("F11", "Fullscreen"),
    ("Ctrl ,", "Open settings"),
];

/// Editorial column width at the default window size.
const SIDE_W_WIDE: f32 = 244.0;
/// Editorial column width toward the 1040 px minimum.
const SIDE_W_NARROW: f32 = 204.0;
/// Gutter between the editorial column and the settings panel.
const COLUMN_GAP_WIDE: f32 = 56.0;
const COLUMN_GAP_NARROW: f32 = 36.0;
/// Below this content width the page switches to its compact metrics.
const COMPACT_BELOW: f32 = 1000.0;

/// Language trigger geometry (kept in sync with the popover anchor).
const LANG_TRIGGER_MIN_W: f32 = 180.0;
const LANG_TRIGGER_H: f32 = 40.0;
/// Floating language popover: 470 px wide, a full-width System row followed by
/// the ten concrete languages in two columns of five 38 px rows. That keeps the
/// popover about 270 px tall, so it fits under the trigger in the 1040×660
/// window without covering the trigger.
const LANG_POPOVER_W: f32 = 470.0;
const LANG_POPOVER_GAP: f32 = 8.0;
const LANG_OPTION_W: f32 = 226.0;
const LANG_OPTION_H: f32 = 40.0;
/// Id of the zero-paint canvas probe that records the trigger's bounds.
const LANG_ANCHOR_ID: &str = "language-anchor";
/// Height of the volume track's pointer target. The rail is only 3 px tall, so
/// the hit box is padded vertically to keep the slider comfortable to grab.
const VOLUME_TRACK_H: f32 = 32.0;
/// Distance from the meter's edge to the knob centre at 0 % / 100 %; the rail
/// itself is inset by the same amount on both sides.
const VOLUME_TRACK_INSET: f32 = 7.0;
/// Knob diameter.
const VOLUME_KNOB: f32 = 13.0;
/// Id of the zero-paint probe that records the volume track's bounds.
const VOLUME_ANCHOR_ID: &str = "volume-track-anchor";
/// Group names used to lift a binding label to full text contrast while its row
/// is hovered. Static so hovering never allocates.
const BINDING_HOVER_GROUPS: [&str; 10] = [
    "binding-hover-0",
    "binding-hover-1",
    "binding-hover-2",
    "binding-hover-3",
    "binding-hover-4",
    "binding-hover-5",
    "binding-hover-6",
    "binding-hover-7",
    "binding-hover-8",
    "binding-hover-9",
];

/// One jump requested from the section index: the section to emphasise and the
/// scroll offset (negative or zero, in pixels) that landing on its top produces
/// after the panel's own clamp. Kept so a later layout change can be told apart
/// from the jump itself.
#[derive(Clone, Copy, Debug, PartialEq)]
struct SectionJump {
    index: usize,
    target_y: f32,
}

/// Scroll offset that puts `item_top` at `panel_top`, clamped to the scrollable
/// range `-max_y..=0`. GPUI reports `max_offset()` as a positive extent while
/// the live offset is negative (or zero).
fn scroll_target_y(panel_top: f32, item_top: f32, max_y: f32) -> f32 {
    let max_y = if max_y.is_finite() {
        max_y.max(0.0)
    } else {
        0.0
    };
    let target = panel_top - item_top;
    if target.is_finite() {
        target.clamp(-max_y, 0.0)
    } else {
        0.0
    }
}

/// Section highlighted by the index for a given scroll position.
///
/// `top_item` is the first section intersecting the top of the panel. The last
/// section is shorter than the viewport, so it can never reach the top: when
/// the panel is scrolled all the way to its end it wins instead. `max_y` is the
/// positive scroll extent and `offset_y` is <= 0, hence the negated bound.
fn section_for_scroll(top_item: usize, offset_y: f32, max_y: f32) -> usize {
    let last = SECTION_COUNT - 1;
    let max_y = if max_y.is_finite() {
        max_y.max(0.0)
    } else {
        0.0
    };
    if max_y > 0.5 && offset_y.is_finite() && offset_y <= -max_y + 2.0 {
        last
    } else {
        top_item.min(last)
    }
}

/// A click jump stays in force only while the layout still lands where the
/// click expected. A window resize, a folder-list change or a language switch
/// moves the target, and the highlight returns to following the real scroll.
fn validate_section_jump(
    jump: Option<SectionJump>,
    current_target: impl Fn(usize) -> Option<f32>,
) -> Option<SectionJump> {
    let jump = jump?;
    if jump.index >= SECTION_COUNT {
        return None;
    }
    let target = current_target(jump.index)?;
    ((target - jump.target_y).abs() <= 1.5).then_some(jump)
}

/// True for scripts whose glyphs occupy a full em (CJK, full-width forms).
fn is_wide_char(c: char) -> bool {
    matches!(
        c as u32,
        0x1100..=0x115F
            | 0x2E80..=0xA4CF
            | 0xAC00..=0xD7A3
            | 0xF900..=0xFAFF
            | 0xFE30..=0xFE4F
            | 0xFF00..=0xFF60
            | 0xFFE0..=0xFFE6
            | 0x20000..=0x3FFFD
    )
}

/// Rough advance width, in em, of a heading. CJK glyphs are one em wide. Latin
/// copy uses the narrow serif display face (about 0.42 em on average); the
/// bold sans fallback used by Cyrillic is wider (about 0.62 em). Deliberately
/// generous so a fitted heading never overflows its column.
fn heading_em_width(text: &str, serif: bool) -> f32 {
    let narrow = if serif { 0.42 } else { 0.62 };
    text.chars()
        .map(|c| if is_wide_char(c) { 1.0 } else { narrow })
        .sum()
}

/// Heading size for the editorial column: 60 px at most for the serif Latin
/// masthead, 46 px at most for the bold sans fallback. Long translations shrink
/// to stay inside the column: German "Einstellungen" and Italian
/// "Impostazioni" at 60 px, or Russian "Настройки" at 46 px, are wider than the
/// 204 px narrow column and would otherwise run into the settings panel.
fn heading_font_size(text: &str, side_w: f32, serif: bool) -> f32 {
    let max = if serif { 60.0 } else { 46.0 };
    let em = heading_em_width(text, serif);
    if em <= 0.0 {
        return max;
    }
    (side_w / em).clamp(16.0, max)
}

fn clamp_volume(volume: f32) -> f32 {
    if volume.is_nan() {
        0.0
    } else {
        volume.clamp(0.0, 1.0)
    }
}

/// Snap a volume to the 5 % steps the settings model stores, matching
/// `AppView::set_volume`, so a drag only saves when the value really changes.
fn quantize_volume(volume: f32) -> f32 {
    (clamp_volume(volume) * 20.0).round() / 20.0
}

/// Display geometry for the master-volume track, derived from one finite,
/// clamped fraction so the fill, knob and percentage can never disagree or
/// produce a NaN size.
#[derive(Clone, Copy, Debug, PartialEq)]
struct VolumeGeometry {
    fill_w: f32,
    knob_left: f32,
    percent: i32,
}

fn volume_geometry(volume: f32, track_w: f32) -> VolumeGeometry {
    let fraction = clamp_volume(volume);
    let inner_w = (track_w - 2.0 * VOLUME_TRACK_INSET).max(0.0);
    VolumeGeometry {
        fill_w: inner_w * fraction,
        knob_left: VOLUME_TRACK_INSET + inner_w * fraction - VOLUME_KNOB / 2.0,
        percent: (fraction * 100.0).round() as i32,
    }
}

/// Fraction under a pointer at `pointer_x`, given the track's window-space
/// bounds. Uses the same inner rail as [`volume_geometry`], so a click on the
/// knob centre yields the knob's current value.
fn volume_fraction_at(pointer_x: f32, track_left: f32, track_w: f32) -> f32 {
    let inner_w = track_w - 2.0 * VOLUME_TRACK_INSET;
    if !inner_w.is_finite() || inner_w <= 0.0 || !pointer_x.is_finite() || !track_left.is_finite() {
        return 0.0;
    }
    ((pointer_x - track_left - VOLUME_TRACK_INSET) / inner_w).clamp(0.0, 1.0)
}

/// Size of one fast-forward segment so nine speed pills always leave room for
/// the row's title and description, even at the narrowest supported window.
fn fast_forward_segment_width(panel_w: f32) -> f32 {
    let text_floor = 140.0;
    let count = FAST_FORWARD_SPEEDS.len() as f32;
    ((panel_w - 24.0 - text_floor - 8.0) / count).clamp(28.0, 40.0)
}

thread_local! {
    /// Scroll state of the settings panel. `ScrollHandle` is `Rc`-backed and not
    /// `Send`, so it lives in a thread-local for the single app window.
    static SETTINGS_SCROLL: ScrollHandle = ScrollHandle::new();
    /// Section highlighted in the left index. Clicking an entry records its
    /// target here so the highlight moves at once (the scroll offset is applied
    /// on the next prepaint); the next wheel scroll clears it and the highlight
    /// follows the scroll position again.
    static SETTINGS_JUMP: Cell<Option<SectionJump>> = const { Cell::new(None) };
    /// True between pressing on the volume track and releasing the button; a
    /// mouse-up outside the track clears it through `on_mouse_up_out`.
    static VOLUME_DRAG: Cell<bool> = const { Cell::new(false) };
}

/// Animated opacity of the popover's drop shadow. GPUI multiplies element
/// opacity into each primitive separately (no group compositing), so a shadow
/// at full strength would show through the translucent panel mid-fade; ramping
/// the ink by `t³` keeps it hidden until the panel is nearly opaque.
fn popover_shadow(theme: &Theme, strength: f32) -> Vec<BoxShadow> {
    let base = rgba(theme.shadow);
    let k = strength.clamp(0.0, 1.0);
    let ink = |factor: f32| {
        Hsla::from(Rgba {
            a: (base.a * factor * k).clamp(0.0, 1.0),
            ..base
        })
    };
    vec![
        // Resting shadow matches theme.popover_shadow() (0, 20, blur 56) plus a
        // tighter contact shadow so the panel reads as lifted off the paper.
        BoxShadow::new(px(0.0), px(20.0), ink(1.0)).blur_radius(px(56.0)),
        BoxShadow::new(px(0.0), px(2.0), ink(0.5)).blur_radius(px(10.0)),
    ]
}

/// One language option row. Label color is inherited from the row so the hover
/// state can brighten both text and background; the check icon marks the
/// current choice so selection never relies on color alone.
fn language_option(
    language: Language,
    label: &'static str,
    resolved_native: &'static str,
    active: bool,
    theme: &Theme,
    cx: &mut Context<AppView>,
) -> Stateful<Div> {
    let hover_bg = if active {
        theme.accent_soft
    } else {
        theme.surface_hover
    };
    let hover_text = theme.text;
    let is_system = language == Language::System;
    let mut row = div()
        .id(("language-option", language as usize))
        .flex()
        .items_center()
        .justify_between()
        .gap(px(8.0))
        .h(px(LANG_OPTION_H))
        .px(px(11.0))
        .rounded(px(8.0))
        .bg(if active {
            rgb(theme.accent_soft)
        } else {
            rgba(0x00000000)
        })
        .text_color(rgb(if active { theme.text } else { theme.text_muted }))
        .cursor_pointer()
        .hover(move |style| style.bg(rgb(hover_bg)).text_color(rgb(hover_text)))
        .on_mouse_down(
            MouseButton::Left,
            cx.listener(|this, _: &MouseDownEvent, window, cx| {
                // Keep keyboard focus on the app root so Esc can dismiss the
                // popover, and stop the root's click-outside handler from
                // closing it before the option's click fires. Stopping that
                // handler must not leak the binding row's waiting state.
                window.focus(&this.focus_handle, cx);
                if this.rebind.take().is_some() {
                    cx.notify();
                }
                cx.stop_propagation();
            }),
        )
        .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
            // Switching language re-flows the page, so a pending index jump
            // no longer describes where the click would land.
            SETTINGS_JUMP.with(|jump| jump.set(None));
            this.set_language(language, cx)
        }))
        .child(
            div()
                .flex()
                .items_center()
                .gap(px(6.0))
                .min_w(px(0.0))
                .child(
                    div()
                        .text_size(px(type_scale::BODY))
                        .line_height(relative(1.2))
                        .font_family(FONT_SANS)
                        .font_weight(if active {
                            FontWeight::SEMIBOLD
                        } else {
                            FontWeight::MEDIUM
                        })
                        .child(label),
                )
                .when(is_system, |this| {
                    this.child(
                        div()
                            .text_size(px(type_scale::META))
                            .line_height(relative(1.2))
                            .font_family(FONT_SANS)
                            // Inherit the row colour: muted at rest, full text on
                            // hover and on the selected accent bed, which keeps
                            // the hint at WCAG AA in every state.
                            .child(format!("· {resolved_native}")),
                    )
                }),
        );
    if active {
        row = row.child(icon_c(icons::CHECK, 14.0, rgb(theme.accent)));
    }
    row
}

/// A section of the scrolling panel. A hairline on top is the only rule; the
/// first section uses the stronger token so the column has a clear start.
fn section(theme: &Theme, first: bool) -> Div {
    div()
        .flex()
        .flex_col()
        .flex_none()
        .w_full()
        .pt(px(22.0))
        .pb(px(4.0))
        .border_t_1()
        .border_color(rgb(if first {
            theme.border_strong
        } else {
            theme.border
        }))
}

/// Section header: accent icon, 15 px title, a quiet hint and a mono folio.
fn section_header(
    theme: &Theme,
    icon_path: &'static str,
    title: &'static str,
    hint: &'static str,
    folio: &'static str,
) -> Div {
    let mut row = div()
        .flex()
        .flex_row()
        .items_center()
        .gap(px(9.0))
        .w_full()
        .pb(px(2.0))
        .child(icon_c(icon_path, 16.0, rgb(theme.accent)))
        .child(
            div()
                .flex_none()
                .text_size(px(type_scale::TITLE))
                .line_height(relative(1.2))
                .font_family(FONT_SANS)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(rgb(theme.text))
                .child(title),
        );
    if hint.is_empty() {
        row = row.child(div().flex_1().min_w(px(0.0)));
    } else {
        row = row.child(
            div()
                .flex_1()
                .min_w(px(0.0))
                .ml(px(6.0))
                .text_size(px(type_scale::META))
                .line_height(relative(1.35))
                .font_family(FONT_SANS)
                .text_color(rgb(theme.text_faint))
                .child(hint),
        );
    }
    row.child(
        div()
            .flex_none()
            .text_size(px(type_scale::MICRO))
            .line_height(relative(1.0))
            .font_family(FONT_MONO)
            .font_weight(FontWeight::MEDIUM)
            .text_color(rgb(theme.text_faint))
            .child(folio),
    )
}

/// Quiet supporting copy under a row title.
fn row_note(theme: &Theme, text: impl Into<SharedString>) -> Div {
    div()
        .max_w(px(540.0))
        .text_size(px(type_scale::DETAIL))
        .line_height(relative(1.5))
        .font_family(FONT_SANS)
        .text_color(rgb(theme.text_muted))
        .child(text.into())
}

/// One setting row: title and supporting copy on the left, the control on the
/// right, and a single hairline below everything but the last row.
fn setting_row(
    theme: &Theme,
    title: impl Into<SharedString>,
    description: impl IntoElement,
    control: impl IntoElement,
    last: bool,
) -> Div {
    let mut row = div()
        .flex()
        .flex_row()
        .items_center()
        .justify_between()
        .gap(px(24.0))
        .w_full()
        .py(px(15.0))
        .child(
            div()
                .flex()
                .flex_col()
                .gap(px(5.0))
                .flex_1()
                .min_w(px(0.0))
                .child(
                    div()
                        .text_size(px(type_scale::TITLE))
                        .line_height(relative(1.35))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(rgb(theme.text))
                        .child(title.into()),
                )
                .child(description),
        )
        .child(
            div()
                .flex()
                .items_center()
                .justify_end()
                .gap(px(8.0))
                .flex_none()
                .child(control),
        );
    if !last {
        row = row.border_b_1().border_color(rgb(theme.border));
    }
    row
}

/// Quiet outlined button for row-level actions (reset keymap, rescan library).
fn secondary_button(
    theme: &Theme,
    id: impl Into<ElementId>,
    icon_path: &'static str,
    label: &'static str,
) -> Stateful<Div> {
    let hover_bg = theme.surface_hover;
    let hover_border = theme.border_strong;
    let hover_fg = theme.text;
    div()
        .id(id)
        .flex()
        .items_center()
        .gap(px(7.0))
        .flex_none()
        .h(px(36.0))
        .px(px(13.0))
        .rounded(px(9.0))
        .bg(rgb(theme.surface))
        .border_1()
        .border_color(rgb(theme.border))
        .text_size(px(type_scale::DETAIL))
        .line_height(relative(1.0))
        .font_family(FONT_SANS)
        .font_weight(FontWeight::MEDIUM)
        .text_color(rgb(theme.text_muted))
        .cursor_pointer()
        .hover(move |style| {
            style
                .bg(rgb(hover_bg))
                .border_color(rgb(hover_border))
                .text_color(rgb(hover_fg))
        })
        .active(|style| style.opacity(0.72))
        .child(icon_c(icon_path, 14.0, rgb(theme.text_muted)))
        .child(label)
}

/// Right-aligned monospace value used by the About rows.
fn meta_value(text: String, color: u32, max_w: f32) -> Div {
    div()
        .flex_none()
        .max_w(px(max_w))
        .overflow_hidden()
        .text_ellipsis()
        .text_right()
        .text_size(px(type_scale::META))
        .line_height(relative(1.35))
        .font_family(FONT_MONO)
        .font_weight(FontWeight::MEDIUM)
        .text_color(rgb(color))
        .child(text)
}

impl AppView {
    /// Map a pointer x position to a volume step while the track is being
    /// clicked or dragged. The anchor probe recorded the track's window-space
    /// bounds on the previous frame; the track does not move during a drag.
    fn volume_from_pointer(&mut self, pointer_x: f32, cx: &mut Context<Self>) {
        let Some(bounds) = anchor_bounds(&ElementId::from(VOLUME_ANCHOR_ID)) else {
            return;
        };
        let fraction = volume_fraction_at(
            pointer_x,
            f32::from(bounds.left()),
            f32::from(bounds.size.width),
        );
        let target = quantize_volume(fraction);
        let current = self.settings.volume;
        if !current.is_finite() || (target - clamp_volume(current)).abs() > 1e-4 {
            self.set_volume(target, cx);
        }
    }

    pub(crate) fn render_settings(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let lang = self.lang;
        // Borrow the settings instead of cloning the keymap, recent list and
        // library folders on every repaint; only the handful of values captured
        // by listeners below need to be copied.
        let settings = &self.settings;
        let core_info = &self.core_info;
        let dll_path = &self.dll_path;
        let audio_available = self.audio.available();
        let audio_error = self.audio.error();
        let rebind = self.rebind;
        let volume = clamp_volume(settings.volume);

        // ---- Responsive geometry -----------------------------------------
        // The view sits to the right of the 84 px rail, below the top bar, so
        // the full viewport width minus the rail is the space we can use.
        let viewport_w = f32::from(window.viewport_size().width);
        let content_w = (viewport_w - SIDEBAR_WIDTH - 2.0 * MAIN_PAD_X).max(320.0);
        let compact = content_w < COMPACT_BELOW;
        let side_w = if compact { SIDE_W_NARROW } else { SIDE_W_WIDE };
        let col_gap = if compact {
            COLUMN_GAP_NARROW
        } else {
            COLUMN_GAP_WIDE
        };
        let panel_w = (content_w - side_w - col_gap).max(320.0);
        // Two equal binding columns with a 24 px gutter at every width.
        let bind_w = ((panel_w - 25.0) / 2.0).max(160.0);
        let volume_track_w = if panel_w >= 760.0 { 150.0 } else { 104.0 };
        let about_meta_w = (panel_w * 0.42).clamp(220.0, 400.0);
        let ff_seg_w = fast_forward_segment_width(panel_w);

        let scroll = SETTINGS_SCROLL.with(|handle| handle.clone());

        // ---- Left editorial column ----------------------------------------
        let heading_text: &'static str = lang.t("Settings");
        // Fraunces covers Latin languages and Noto Serif SC covers Chinese and
        // Japanese; Russian keeps the bold UI sans. The masthead is fitted to
        // the editorial column so long translations cannot overlap the panel.
        let heading_serif = i18n::lang_uses_serif(lang);
        let heading_size = heading_font_size(heading_text, side_w, heading_serif);
        let heading = if heading_serif {
            div()
                .mt(px(14.0))
                .font_family(i18n::serif_font(lang))
                .font_weight(FontWeight::NORMAL)
                .text_size(px(heading_size))
                .line_height(relative(0.96))
                .text_color(rgb(theme.text))
                .child(heading_text)
        } else {
            div()
                .mt(px(16.0))
                .font_family(FONT_SANS)
                .font_weight(FontWeight::BOLD)
                .text_size(px(heading_size))
                .line_height(relative(1.08))
                .text_color(rgb(theme.text))
                .child(heading_text)
        };
        let eyebrow = div()
            .font_family(FONT_MONO)
            .font_weight(FontWeight::SEMIBOLD)
            .text_size(px(type_scale::MICRO))
            .line_height(relative(1.0))
            .text_color(rgb(theme.text_muted))
            .child("PREFERENCES");
        let intro = div()
            .mt(px(14.0))
            .max_w(px(side_w - 4.0))
            .text_size(px(type_scale::BODY))
            .line_height(relative(1.72))
            .font_family(FONT_SANS)
            .text_color(rgb(theme.text_muted))
            .child(lang.t("Make Miyu feel like yours. Changes save automatically."));

        // Which section the index should emphasise: a pending click wins until
        // the next wheel scroll (or until the layout moves its target), otherwise
        // the scroll position decides. `top_item`/the section tops come from the
        // last prepaint; the click applies its scroll in the next one.
        let panel_top = f32::from(scroll.bounds().top());
        let max_y = f32::from(scroll.max_offset().y);
        let requested_jump = SETTINGS_JUMP.with(|jump| jump.get());
        let jump = validate_section_jump(requested_jump, |index| {
            let item = scroll.bounds_for_item(index)?;
            Some(scroll_target_y(panel_top, f32::from(item.top()), max_y))
        });
        if requested_jump.is_some() && jump.is_none() {
            SETTINGS_JUMP.with(|jump| jump.set(None));
        }
        let active_section = match jump {
            Some(jump) => jump.index,
            None => section_for_scroll(scroll.top_item(), f32::from(scroll.offset().y), max_y),
        };
        let index_labels: [&'static str; SECTION_COUNT] = [
            lang.t("Appearance"),
            lang.t("Audio"),
            lang.t("Controls"),
            lang.t("Library"),
            lang.t("About"),
        ];
        let mut nav = div()
            .flex()
            .flex_col()
            .w_full()
            .mt(px(38.0))
            .border_t_1()
            .border_color(rgb(theme.border));
        for (index, label) in index_labels.into_iter().enumerate() {
            let active = index == active_section;
            let target_scroll = scroll.clone();
            let hover_text = theme.text;
            let item = div()
                .id(("settings-index", index))
                .flex()
                .flex_row()
                .items_center()
                .justify_between()
                .gap(px(10.0))
                .w_full()
                .h(px(42.0))
                .border_b_1()
                .border_color(rgb(theme.border))
                .cursor_pointer()
                .text_color(rgb(if active { theme.text } else { theme.text_muted }))
                .hover(move |style| style.text_color(rgb(hover_text)))
                .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
                    // Remember where this jump should land after the panel's
                    // clamp so a later resize/content change can drop it.
                    let target_y = target_scroll
                        .bounds_for_item(index)
                        .map(|item| {
                            scroll_target_y(
                                f32::from(target_scroll.bounds().top()),
                                f32::from(item.top()),
                                f32::from(target_scroll.max_offset().y),
                            )
                        })
                        .unwrap_or(0.0);
                    SETTINGS_JUMP.with(|jump| jump.set(Some(SectionJump { index, target_y })));
                    target_scroll.scroll_to_top_of_item(index);
                    this.close_language_menu(cx);
                    cx.notify();
                }))
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .items_center()
                        .gap(px(8.0))
                        .min_w(px(0.0))
                        .when(active, |this| {
                            this.child(
                                div()
                                    .flex_none()
                                    .size(px(5.0))
                                    .rounded_full()
                                    .bg(rgb(theme.accent)),
                            )
                        })
                        .child(
                            div()
                                .text_size(px(type_scale::BODY))
                                .line_height(relative(1.2))
                                .font_family(FONT_SANS)
                                .font_weight(if active {
                                    FontWeight::SEMIBOLD
                                } else {
                                    FontWeight::MEDIUM
                                })
                                .child(label),
                        ),
                )
                .child(
                    div()
                        .flex_none()
                        .text_size(px(type_scale::MICRO))
                        .line_height(relative(1.0))
                        .font_family(FONT_MONO)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgb(if active {
                            theme.accent
                        } else {
                            theme.text_faint
                        }))
                        .child(format!("{:02}", index + 1)),
                );
            nav = nav.child(item);
        }
        let core_meta = match &core_info {
            Ok(info) => format!("CORE ABI {} · GPUI 0.3", info.abi),
            Err(_) => "CORE ABI — · GPUI 0.3".to_string(),
        };
        let side_meta = div()
            .flex()
            .flex_col()
            .gap(px(7.0))
            .mt_auto()
            .pt(px(28.0))
            .font_family(FONT_MONO)
            .text_size(px(type_scale::MICRO))
            .line_height(relative(1.5))
            .text_color(rgb(theme.text_faint))
            .child(format!("MIYU DESKTOP · v{}", env!("CARGO_PKG_VERSION")))
            .child(core_meta);
        let side = div()
            .flex()
            .flex_col()
            .flex_none()
            .w(px(side_w))
            .h_full()
            .min_h(px(0.0))
            .pt(px(2.0))
            .child(eyebrow)
            .child(heading)
            .child(intro)
            .child(nav)
            .child(side_meta);

        // ---- Appearance controls ------------------------------------------
        let theme_control = animated_segments(
            "theme-segments",
            vec![
                Segment::new(
                    "theme-dark",
                    lang.t("Dark"),
                    cx.listener(|this, _: &ClickEvent, _, cx| this.set_theme(ThemeMode::Dark, cx)),
                )
                .icon(icons::MOON),
                Segment::new(
                    "theme-light",
                    lang.t("Light"),
                    cx.listener(|this, _: &ClickEvent, _, cx| this.set_theme(ThemeMode::Light, cx)),
                )
                .icon(icons::SUN),
            ],
            usize::from(settings.theme == ThemeMode::Light),
            88.0,
            &theme,
        );

        // Language trigger: 40 px tall, 180 px minimum, accent outline while
        // open. Geometry stays in sync with the popover anchor below.
        let language_open = self.language_menu_open;
        let language_menu_seq = self.language_menu_seq;
        let trigger_bg = if language_open {
            theme.surface_hover
        } else {
            theme.surface
        };
        let trigger_border = if language_open {
            theme.accent
        } else {
            theme.border
        };
        let trigger_hover_bg = theme.surface_hover;
        let trigger_hover_border = if language_open {
            theme.accent
        } else {
            theme.border_strong
        };
        let trigger_chevron = if language_open {
            theme.accent
        } else {
            theme.text_muted
        };
        let inner_trigger = div()
            .id("language-trigger")
            .flex()
            .items_center()
            .justify_between()
            .gap(px(14.0))
            .h(px(LANG_TRIGGER_H))
            .min_w(px(LANG_TRIGGER_MIN_W))
            .pl(px(12.0))
            .pr(px(10.0))
            .rounded(px(10.0))
            .bg(rgb(trigger_bg))
            .border_1()
            .border_color(rgb(trigger_border))
            .text_color(rgb(theme.text))
            .cursor_pointer()
            .hover(move |style| {
                style
                    .bg(rgb(trigger_hover_bg))
                    .border_color(rgb(trigger_hover_border))
            })
            .active(|style| style.opacity(0.85))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _: &MouseDownEvent, window, cx| {
                    // Same as the options: keep root focus (Esc) and let the
                    // click toggle the menu instead of click-outside closing it.
                    // The root handler that normally disarms a waiting binding
                    // row is bypassed here, so clear it explicitly.
                    window.focus(&this.focus_handle, cx);
                    if this.rebind.take().is_some() {
                        cx.notify();
                    }
                    cx.stop_propagation();
                }),
            )
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_language_menu(cx)))
            .child(
                div()
                    .text_size(px(type_scale::BODY))
                    .line_height(relative(1.2))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::MEDIUM)
                    .child(settings.language.label(lang)),
            )
            .child(icon_c(
                if language_open {
                    icons::CHEVRON_UP
                } else {
                    icons::CHEVRON_DOWN
                },
                14.0,
                rgb(trigger_chevron),
            ));
        let language_anchor_id = ElementId::from(LANG_ANCHOR_ID);
        let language_trigger = div()
            .relative()
            .flex_none()
            .child(inner_trigger)
            .child(anchor_probe(language_anchor_id.clone()));

        // Floating popover content (rendered only while open). It is a normal
        // `Div` in flow terms only for the deferred layer below; the layer
        // itself is an absolutely positioned, deferred `anchored()` sibling of
        // the columns, so it never reflows the page and is never clipped.
        let popover_panel = if language_open {
            let mut options = div().flex().flex_row().flex_wrap().gap(px(4.0)).w_full();
            for language in Language::ALL {
                if language == Language::System {
                    continue;
                }
                let active = settings.language == language;
                options = options.child(
                    language_option(
                        language,
                        language.label(lang),
                        lang.native_name(),
                        active,
                        &theme,
                        cx,
                    )
                    .w(px(LANG_OPTION_W)),
                );
            }
            let system_active = settings.language == Language::System;
            let panel = div()
                .id("language-menu")
                .flex()
                .flex_col()
                .w(px(LANG_POPOVER_W))
                .p(px(6.0))
                .rounded(px(14.0))
                .bg(rgb(theme.surface_raised))
                .border_1()
                .border_color(rgb(theme.border_strong))
                .occlude()
                // Clicks on the panel's padding must not reach the root's
                // click-outside handler; options stop propagation themselves.
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|this, _: &MouseDownEvent, window, cx| {
                        window.focus(&this.focus_handle, cx);
                        if this.rebind.take().is_some() {
                            cx.notify();
                        }
                        cx.stop_propagation();
                    }),
                )
                .child(
                    language_option(
                        Language::System,
                        lang.t("System"),
                        lang.native_name(),
                        system_active,
                        &theme,
                        cx,
                    )
                    .w_full(),
                )
                .child(
                    div()
                        .h(px(1.0))
                        .w_full()
                        .bg(rgb(theme.border))
                        .mt(px(6.0))
                        .mb(px(6.0)),
                )
                .child(options)
                .with_animation(
                    ("language-popover", language_menu_seq),
                    Animation::new(Duration::from_millis(180)).with_easing(ease_out_quint()),
                    move |el, t| {
                        el.opacity(t)
                            // Slide the last 6 px up into place while fading in.
                            .top(px(6.0 * (1.0 - t)))
                            // Ramp the shadow ink by t³ to avoid shadow show-through.
                            .shadow(popover_shadow(&theme, t * t * t))
                    },
                );
            Some(panel)
        } else {
            None
        };
        let popover_layer = popover_panel.map(|panel| {
            // The probe recorded the trigger's window bounds on the previous
            // frame. Opening the popover does not move the trigger (the layer is
            // deferred/absolute and out of flow), so those are still current.
            let fallback = Bounds::new(
                point(
                    px((viewport_w - MAIN_PAD_X - LANG_TRIGGER_MIN_W).max(16.0)),
                    px(TITLEBAR_HEIGHT + 180.0),
                ),
                size(px(LANG_TRIGGER_MIN_W), px(LANG_TRIGGER_H)),
            );
            let anchor = anchor_bounds(&language_anchor_id).unwrap_or(fallback);
            deferred(
                anchored()
                    // Popover's top-right corner on the trigger's bottom-right
                    // corner: right-aligned dropdown, 8 px below the trigger.
                    .anchor(Anchor::TopRight)
                    .attach(anchor, Anchor::BottomRight)
                    .offset(point(px(0.0), px(LANG_POPOVER_GAP)))
                    // Flip above the trigger when there is no room below and keep
                    // a 12 px safety margin from every window edge.
                    .snap_to_window_with_margin(px(12.0))
                    .child(panel),
            )
            // Paint after every normal element in the tree, above the columns.
            .with_priority(20)
        });

        let scale_toggle = animated_toggle("toggle-scale", settings.integer_scale, &theme)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_pixel_scale(cx)));

        let fill_toggle = animated_toggle("toggle-fill-window", settings.fill_window, &theme)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_fill_window(cx)));
        let fill_segments = vec![
            Segment::new(
                "fill-mode-fit",
                lang.t("Fit"),
                cx.listener(|this, _: &ClickEvent, _, cx| this.set_fill_mode(FillMode::Fit, cx)),
            ),
            Segment::new(
                "fill-mode-cover",
                lang.t("Cover"),
                cx.listener(|this, _: &ClickEvent, _, cx| this.set_fill_mode(FillMode::Cover, cx)),
            ),
            Segment::new(
                "fill-mode-stretch",
                lang.t("Stretch"),
                cx.listener(|this, _: &ClickEvent, _, cx| {
                    this.set_fill_mode(FillMode::Stretch, cx)
                }),
            ),
        ];
        let fill_control = animated_segments(
            "fill-mode-segments",
            fill_segments,
            settings.fill_mode.index(),
            82.0,
            &theme,
        );

        let ff_active = FAST_FORWARD_SPEEDS
            .iter()
            .position(|&speed| speed == settings.fast_forward_speed)
            .unwrap_or(0);
        let mut ff_segments = Vec::with_capacity(FAST_FORWARD_SPEEDS.len());
        for speed in FAST_FORWARD_SPEEDS {
            ff_segments.push(Segment::new(
                ("ff-speed", speed as usize),
                format!("{speed}×"),
                cx.listener(move |this, _: &ClickEvent, _, cx| this.set_ff_speed(speed, cx)),
            ));
        }
        let ff_control = animated_segments(
            "ff-speed-segments",
            ff_segments,
            ff_active,
            ff_seg_w,
            &theme,
        );

        let appearance = section(&theme, true)
            .child(section_header(
                &theme,
                icons::SUN,
                lang.t("Appearance"),
                lang.t("Theme, pixels and fast-forward"),
                FOLIOS[0],
            ))
            .child(setting_row(
                &theme,
                lang.t("Theme"),
                row_note(
                    &theme,
                    lang.t("Dark is tuned for low-light sessions; Light keeps things airy."),
                ),
                theme_control,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Language"),
                row_note(
                    &theme,
                    lang.t("Interface language. Follow the Windows display language, or set it explicitly."),
                ),
                language_trigger,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Pixel-perfect scaling"),
                row_note(
                    &theme,
                    lang.t("Integer-scale the game canvas with nearest-neighbour pixels. Turn off to fill the stage."),
                ),
                scale_toggle,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Full-window player"),
                row_note(
                    &theme,
                    lang.t("Let the game fill the window edge to edge under floating controls. Move the mouse to reveal them; Esc returns to the library."),
                ),
                fill_toggle,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Window fill mode"),
                row_note(
                    &theme,
                    lang.t("Fit keeps the whole frame visible. Cover fills the window and crops the edges. Stretch fills the window and distorts the picture."),
                ),
                fill_control,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Fast-forward speed"),
                row_note(
                    &theme,
                    lang.t("How fast fast-forward runs above normal speed, whether toggled in the player or held with Tab."),
                ),
                ff_control,
                true,
            ));

        // ---- Audio --------------------------------------------------------
        let audio_toggle = animated_toggle("toggle-audio", settings.audio_enabled, &theme)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_audio_enabled(cx)));
        let mute_toggle = animated_toggle("toggle-mute", settings.muted, &theme)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_mute(cx)));

        let meter_on = settings.audio_enabled && !settings.muted;
        let meter_fill = if meter_on {
            theme.text
        } else {
            theme.border_strong
        };
        let meter_track = if meter_on {
            rgb(theme.border_strong).opacity(0.48)
        } else {
            rgb(theme.border)
        };
        let knob_border = if meter_on {
            theme.text
        } else {
            theme.border_strong
        };
        let geometry = volume_geometry(volume, volume_track_w);
        // Vertical centre of the 32 px pointer target; the 3 px rail and the
        // 13 px knob are both centred on it.
        let track_mid = VOLUME_TRACK_H / 2.0;
        let volume_meter = div()
            .id("volume-track")
            .relative()
            .flex_none()
            .w(px(volume_track_w))
            .h(px(VOLUME_TRACK_H))
            .rounded(px(8.0))
            .cursor_pointer()
            .hover(move |style| style.bg(rgb(theme.surface_hover)))
            // Click-to-seek and drag: the whole padded track is the pointer
            // target, and the value is quantised to the model's 5 % steps so a
            // drag only persists when the step really changes.
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, event: &MouseDownEvent, _window, cx| {
                    VOLUME_DRAG.set(true);
                    this.volume_from_pointer(f32::from(event.position.x), cx);
                }),
            )
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(|_, _: &MouseUpEvent, _, _| VOLUME_DRAG.set(false)),
            )
            .on_mouse_up_out(
                MouseButton::Left,
                cx.listener(|_, _: &MouseUpEvent, _, _| VOLUME_DRAG.set(false)),
            )
            .child(
                div()
                    .absolute()
                    .left(px(VOLUME_TRACK_INSET))
                    .right(px(VOLUME_TRACK_INSET))
                    .top(px(track_mid - 1.5))
                    .h(px(3.0))
                    .rounded_full()
                    .bg(meter_track)
                    .child(
                        div()
                            .h_full()
                            .w(px(geometry.fill_w))
                            .rounded_full()
                            .bg(rgb(meter_fill)),
                    ),
            )
            .child(
                div()
                    .absolute()
                    .top(px(track_mid - VOLUME_KNOB / 2.0))
                    .left(px(geometry.knob_left))
                    .size(px(VOLUME_KNOB))
                    .rounded_full()
                    .bg(rgb(theme.surface_raised))
                    .border_1()
                    .border_color(rgb(knob_border))
                    .shadow(vec![
                        BoxShadow::new(px(0.0), px(2.0), Hsla::from(rgba(theme.shadow)))
                            .blur_radius(px(4.0)),
                    ]),
            )
            // Zero-paint probe: records the track's window-space bounds for the
            // pointer handlers above. It is the last child so it never shifts
            // the rail or knob.
            .child(anchor_probe(ElementId::from(VOLUME_ANCHOR_ID)));
        let volume_button = |id: &'static str, icon_path: &'static str| -> Stateful<Div> {
            div()
                .id(id)
                .flex()
                .items_center()
                .justify_center()
                .flex_none()
                .size(px(28.0))
                .rounded(px(8.0))
                .bg(rgb(theme.surface))
                .border_1()
                .border_color(rgb(theme.border))
                .cursor_pointer()
                .hover(|style| {
                    style
                        .bg(rgb(theme.surface_hover))
                        .border_color(rgb(theme.border_strong))
                })
                .active(|style| style.opacity(0.72))
                .child(icon_c(icon_path, 13.0, rgb(theme.text_muted)))
        };
        let volume_minus = volume_button("volume-minus", icons::MINUS)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.adjust_volume(-0.05, cx)));
        let volume_plus = volume_button("volume-plus", icons::PLUS)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.adjust_volume(0.05, cx)));
        let volume_control = div()
            .flex()
            .items_center()
            .gap(px(8.0))
            .child(volume_minus)
            .child(volume_meter)
            .child(
                div()
                    .w(px(40.0))
                    .text_size(px(type_scale::META))
                    .line_height(relative(1.0))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(rgb(if meter_on {
                        theme.text_muted
                    } else {
                        theme.text_faint
                    }))
                    .text_right()
                    .child(format!("{}%", geometry.percent)),
            )
            .child(volume_plus);

        let sample_rate = self.audio.sample_rate().to_string();
        let mut status_color = theme.text_muted;
        let mut status_dot_color = theme.text_faint;
        let audio_status = if let Some(err) = &audio_error {
            status_color = theme.danger;
            status_dot_color = theme.danger;
            i18n::tf(
                lang,
                "Audio device unavailable ({0}). The game still runs silently.",
                &[err],
            )
        } else if !audio_available {
            lang.t("No audio device found. The game still runs silently.")
                .to_string()
        } else {
            status_dot_color = theme.success;
            i18n::tf(
                lang,
                "Output device is ready at {0} Hz stereo.",
                &[&sample_rate],
            )
        };
        let audio_note = div()
            .flex()
            .flex_row()
            .items_start()
            .gap(px(7.0))
            .max_w(px(540.0))
            .child(
                div()
                    .flex_none()
                    .mt(px(5.5))
                    .size(px(5.0))
                    .rounded_full()
                    .bg(rgb(status_dot_color)),
            )
            .child(
                div()
                    .flex_1()
                    .min_w(px(0.0))
                    .text_size(px(type_scale::DETAIL))
                    .line_height(relative(1.5))
                    .font_family(FONT_SANS)
                    .text_color(rgb(status_color))
                    .child(audio_status),
            );
        let audio = section(&theme, false)
            .child(section_header(
                &theme,
                icons::VOLUME,
                lang.t("Audio"),
                lang.t("Playback and volume"),
                FOLIOS[1],
            ))
            .child(setting_row(
                &theme,
                lang.t("Audio output"),
                audio_note,
                audio_toggle,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Mute"),
                row_note(
                    &theme,
                    lang.t("Silence audio without changing the volume level."),
                ),
                mute_toggle,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Volume"),
                row_note(
                    &theme,
                    lang.t(
                        "Master volume for emulated sound. You can also use the − and + buttons.",
                    ),
                ),
                volume_control,
                true,
            ));

        // ---- Controls -----------------------------------------------------
        let reset_button = secondary_button(
            &theme,
            "reset-keymap",
            icons::REFRESH,
            lang.t("Reset to defaults"),
        )
        .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.reset_keymap(cx)));
        let binding_grid = div()
            .flex()
            .flex_row()
            .flex_wrap()
            .gap_x(px(24.0))
            .w_full()
            .pt(px(2.0))
            .children(binding_rows(
                &theme,
                lang,
                &settings.keymap,
                rebind,
                bind_w,
                cx,
            ));
        let reset_row = div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .gap(px(20.0))
            .w_full()
            .border_t_1()
            .border_color(rgb(theme.border))
            .pt(px(14.0))
            .pb(px(12.0))
            .child(
                div()
                    .flex_1()
                    .min_w(px(0.0))
                    .max_w(px(560.0))
                    .text_size(px(type_scale::META))
                    .line_height(relative(1.5))
                    .font_family(FONT_SANS)
                    .text_color(rgb(theme.text_muted))
                    .child(lang.t(
                        "Bindings are stored in settings.json. Keys already in use are swapped automatically.",
                    )),
            )
            .child(reset_button);

        let shortcut = |key: &'static str, label: &'static str| {
            div()
                .flex()
                .items_center()
                .gap(px(8.0))
                .flex_none()
                .child(keycap(&theme, key))
                .child(
                    div()
                        .text_size(px(type_scale::DETAIL))
                        .line_height(relative(1.3))
                        .font_family(FONT_SANS)
                        .text_color(rgb(theme.text_muted))
                        .child(label),
                )
        };
        let mut shortcut_row = div()
            .flex()
            .flex_row()
            .flex_wrap()
            .gap_x(px(22.0))
            .gap_y(px(11.0))
            .w_full();
        for (key, label) in SHORTCUTS {
            shortcut_row = shortcut_row.child(shortcut(key, lang.t(label)));
        }
        let shortcuts_block = div()
            .flex()
            .flex_col()
            .gap(px(12.0))
            .w_full()
            .border_t_1()
            .border_color(rgb(theme.border))
            .pt(px(16.0))
            .pb(px(14.0))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .child(icon_c(icons::SPARKLES, 14.0, rgb(theme.text_muted)))
                    .child(
                        div()
                            .text_size(px(type_scale::BODY))
                            .line_height(relative(1.2))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child(lang.t("App shortcuts")),
                    )
                    .child(
                        div()
                            .ml(px(2.0))
                            .text_size(px(type_scale::META))
                            .line_height(relative(1.2))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_faint))
                            .child(lang.t("Fixed for now")),
                    ),
            )
            .child(shortcut_row);

        let controls = section(&theme, false)
            .child(section_header(
                &theme,
                icons::KEYBOARD,
                lang.t("Controls"),
                lang.t("Click a binding, then press a key · Esc cancels"),
                FOLIOS[2],
            ))
            .child(binding_grid)
            .child(reset_row)
            .child(shortcuts_block);

        // ---- Library folders ---------------------------------------------
        let mut folders_body = div().flex().flex_col().w_full().pt(px(2.0));
        if settings.library_dirs.is_empty() {
            folders_body = folders_body.child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(9.0))
                    .w_full()
                    .pt(px(12.0))
                    .pb(px(16.0))
                    .child(icon_c(icons::FOLDER, 15.0, rgb(theme.text_faint)))
                    .child(row_note(
                        &theme,
                        lang.t("No folders yet. Add one to build your library."),
                    )),
            );
        } else {
            let mut list = div().flex().flex_col().w_full().pt(px(4.0));
            for (index, dir) in settings.library_dirs.iter().enumerate() {
                let label = crate::app::display_path(dir);
                let del_path = dir.clone();
                let is_last = index + 1 == settings.library_dirs.len();
                // Lift the muted path to full text while its row is hovered:
                // muted-on-hover dips under 4.5:1 in the light palette.
                let hover_group = SharedString::from(format!("lib-row-hover-{index}"));
                let hover_group_path = hover_group.clone();
                let del_btn = div()
                    .id(("remove-lib", index))
                    .flex()
                    .items_center()
                    .justify_center()
                    .flex_none()
                    .size(px(28.0))
                    .rounded(px(8.0))
                    .cursor_pointer()
                    .hover(move |style| style.bg(rgb(theme.danger_soft)))
                    .active(|style| style.opacity(0.7))
                    .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
                        // Removing a row changes the content height, so a
                        // pending index jump no longer describes the layout.
                        SETTINGS_JUMP.with(|jump| jump.set(None));
                        this.remove_library_dir(&del_path, cx)
                    }))
                    .child(icon_c(icons::TRASH, 14.0, rgb(theme.text_faint)));
                let mut entry = div().flex().flex_col().w_full();
                if !is_last {
                    entry = entry.border_b_1().border_color(rgb(theme.border));
                }
                entry = entry.child(
                    div()
                        .id(("lib-row", index))
                        .group(hover_group)
                        .flex()
                        .flex_row()
                        .items_center()
                        .gap(px(10.0))
                        .w_full()
                        .h(px(46.0))
                        .px(px(9.0))
                        .rounded(px(8.0))
                        .hover(move |style| style.bg(rgb(theme.surface_hover)))
                        .child(icon_c(icons::FOLDER, 15.0, rgb(theme.text_muted)))
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .text_size(px(type_scale::DETAIL))
                                .line_height(relative(1.3))
                                .font_family(FONT_MONO)
                                .text_color(rgb(theme.text_muted))
                                .group_hover(hover_group_path, move |style| {
                                    style.text_color(rgb(theme.text))
                                })
                                .overflow_hidden()
                                .text_ellipsis()
                                .child(label),
                        )
                        .child(del_btn),
                );
                list = list.child(entry);
            }
            folders_body = folders_body.child(list);
        }
        let add_folder = div()
            .id("settings-add-folder")
            .flex()
            .items_center()
            .gap(px(7.0))
            .flex_none()
            .h(px(38.0))
            .px(px(15.0))
            .rounded(px(9.0))
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .text_size(px(type_scale::BODY))
            .line_height(relative(1.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::SEMIBOLD)
            .cursor_pointer()
            .shadow(vec![
                BoxShadow::new(px(0.0), px(2.0), Hsla::from(rgba(theme.shadow)))
                    .blur_radius(px(5.0)),
            ])
            .hover(move |style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.86))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                // The browser may add a folder row before the settings page is
                // shown again; drop a pending index jump so the highlight
                // re-derives from the scroll position afterwards.
                SETTINGS_JUMP.with(|jump| jump.set(None));
                this.open_browser(BrowserMode::AddFolder, cx)
            }))
            .child(icon_c(icons::PLUS, 14.0, rgb(theme.primary_text)))
            .child(lang.t("Add folder"));
        let rescan_button = secondary_button(
            &theme,
            "settings-rescan",
            icons::REFRESH,
            lang.t("Rescan library"),
        )
        .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.rescan_library(cx)));
        let folder_actions = div()
            .flex()
            .flex_row()
            .flex_wrap()
            .items_center()
            .gap(px(10.0))
            .w_full()
            .border_t_1()
            .border_color(rgb(theme.border))
            .pt(px(14.0))
            .pb(px(14.0))
            .child(add_folder)
            .child(rescan_button);
        let library = section(&theme, false)
            .child(section_header(
                &theme,
                icons::FOLDER,
                lang.t("Library folders"),
                lang.t("Scanned for .gb, .gbc and .gba files"),
                FOLIOS[3],
            ))
            .child(folders_body)
            .child(folder_actions);

        // ---- About --------------------------------------------------------
        let (core_label, core_color) = match &core_info {
            Ok(info) => (
                format!("Miyu {} · C ABI {}", info.version, info.abi),
                theme.text_muted,
            ),
            Err(err) => (i18n::tf(lang, "Unavailable · {0}", &[err]), theme.danger),
        };
        let dll_label = dll_path
            .as_ref()
            .map(|p| p.display().to_string())
            .unwrap_or_else(|| lang.t("miyu.dll not found").to_string());
        // The localised notice credits the HarmonyOS and Maple Mono families.
        // Fraunces and Noto Serif SC (the display pair) are appended in English
        // so both OFL families carry attribution in every UI language without
        // adding a new translation key.
        let fonts_notice = format!(
            "{} Fraunces © 2018 The Fraunces Project Authors (SIL OFL 1.1). Noto Serif SC © 2012 Google Inc. (SIL OFL 1.1).",
            lang.t(
                "HarmonyOS Sans Fonts are used in this application (© Huawei Device Co., Ltd., HarmonyOS Sans Fonts License Agreement). Maple Mono © 2022 The Maple Mono Project Authors (SIL OFL 1.1)."
            )
        );
        let about = section(&theme, false)
            .child(section_header(
                &theme,
                icons::INFO,
                lang.t("About"),
                "",
                FOLIOS[4],
            ))
            .child(setting_row(
                &theme,
                lang.t("Miyu Desktop"),
                row_note(
                    &theme,
                    lang.t("A native, calm frontend for the Miyu emulator."),
                ),
                meta_value(
                    format!("v{}", env!("CARGO_PKG_VERSION")),
                    theme.text_muted,
                    about_meta_w,
                ),
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Emulation core"),
                row_note(
                    &theme,
                    lang.t("Loaded at runtime through the versioned C ABI."),
                ),
                meta_value(core_label, core_color, about_meta_w),
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Core library"),
                row_note(
                    &theme,
                    lang.t("Override with the MIYU_DLL environment variable if needed."),
                ),
                meta_value(dll_label, theme.text_faint, about_meta_w),
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Interface"),
                row_note(
                    &theme,
                    lang.t("GPUI 0.3 on Windows · dark and light themes."),
                ),
                meta_value("GPUI 0.3".to_string(), theme.text_faint, about_meta_w),
                false,
            ))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(6.0))
                    .w_full()
                    .pt(px(14.0))
                    .pb(px(10.0))
                    .child(
                        div()
                            .text_size(px(type_scale::TITLE))
                            .line_height(relative(1.35))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child(lang.t("Fonts")),
                    )
                    .child(
                        div()
                            .max_w(px(720.0))
                            .text_size(px(type_scale::META))
                            .line_height(relative(1.6))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(fonts_notice),
                    ),
            )
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .pt(px(16.0))
                    .pb(px(4.0))
                    .child(
                        div()
                            .w(px(16.0))
                            .h(px(1.0))
                            .flex_none()
                            .bg(rgb(theme.border_strong)),
                    )
                    .child(
                        div()
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::MEDIUM)
                            .text_size(px(type_scale::MICRO))
                            .line_height(relative(1.0))
                            .text_color(rgb(theme.text_faint))
                            .child(format!(
                                "MIYU DESKTOP · v{} · GPUI 0.3",
                                env!("CARGO_PKG_VERSION")
                            )),
                    ),
            );

        // ---- Right scrolling column --------------------------------------
        // The five sections are the direct children of the scroll container so
        // the index can jump to them by position and the highlight can follow
        // the scroll. The floating popover lives outside this clipping column.
        let panel = div()
            .id("settings-scroll")
            .flex()
            .flex_col()
            .flex_1()
            .min_w(px(0.0))
            .h_full()
            .min_h(px(0.0))
            .overflow_y_scroll()
            .track_scroll(&scroll)
            // A small top inset lets the left eyebrow sit just above the first
            // section rule, as in the reference composition.
            .pt(px(8.0))
            .pb(px(36.0))
            // Wheel/trackpad scrolling dismisses the popover (the event keeps
            // bubbling, so the scroll itself still happens) and hands the index
            // highlight back to the scroll position.
            .on_scroll(cx.listener(|this, _: &ScrollEvent, _, cx| {
                SETTINGS_JUMP.with(|jump| jump.set(None));
                this.close_language_menu(cx);
            }))
            .child(appearance)
            .child(audio)
            .child(controls)
            .child(library)
            .child(about);

        div()
            .id("settings-root")
            .relative()
            .flex()
            .flex_row()
            .flex_1()
            .w_full()
            .h_full()
            .min_h(px(0.0))
            .px(px(MAIN_PAD_X))
            // Align the mono eyebrow with the Library masthead kicker, which
            // starts 22 px below the 76 px top bar.
            .pt(px(20.0))
            .pb(px(MAIN_PAD_BOTTOM))
            .gap(px(col_gap))
            // Volume drag tracking lives on the page, not on the 32 px track:
            // GPUI only invokes a `on_mouse_move` listener while its own hitbox
            // is hovered, so a pointer that drifts above/below the track or
            // past either end would freeze the value. The page stays hovered
            // for the whole drag, and `volume_from_pointer` clamps to 0..=1.
            // A capture-phase mouse-down disarms any stale drag before the
            // track's own bubble-phase handler can arm a new one.
            .capture_any_mouse_down(cx.listener(|_, _: &MouseDownEvent, _, _| {
                VOLUME_DRAG.set(false);
            }))
            .on_mouse_move(cx.listener(|this, event: &MouseMoveEvent, _window, cx| {
                if !VOLUME_DRAG.get() {
                    return;
                }
                if !event.dragging() {
                    VOLUME_DRAG.set(false);
                    return;
                }
                this.volume_from_pointer(f32::from(event.position.x), cx);
            }))
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(|_, _: &MouseUpEvent, _, _| VOLUME_DRAG.set(false)),
            )
            .child(side)
            .child(panel)
            // Window-level overlay layer: a deferred, anchored, absolute sibling
            // of the columns. It paints above everything, is not clipped by the
            // scrolling panel, and adds no flow size to the page.
            .when_some(popover_layer, |this, layer| this.child(layer))
    }
}

fn binding_rows(
    theme: &Theme,
    lang: crate::i18n::Lang,
    keymap: &crate::settings::KeyMap,
    rebind: Option<GameButton>,
    width: f32,
    cx: &mut Context<AppView>,
) -> Vec<AnyElement> {
    let order = [
        GameButton::Up,
        GameButton::Down,
        GameButton::Left,
        GameButton::Right,
        GameButton::A,
        GameButton::B,
        GameButton::L,
        GameButton::R,
        GameButton::Start,
        GameButton::Select,
    ];
    let mut rows = Vec::new();
    let hover_text = theme.text;
    for (index, button) in order.into_iter().enumerate() {
        let waiting = rebind == Some(button);
        let key = pretty_key(keymap.get(button));
        let last_row = index + 2 >= order.len();
        let hover_group = BINDING_HOVER_GROUPS[index];
        // Waiting rows sit on `accent_soft`; accent text on that bed is only
        // 4.30:1 in the light palette, so the waiting prompt uses full text
        // colour and the accent is carried by the border and fill instead.
        let label_color = if waiting {
            theme.text
        } else {
            theme.text_muted
        };
        let control: AnyElement = if waiting {
            div()
                .flex_none()
                .text_size(px(type_scale::META))
                .line_height(relative(1.0))
                .font_family(FONT_MONO)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(rgb(theme.text))
                .child(lang.t("Press a key…"))
                .into_any_element()
        } else {
            keycap(theme, key).into_any_element()
        };
        // The hairline lives on an outer wrapper so the clickable row inside
        // can still use a rounded hover pill without clipping its border.
        let mut slot = div().flex().flex_col().flex_none().w(px(width));
        if !last_row {
            slot = slot.border_b_1().border_color(rgb(theme.border));
        }
        slot = slot.child(
            div()
                .id(("binding", button as usize))
                .group(hover_group)
                .flex()
                .items_center()
                .justify_between()
                .gap(px(10.0))
                .w_full()
                .h(px(46.0))
                .px(px(11.0))
                .rounded(px(8.0))
                .cursor_pointer()
                .when(waiting, |this| {
                    this.bg(rgb(theme.accent_soft))
                        .border_1()
                        .border_color(rgb(theme.accent))
                })
                .hover(move |style| {
                    style.bg(rgb(if waiting {
                        theme.accent_soft
                    } else {
                        theme.surface_hover
                    }))
                })
                .on_click(
                    cx.listener(move |this, _: &ClickEvent, _, cx| this.begin_rebind(button, cx)),
                )
                .child(
                    div()
                        .text_size(px(type_scale::BODY))
                        .line_height(relative(1.2))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgb(label_color))
                        // Hovering the row lifts muted text to full contrast;
                        // muted-on-hover is 4.35:1 in the light palette.
                        .group_hover(hover_group, move |style| style.text_color(rgb(hover_text)))
                        .child(i18n::button_label(lang, button)),
                )
                .child(control),
        );
        rows.push(slot.into_any_element());
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scroll_extent_is_positive_and_the_last_section_wins_at_the_end() {
        // GPUI's `ScrollHandle::max_offset()` is a positive extent while the
        // live offset is <= 0. The old check compared it against a negative
        // bound and never fired, so About could not light up at the bottom.
        assert_eq!(section_for_scroll(3, -1500.0, 1500.0), 4);
        assert_eq!(section_for_scroll(3, -1498.2, 1500.0), 4);
        assert_eq!(section_for_scroll(3, -1400.0, 1500.0), 3);

        // Mid-page: the first section touching the top wins.
        assert_eq!(section_for_scroll(0, 0.0, 1500.0), 0);
        assert_eq!(section_for_scroll(1, -120.0, 1500.0), 1);
        assert_eq!(section_for_scroll(2, -700.0, 1500.0), 2);
        assert_eq!(section_for_scroll(4, -1500.0, 1500.0), 4);

        // No overflow: the page sits at the top and never jumps to About.
        assert_eq!(section_for_scroll(0, 0.0, 0.0), 0);
        assert_eq!(section_for_scroll(0, 0.0, 0.3), 0);

        // Defensive: bogus values from an unlaid-out handle stay in range.
        assert_eq!(section_for_scroll(99, 0.0, 0.0), 4);
        assert_eq!(section_for_scroll(1, f32::NAN, f32::NAN), 1);
        assert_eq!(section_for_scroll(1, -50.0, f32::NAN), 1);
        assert_eq!(section_for_scroll(1, -50.0, f32::INFINITY), 1);
    }

    #[test]
    fn scroll_target_matches_the_clamped_jump() {
        assert_eq!(scroll_target_y(100.0, 92.0, 800.0), 0.0);
        assert_eq!(scroll_target_y(100.0, 300.0, 800.0), -200.0);
        // The short last section cannot reach the top: clamp to the end.
        assert_eq!(scroll_target_y(100.0, 5000.0, 1200.0), -1200.0);
        // No scroll range, negative/NaN extents and NaN positions are safe.
        assert_eq!(scroll_target_y(100.0, 300.0, 0.0), 0.0);
        assert_eq!(scroll_target_y(100.0, 300.0, -50.0), 0.0);
        assert_eq!(scroll_target_y(100.0, 300.0, f32::NAN), 0.0);
        assert_eq!(scroll_target_y(f32::NAN, 300.0, 500.0), 0.0);
        assert_eq!(scroll_target_y(100.0, f32::NAN, 500.0), 0.0);
    }

    #[test]
    fn pending_jump_survives_only_while_its_target_is_unchanged() {
        let jump = Some(SectionJump {
            index: 2,
            target_y: -500.0,
        });
        assert_eq!(validate_section_jump(jump, |_| Some(-500.0)), jump);
        // Sub-pixel layout rounding still counts as the same target.
        assert_eq!(validate_section_jump(jump, |_| Some(-500.8)), jump);
        // A resize or content change moves the target: fall back to scroll.
        assert_eq!(validate_section_jump(jump, |_| Some(-450.0)), None);
        assert_eq!(validate_section_jump(jump, |_| Some(-700.0)), None);
        assert_eq!(validate_section_jump(jump, |_| None), None);
        assert_eq!(validate_section_jump(None, |_| Some(0.0)), None);
        // Out-of-range indices are never trusted.
        let bad = Some(SectionJump {
            index: SECTION_COUNT,
            target_y: 0.0,
        });
        assert_eq!(validate_section_jump(bad, |_| Some(0.0)), None);
    }

    #[test]
    fn volume_geometry_is_finite_at_endpoints_and_for_nan() {
        let zero = volume_geometry(0.0, 104.0);
        assert_eq!((zero.fill_w, zero.knob_left, zero.percent), (0.0, 0.5, 0));

        let full = volume_geometry(1.0, 104.0);
        assert_eq!(full.fill_w, 90.0);
        assert_eq!(full.knob_left, 90.5);
        assert_eq!(full.percent, 100);
        assert!(
            full.knob_left + VOLUME_KNOB <= 104.0,
            "knob stays in the hit box"
        );

        let mid = volume_geometry(0.8, 104.0);
        assert_eq!(mid.fill_w, 72.0);
        assert_eq!(mid.knob_left, 72.5);
        assert_eq!(mid.percent, 80);
        // Fill and knob centre agree for every finite value.
        for step in 0..=20 {
            let fraction = step as f32 / 20.0;
            let geometry = volume_geometry(fraction, 104.0);
            let centre = geometry.knob_left + VOLUME_KNOB / 2.0;
            assert!((centre - (VOLUME_TRACK_INSET + geometry.fill_w)).abs() < 1e-4);
            assert_eq!(geometry.percent, step * 5);
            assert!(geometry.fill_w.is_finite() && geometry.knob_left.is_finite());
        }
        // NaN, infinities and out-of-range values fold into the rail.
        for (volume, expected) in [
            (f32::NAN, zero),
            (f32::INFINITY, full),
            (f32::NEG_INFINITY, zero),
            (-2.0, zero),
            (3.0, full),
        ] {
            let geometry = volume_geometry(volume, 104.0);
            assert_eq!(geometry, expected, "volume {volume}");
            assert!(geometry.fill_w.is_finite());
            assert!(geometry.knob_left.is_finite());
        }
        // A degenerate track width still yields finite geometry.
        let tiny = volume_geometry(0.5, 2.0);
        assert_eq!(tiny.fill_w, 0.0);
        assert!(tiny.knob_left.is_finite());
    }

    #[test]
    fn pointer_fraction_matches_the_knob_rail_and_quantises_to_steps() {
        // Track at x = 100..204: the rail runs from 107 to 197.
        assert_eq!(volume_fraction_at(107.0, 100.0, 104.0), 0.0);
        assert_eq!(volume_fraction_at(152.0, 100.0, 104.0), 0.5);
        assert_eq!(volume_fraction_at(197.0, 100.0, 104.0), 1.0);
        assert_eq!(volume_fraction_at(100.0, 100.0, 104.0), 0.0);
        assert_eq!(volume_fraction_at(107.5 - 6.5, 100.0, 104.0), 0.0);
        assert_eq!(volume_fraction_at(500.0, 100.0, 104.0), 1.0);
        assert_eq!(volume_fraction_at(f32::NAN, 100.0, 104.0), 0.0);
        assert_eq!(volume_fraction_at(150.0, f32::NAN, 104.0), 0.0);
        assert_eq!(volume_fraction_at(150.0, 100.0, 2.0), 0.0);

        // Clicking the centre of a knob reproduces that knob's volume step.
        for step in 0..=20 {
            let fraction = step as f32 / 20.0;
            let geometry = volume_geometry(fraction, 150.0);
            let pointer = 100.0 + geometry.knob_left + VOLUME_KNOB / 2.0;
            let hit = quantize_volume(volume_fraction_at(pointer, 100.0, 150.0));
            assert!((hit - fraction).abs() < 1e-4, "step {step}: hit {hit}");
        }
        assert_eq!(quantize_volume(0.83), 0.85);
        assert_eq!(quantize_volume(0.82), 0.8);
        assert_eq!(quantize_volume(-1.0), 0.0);
        assert_eq!(quantize_volume(2.0), 1.0);
        assert_eq!(quantize_volume(f32::NAN), 0.0);
    }

    #[test]
    fn every_translated_heading_fits_the_editorial_column() {
        for language in Language::ALL {
            let lang = language.resolve();
            let text = lang.t("Settings");
            let serif = i18n::lang_uses_serif(lang);
            for side_w in [SIDE_W_NARROW, SIDE_W_WIDE] {
                let size = heading_font_size(text, side_w, serif);
                assert!((16.0..=60.0).contains(&size), "{text}: {size}");
                let width = heading_em_width(text, serif) * size;
                assert!(
                    width <= side_w + 0.05,
                    "{text} at {size}px is ~{width:.1}px wide in a {side_w}px column"
                );
            }
        }
        // English keeps the 60 px serif masthead at both supported widths.
        assert_eq!(heading_font_size("Settings", SIDE_W_NARROW, true), 60.0);
        assert_eq!(heading_font_size("Settings", SIDE_W_WIDE, true), 60.0);
        // The long German, Italian and Portuguese labels really do shrink at
        // 1040 px, while the two-glyph CJK headings keep the full 46 px size.
        assert!(heading_font_size("Einstellungen", SIDE_W_NARROW, true) < 40.0);
        assert!(heading_font_size("Impostazioni", SIDE_W_NARROW, true) < 46.0);
        assert!(heading_font_size("Configurações", SIDE_W_NARROW, true) < 46.0);
        assert!(heading_font_size("Настройки", SIDE_W_NARROW, false) < 46.0);
        assert_eq!(heading_font_size("设置", SIDE_W_NARROW, false), 46.0);
        assert_eq!(heading_font_size("設定", SIDE_W_NARROW, false), 46.0);
    }

    #[test]
    fn language_popover_geometry_fits_the_larger_type_and_two_columns() {
        let (trigger_h, option_h, option_w, popover_w, segment_h) = std::hint::black_box((
            LANG_TRIGGER_H,
            LANG_OPTION_H,
            LANG_OPTION_W,
            LANG_POPOVER_W,
            crate::components::SEGMENT_HEIGHT,
        ));
        assert_eq!(trigger_h, 40.0);
        assert_eq!(option_h, 40.0);
        // Two option columns + 4 px gutter + 2 x 6 px panel padding.
        assert!(
            2.0 * option_w + 4.0 + 2.0 * 6.0 <= popover_w,
            "two {option_w} px options no longer fit in the {popover_w} px popover"
        );
        // The trigger and the segmented controls share a 40 px control height.
        assert_eq!(trigger_h, segment_h + 8.0);
    }

    #[test]
    fn fast_forward_pills_leave_room_for_the_row_copy() {
        let count = FAST_FORWARD_SPEEDS.len() as f32;
        for panel_w in [428.0, 480.0, 636.0, 700.0, 896.0] {
            let seg_w = fast_forward_segment_width(panel_w);
            assert!((28.0..=40.0).contains(&seg_w), "{panel_w}: {seg_w}");
            let control_w = count * seg_w + 8.0;
            let copy_w = panel_w - 24.0 - control_w;
            assert!(
                copy_w >= 140.0 - 1e-3,
                "{panel_w}: nine pills leave only {copy_w:.1}px for copy"
            );
        }
        // At the supported minimum the pills keep their full size.
        assert_eq!(fast_forward_segment_width(636.0), 40.0);
        assert_eq!(fast_forward_segment_width(896.0), 40.0);
    }
}
