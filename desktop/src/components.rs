// SPDX-License-Identifier: MPL-2.0
//! Small display primitives and animated controls shared across views.

use std::cell::RefCell;
use std::collections::HashMap;
use std::time::Duration;

use gpui::prelude::*;
use gpui::{
    Animation, AnimationExt as _, App, Bounds, BoxShadow, ClickEvent, Div, ElementId, FontWeight,
    Hsla, IntoElement, ParentElement, Pixels, Rgba, SharedString, Stateful, Styled, Window, canvas,
    div, ease_in_out, px, relative, rgb, rgba, svg,
};

use crate::icons::icon_c;
use crate::theme::{FONT_MONO, FONT_SANS, Theme, type_scale};

pub fn status_dot(color: impl Into<gpui::Hsla>, size: f32) -> Div {
    let color: gpui::Hsla = color.into();
    div().size(px(size)).rounded_full().bg(color).flex_none()
}

/// A keyboard key hint. Sized for comfortable reading (13.5 px mono, 30 px tall)
/// rather than the old 10.5 px / 22 px capsule.
pub fn keycap(theme: &Theme, label: impl Into<SharedString>) -> impl IntoElement {
    div()
        .flex()
        .items_center()
        .justify_center()
        .h(px(30.0))
        .min_w(px(30.0))
        .px(px(9.0))
        .rounded(px(7.0))
        .bg(rgb(theme.surface))
        .border_1()
        .border_color(rgb(theme.border))
        .text_color(rgb(theme.text_muted))
        .font_family(FONT_MONO)
        .font_weight(FontWeight::MEDIUM)
        .text_size(px(type_scale::DETAIL))
        .line_height(relative(1.0))
        .child(label.into())
}

// ---------------------------------------------------------------------------
// Motion: state-keyed animation with a from → to memory
// ---------------------------------------------------------------------------

/// GPUI resets an element's animation state whenever its `ElementId` changes.
/// A state change therefore needs a new key so the motion restarts, while a
/// plain re-render (or a remount caused by the page-level fade when the theme or
/// language changes) must *not* replay the motion. [`track_motion`] remembers
/// the last rendered value per control and hands back a transition: `seq` only
/// advances when the value really changed, and `from == to` while at rest so a
/// fresh/remounted animation is visually static on its first frame.
#[derive(Clone, Debug, PartialEq, Eq)]
struct MotionMemo {
    value: usize,
    seq: u64,
    /// Cached `motion-{seq}` animation suffix. Rebuilt only when `seq` changes
    /// instead of formatting + allocating a fresh String on every frame.
    key: SharedString,
}

/// A remembered transition for one animated control.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct MotionTrack {
    /// Value the control was showing before the change (== `to` at rest).
    pub from: usize,
    /// Value the control is heading to.
    pub to: usize,
    /// Bumped on every real change; part of the animation's `ElementId`.
    pub seq: u64,
    /// Cached `motion-{seq}` suffix, shared by every render at rest.
    key: SharedString,
}

fn motion_key(seq: u64) -> SharedString {
    SharedString::from(format!("motion-{seq}"))
}

impl MotionTrack {
    /// Position along the transition at eased progress `t` (0..=1).
    pub fn at(&self, t: f32) -> f32 {
        let t = t.clamp(0.0, 1.0);
        self.from as f32 + (self.to as f32 - self.from as f32) * t
    }

    /// Animation `ElementId` keyed by control id + transition sequence. The
    /// control's interactive id stays untouched and stable.
    pub fn key(&self, id: &ElementId) -> ElementId {
        (id.clone(), self.key.clone()).into()
    }
}

thread_local! {
    static MOTION_MEMO: RefCell<HashMap<ElementId, MotionMemo>> = RefCell::new(HashMap::new());
}

/// Record `value` for the control `id` and return the transition to animate.
pub(crate) fn track_motion(id: &ElementId, value: usize) -> MotionTrack {
    MOTION_MEMO.with(|memo| {
        let mut memo = memo.borrow_mut();
        match memo.get_mut(id) {
            Some(entry) if entry.value != value => {
                let from = entry.value;
                entry.value = value;
                entry.seq = entry.seq.wrapping_add(1);
                entry.key = motion_key(entry.seq);
                MotionTrack {
                    from,
                    to: value,
                    seq: entry.seq,
                    key: entry.key.clone(),
                }
            }
            Some(entry) => MotionTrack {
                from: value,
                to: value,
                seq: entry.seq,
                key: entry.key.clone(),
            },
            None => {
                let key = motion_key(0);
                memo.insert(
                    id.clone(),
                    MotionMemo {
                        value,
                        seq: 0,
                        key: key.clone(),
                    },
                );
                MotionTrack {
                    from: value,
                    to: value,
                    seq: 0,
                    key,
                }
            }
        }
    })
}

