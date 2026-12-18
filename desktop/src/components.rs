// SPDX-License-Identifier: MPL-2.0
//! Small display primitives shared across views.

use gpui::{
    Div, FontWeight, IntoElement, ParentElement, SharedString, Styled, div, px, relative, rgb,
};

use crate::icons::{self, icon_c};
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

pub fn chip(_theme: &Theme, fg: u32, bg: u32, label: impl Into<SharedString>) -> impl IntoElement {
    div()
        .flex()
        .items_center()
        .gap(px(5.0))
        .h(px(22.0))
        .px(px(8.0))
        .rounded_full()
        .bg(rgb(bg))
        .text_color(rgb(fg))
        .font_family(FONT_SANS)
        .font_weight(FontWeight::MEDIUM)
        .text_size(px(10.5))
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

pub fn icon_text(
    _theme: &Theme,
    path: &'static str,
    label: impl Into<SharedString>,
    size: f32,
    color: u32,
) -> impl IntoElement {
    div()
        .flex()
        .items_center()
        .gap(px(6.0))
        .text_color(rgb(color))
        .child(icon_c(path, size, rgb(color)))
        .child(
            div()
                .text_size(px(12.0))
                .font_family(FONT_SANS)
                .child(label.into()),
        )
}

pub fn divider(theme: &Theme) -> Div {
    div().w_full().h(px(1.0)).bg(rgb(theme.border)).flex_none()
}

pub fn spacer() -> Div {
    div().flex_1()
}

pub fn platform_icon(theme: &Theme, platform: Platform, size: f32) -> impl IntoElement {
    let (fg, bg) = theme.platform_tint(platform);
    div()
        .flex()
        .items_center()
        .justify_center()
        .size(px(size))
        .rounded(px(size * 0.28))
        .bg(bg)
        .text_color(fg)
        .child(icon_c(
            if platform == Platform::Gba {
                icons::GAMEPAD
            } else {
                icons::SPARKLES
            },
            size * 0.48,
            fg,
        ))
}
