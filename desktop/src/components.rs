// SPDX-License-Identifier: MPL-2.0
//! Small display primitives shared across views.

use gpui::{
    Div, FontWeight, IntoElement, ParentElement, SharedString, Styled, div, px, relative, rgb,
};

use crate::library::Platform;
use crate::theme::{FONT_MONO, FONT_SANS, Theme};

pub fn platform_badge(theme: &Theme, platform: Platform) -> impl IntoElement {
    let (fg, bg) = theme.platform_tint(platform);
    div()
        .flex()
        .items_center()
        .justify_center()
        .h(px(20.0))
        .px(px(7.0))
        .rounded(px(6.0))
        .bg(bg)
        .text_color(fg)
        .font_family(FONT_MONO)
        .font_weight(FontWeight::SEMIBOLD)
        .text_size(px(10.0))
        .child(platform.short())
}

pub fn status_dot(color: impl Into<gpui::Hsla>, size: f32) -> Div {
    let color: gpui::Hsla = color.into();
    div().size(px(size)).rounded_full().bg(color).flex_none()
}

pub fn keycap(theme: &Theme, label: impl Into<SharedString>) -> impl IntoElement {
    div()
        .flex()
        .items_center()
        .justify_center()
        .h(px(22.0))
        .min_w(px(22.0))
        .px(px(6.0))
        .rounded(px(6.0))
        .bg(rgb(theme.surface))
        .border_1()
        .border_color(rgb(theme.border))
        .text_color(rgb(theme.text_muted))
        .font_family(FONT_MONO)
        .text_size(px(10.5))
        .line_height(relative(1.0))
        .child(label.into())
}

pub fn section_label(theme: &Theme, label: &'static str) -> impl IntoElement {
    div()
        .text_size(px(10.5))
        .font_family(FONT_SANS)
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(rgb(theme.text_faint))
        .child(label)
}