/// A static icon that crossfades to `hover` while `group` is hovered.
///
/// GPUI SVGs take an explicit `text_color` and do not inherit a parent's
/// `hover(...text_color(...))` style, so a hover state that only recolors the
/// container leaves the glyph muted. A stacked overlay keeps the base glyph
/// visible at rest and swaps to the hover tint without per-frame state.
pub fn hover_icon(
    group: &'static str,
    path: &'static str,
    size: f32,
    base: impl Into<Hsla>,
    hover: impl Into<Hsla>,
) -> Div {
    let base: Hsla = base.into();
    let hover: Hsla = hover.into();
    div()
        .relative()
        .flex()
        .items_center()
        .justify_center()
        .size(px(size))
        .flex_none()
        .child(icon_c(path, size, base))
        .child(
            div()
                .absolute()
                .inset_0()
                .flex()
                .items_center()
                .justify_center()
                .opacity(0.0)
                .group_hover(group, move |style| style.opacity(1.0))
                .child(icon_c(path, size, hover)),
        )
}

/// Linear interpolation between two opaque RGB colors, clamped to 0..=1.
/// Used to crossfade toggle tracks/thumbs and the segmented pill edges.
pub(crate) fn mix_rgb(from: u32, to: u32, t: f32) -> Rgba {
    let t = t.clamp(0.0, 1.0);
    let a = rgb(from);
    let b = rgb(to);
    let mix = |x: f32, y: f32| x + (y - x) * t;
    Rgba {
        r: mix(a.r, b.r),
        g: mix(a.g, b.g),
        b: mix(a.b, b.b),
        a: mix(a.a, b.a),
    }
}

// ---------------------------------------------------------------------------
// Animated toggle
// ---------------------------------------------------------------------------

/// Track width; radius is always full so the control is 50×32 with its hover halo.
pub const TOGGLE_WIDTH: f32 = 44.0;
/// Track height.
pub const TOGGLE_HEIGHT: f32 = 26.0;
/// Extra transparent hit-area padding around the track.
const TOGGLE_RING: f32 = 3.0;
/// Track border width.
const TOGGLE_BORDER: f32 = 1.0;
/// Thumb inset measured from the inside of the track border.
const TOGGLE_INSET: f32 = 2.0;
/// Thumb diameter.
const TOGGLE_THUMB: f32 = 20.0;
/// Horizontal travel of the thumb: 44 − 2·1 border − 2·2 inset − 20 thumb = 18 px.
const TOGGLE_TRAVEL: f32 = TOGGLE_WIDTH - 2.0 * TOGGLE_BORDER - 2.0 * TOGGLE_INSET - TOGGLE_THUMB;

/// Thumb left edge (relative to the track's padding box, inside its 1 px border)
/// for a given progress: 0 = off, 1 = on.
pub(crate) fn toggle_thumb_offset(progress: f32) -> f32 {
    TOGGLE_INSET + TOGGLE_TRAVEL * progress.clamp(0.0, 1.0)
}

/// A 44×26 toggle with a 20 px thumb (18 px travel) that slides on a 180 ms
/// `ease_in_out` while the track, border and thumb colors crossfade over the
/// same window. The element carrying the click handler keeps the caller's
/// stable id; only the inner visual is keyed by the transition sequence.
pub fn animated_toggle(id: impl Into<ElementId>, on: bool, theme: &Theme) -> Stateful<Div> {
    let id: ElementId = id.into();
    let track = track_motion(&id, usize::from(on));
    let anim_id = track.key(&id);

    let theme = *theme;
    let off_track = theme.surface_active;
    let on_track = theme.accent;
    let off_border = theme.border_strong;
    let on_border = theme.accent;
    let off_thumb = theme.text_muted;
    let on_thumb = theme.accent_text;
    let hover_halo = theme.surface_hover;
    let active_halo = theme.surface_active;
    let thumb_shadow = || {
        vec![BoxShadow::new(px(0.0), px(1.0), Hsla::from(rgba(0x00000033))).blur_radius(px(2.0))]
    };

    let body = div()
        .relative()
        .flex()
        .items_center()
        .flex_none()
        .w(px(TOGGLE_WIDTH))
        .h(px(TOGGLE_HEIGHT))
        .rounded_full()
        .border_1()
        .border_color(rgb(off_border))
        .bg(rgb(off_track))
        .with_animation(
            anim_id,
            Animation::new(Duration::from_millis(180)).with_easing(ease_in_out),
            move |el, t| {
                let p = track.at(t);
                el.bg(mix_rgb(off_track, on_track, p))
                    .border_color(mix_rgb(off_border, on_border, p))
                    .child(
                        div()
                            .absolute()
                            .top(px(TOGGLE_INSET))
                            .left(px(toggle_thumb_offset(p)))
                            .size(px(TOGGLE_THUMB))
                            .rounded_full()
                            .bg(mix_rgb(off_thumb, on_thumb, p))
                            .shadow(thumb_shadow()),
                    )
            },
        );

    div()
        .id(id)
        .flex()
        .items_center()
        .justify_center()
        .flex_none()
        .p(px(TOGGLE_RING))
        .rounded_full()
        .cursor_pointer()
        .hover(move |style| style.bg(rgb(hover_halo)))
        .active(move |style| style.bg(rgb(active_halo)))
        .child(body)
}

// ---------------------------------------------------------------------------
// Animated segmented control
// ---------------------------------------------------------------------------

/// Click callback stored by a [`Segment`].
type SegmentClick = Box<dyn Fn(&ClickEvent, &mut Window, &mut App) + 'static>;

/// One option of an [`animated_segments`] control.
pub struct Segment {
    id: ElementId,
    label: SharedString,
    icon: Option<&'static str>,
    on_click: SegmentClick,
}

impl Segment {
    pub fn new(
        id: impl Into<ElementId>,
        label: impl Into<SharedString>,
        on_click: impl Fn(&ClickEvent, &mut Window, &mut App) + 'static,
    ) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            icon: None,
            on_click: Box::new(on_click),
        }
    }

    /// Optional leading Lucide icon path, tinted with the segment's text color.
    pub fn icon(mut self, path: &'static str) -> Self {
        self.icon = Some(path);
        self
    }
}

/// Height of one segment pill; the container adds 3 px padding and a 1 px border.
pub const SEGMENT_HEIGHT: f32 = 32.0;

/// An equal-width segmented control whose active pill slides between options on
/// a 200 ms `ease_in_out`, while the labels switch weight and color in place
/// (both old and new labels stay high-contrast against the moving pill).
///
/// `seg_w` is the width of one segment; the container is `n·seg_w + 8` wide and
/// 40 px tall. Each option keeps its own stable interactive id, and the sliding
/// pill's animation id is derived from the control id + transition sequence, so
/// it restarts on every selection change but stays at rest on remount.
pub fn animated_segments(
    id: impl Into<ElementId>,
    segments: Vec<Segment>,
    active: usize,
    seg_w: f32,
    theme: &Theme,
) -> impl IntoElement {
    let id: ElementId = id.into();
    let count = segments.len().max(1);
    let active = active.min(count - 1);
    let track = track_motion(&id, active);
    let anim_id = track.key(&id);
    let theme = *theme;

    let pad = 3.0;
    let seg_h = SEGMENT_HEIGHT;
    let total_w = count as f32 * seg_w + 2.0 * pad + 2.0;

    let pill_bg = theme.surface_active;
    let pill_border = theme.border_strong;
    let pill_shadow =
        vec![BoxShadow::new(px(0.0), px(1.0), Hsla::from(rgba(0x00000026))).blur_radius(px(3.0))];
    let pill = div()
        .absolute()
        .top(px(pad))
        .left(px(pad + track.from as f32 * seg_w))
        .w(px(seg_w))
        .h(px(seg_h))
        .rounded(px(9.0))
        .bg(rgb(pill_bg))
        .border_1()
        .border_color(rgb(pill_border))
        .shadow(pill_shadow)
        .with_animation(
            anim_id,
            Animation::new(Duration::from_millis(200)).with_easing(ease_in_out),
            move |el, t| el.left(px(pad + track.at(t) * seg_w)),
        );

    let hover_bg = theme.surface_hover;
    let text = theme.text;
    let muted = theme.text_muted;

    let mut row = div()
        .relative()
        .flex()
        .items_center()
        .flex_none()
        .w(px(total_w))
        .h(px(seg_h + 2.0 * pad + 2.0))
        .p(px(pad))
        .rounded(px(12.0))
        .bg(rgb(theme.bg))
        .border_1()
        .border_color(rgb(theme.border))
        .child(pill);

    for (index, segment) in segments.into_iter().enumerate() {
        let Segment {
            id: item_id,
            label,
            icon,
            on_click,
        } = segment;
        let is_active = index == active;
        let fg = if is_active { text } else { muted };
        let mut item = div()
            .id(item_id)
            .flex()
            .items_center()
            .justify_center()
            .gap(px(6.0))
            .flex_none()
            .w(px(seg_w))
            .h(px(seg_h))
            .rounded(px(9.0))
            .cursor_pointer()
            .text_size(px(type_scale::BODY))
            .line_height(relative(1.0))
            .font_family(FONT_SANS)
            .font_weight(if is_active {
                FontWeight::SEMIBOLD
            } else {
                FontWeight::MEDIUM
            })
            .text_color(rgb(fg))
            .on_click(move |ev, window, cx| on_click(ev, window, cx));
        if let Some(path) = icon {
            item = item.child(
                svg()
                    .path(path)
                    .size(px(14.0))
                    .flex_none()
                    .text_color(rgb(fg)),
            );
        }
        item = item.child(label);
        if !is_active {
            item = item.hover(move |style| style.bg(rgb(hover_bg)).text_color(rgb(text)));
        }
        row = row.child(item);
    }

    row
}

// ---------------------------------------------------------------------------
// Anchor probe for floating overlays
// ---------------------------------------------------------------------------

thread_local! {
    static ANCHOR_BOUNDS: RefCell<HashMap<ElementId, Bounds<Pixels>>> = RefCell::new(HashMap::new());
}

/// A zero-paint, absolutely positioned probe that records the window-space
/// bounds of the element it overlays on every prepaint. Put it inside a
/// `relative()` wrapper around a trigger and read the previous frame's bounds
/// with [`anchor_bounds`] to attach a floating layer to that trigger.
///
/// The trigger does not move when the popover opens (the popover is deferred /
/// out of flow), so the previous frame's bounds are the current ones.
pub fn anchor_probe(id: impl Into<ElementId>) -> impl IntoElement {
    let id: ElementId = id.into();
    canvas(
        move |bounds: Bounds<Pixels>, _window: &mut Window, _cx: &mut App| {
            ANCHOR_BOUNDS.with(|anchors| {
                anchors.borrow_mut().insert(id.clone(), bounds);
            });
        },
        |_bounds: Bounds<Pixels>, _: (), _window: &mut Window, _cx: &mut App| {},
    )
    .absolute()
    .top(px(0.0))
    .left(px(0.0))
    .size_full()
}

/// Last window-space bounds recorded by [`anchor_probe`] for `id`.
pub fn anchor_bounds(id: &ElementId) -> Option<Bounds<Pixels>> {
    ANCHOR_BOUNDS.with(|anchors| anchors.borrow().get(id).copied())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mix_rgb_interpolates_endpoints_and_midpoint() {
        let start = mix_rgb(0x000000, 0xFFFFFF, 0.0);
        assert_eq!((start.r, start.g, start.b), (0.0, 0.0, 0.0));
        let end = mix_rgb(0x000000, 0xFFFFFF, 1.0);
        assert!((end.r - 1.0).abs() < 1e-6 && (end.g - 1.0).abs() < 1e-6);
        let mid = mix_rgb(0x000000, 0xFFFFFF, 0.5);
        assert!((mid.r - 0.5).abs() < 1e-6 && (mid.g - 0.5).abs() < 1e-6);
        // Out-of-range progress is clamped rather than over-brightening.
        let clamped = mix_rgb(0x000000, 0xFFFFFF, 4.0);
        assert_eq!((clamped.r, clamped.g, clamped.b), (1.0, 1.0, 1.0));
    }

    #[test]
    fn toggle_thumb_rests_3px_inside_the_track_and_travels_18px() {
        let off = toggle_thumb_offset(0.0);
        let on = toggle_thumb_offset(1.0);
        // Offsets are relative to the padding box (1 px inside the track border).
        assert!((off - 2.0).abs() < 1e-6);
        assert!((on - 20.0).abs() < 1e-6);
        assert!((on - off - 18.0).abs() < 1e-6, "thumb travels 18 px");
        // Off: 1 px border + 2 px inset puts the thumb 3 px inside the left edge.
        assert!((1.0 + off - 3.0).abs() < 1e-6);
        // On: border + offset + thumb + 3 px gap on the right fills the 44 px track.
        assert!((1.0 + on + TOGGLE_THUMB + 3.0 - TOGGLE_WIDTH).abs() < 1e-6);
        assert!((TOGGLE_WIDTH - (1.0 + off + TOGGLE_THUMB) - 3.0 - 18.0).abs() < 1e-6);
        assert!((TOGGLE_TRAVEL - 18.0).abs() < 1e-6);
        assert_eq!(toggle_thumb_offset(-3.0), off);
        assert_eq!(toggle_thumb_offset(9.0), on);
    }

    #[test]
    fn motion_starts_at_rest_and_only_tracks_real_changes() {
        let id = ElementId::from("test-motion-rest");
        let first = track_motion(&id, 1);
        assert_eq!((first.from, first.to, first.seq), (1, 1, 0));
        assert_eq!(first.at(0.0), 1.0);
        assert_eq!(first.at(1.0), 1.0);

        let changed = track_motion(&id, 0);
        assert_eq!((changed.from, changed.to, changed.seq), (1, 0, 1));
        assert_ne!(changed.from, changed.to);
        assert_eq!(changed.at(0.0), 1.0);
        assert_eq!(changed.at(1.0), 0.0);
        assert!((changed.at(0.25) - 0.75).abs() < 1e-6);

        // A re-render (or remount) with the same value must be visually static.
        let steady = track_motion(&id, 0);
        assert_eq!((steady.from, steady.to, steady.seq), (0, 0, 1));
        assert_eq!(steady.from, steady.to);
    }

    #[test]
    fn motion_key_changes_on_every_state_change_and_never_on_remount() {
        let id = ElementId::from("test-motion-key");
        let a = track_motion(&id, 0);
        let a_again = track_motion(&id, 0);
        assert_eq!(a.key(&id), a_again.key(&id), "remount keeps the same key");
        assert_eq!(a_again.from, a_again.to);

        let b = track_motion(&id, 3);
        assert_ne!(a.key(&id), b.key(&id), "a real change rekeys the animation");
        let b_again = track_motion(&id, 3);
        assert_eq!(b.key(&id), b_again.key(&id));
        assert_eq!(b_again.from, 3);

        // Returning to a previous value must still restart (fresh seq key),
        // otherwise GPUI would keep the finished state of the old key.
        let c = track_motion(&id, 0);
        assert_ne!(a.key(&id), c.key(&id));
        assert_ne!(b.key(&id), c.key(&id));
        assert_eq!((c.from, c.to), (3, 0));
        assert_eq!(c.at(0.0), 3.0);
        assert_eq!(c.at(1.0), 0.0);
    }

    #[test]
    fn motion_is_tracked_independently_per_control() {
        let toggle = ElementId::from("test-motion-toggle");
        let segments = ElementId::from("test-motion-segments");
        let a = track_motion(&toggle, 0);
        let b = track_motion(&segments, 2);
        assert_eq!((b.from, b.to), (2, 2));
        let b_next = track_motion(&segments, 1);
        assert_eq!((b_next.from, b_next.to), (2, 1));
        assert_ne!(a.key(&toggle), b.key(&segments));
        let a_next = track_motion(&toggle, 1);
        assert_eq!((a_next.from, a_next.to), (0, 1));
        // A change on one control never moves the other.
        let b_again = track_motion(&segments, 1);
        assert_eq!((b_again.from, b_again.to), (1, 1));
    }

    #[test]
    fn motion_tracks_multiple_quick_changes() {
        let id = ElementId::from("test-motion-rapid");
        let a = track_motion(&id, 0);
        let b = track_motion(&id, 2);
        let c = track_motion(&id, 1);
        let d = track_motion(&id, 3);
        assert_eq!((b.from, b.to, b.seq), (0, 2, 1));
        assert_eq!((c.from, c.to, c.seq), (2, 1, 2));
        assert_eq!((d.from, d.to, d.seq), (1, 3, 3));
        assert!(a.seq < b.seq && b.seq < c.seq && c.seq < d.seq);
    }

    #[test]
    fn motion_animation_key_matches_the_legacy_format_and_is_cached() {
        let id = ElementId::from("test-motion-key-format");
        let first = track_motion(&id, 0);
        let legacy_first: ElementId = (id.clone(), SharedString::from("motion-0")).into();
        assert_eq!(first.key(&id), legacy_first);
        // Reading the key twice returns the same cached suffix (no format!).
        assert_eq!(first.key.clone(), track_motion(&id, 0).key);
        let changed = track_motion(&id, 1);
        let legacy_changed: ElementId = (id.clone(), SharedString::from("motion-1")).into();
        assert_eq!(changed.key(&id), legacy_changed);
        assert_eq!(changed.key, SharedString::from("motion-1"));
        // A rest render keeps the last real transition's key.
        let steady = track_motion(&id, 1);
        assert_eq!(steady.key, changed.key);
        assert_eq!(steady.key(&id), legacy_changed);
    }
}
