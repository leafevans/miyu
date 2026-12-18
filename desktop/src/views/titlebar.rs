// SPDX-License-Identifier: MPL-2.0
//! Custom titlebar with brand, theme toggle and window controls.

use gpui::prelude::*;
use gpui::{
    ClickEvent, Context, FontWeight, IntoElement, ParentElement, Styled, Window, WindowControlArea,
    div, px, rgb,
};

use super::icon_button;
use crate::app::{AppView, SIDEBAR_WIDTH, TITLEBAR_HEIGHT};
use crate::icons::{self, icon_c};
use crate::theme::{FONT_MONO, FONT_SANS};

impl AppView {
    pub(crate) fn render_titlebar(
        &mut self,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let theme_icon = if theme.dark { icons::SUN } else { icons::MOON };
        let desktop_label = self.lang.t("DESKTOP");
        let brand = div()
            .flex()
            .items_center()
            .gap(px(9.0))
            .w(px(SIDEBAR_WIDTH))
            .h_full()
            .px(px(17.0))
            .flex_none()
            .window_control_area(WindowControlArea::Drag)
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(23.0))
                    .flex_none()
                    .rounded(px(7.0))
                    .bg(rgb(theme.accent_soft))
                    .border_1()
                    .border_color(rgb(theme.accent).opacity(0.22))
                    .child(icon_c(icons::LOGO, 14.0, rgb(theme.accent))),
            )
            .child(
                div()
                    .text_size(px(14.5))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::BOLD)
                    .text_color(rgb(theme.text))
                    .child("Miyu"),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .h(px(20.0))
                    .px(px(6.0))
                    .rounded(px(6.0))
                    .bg(rgb(theme.surface))
                    .border_1()
                    .border_color(rgb(theme.border))
                    .text_color(rgb(theme.text_muted))
                    .font_family(FONT_MONO)
                    .text_size(px(12.0))
                    .child(desktop_label),
            );

        // Window controls: 30px hit targets with a quiet neutral hover; the close
        // button carries the only red hint (coral X, soft danger bed on hover).
        let control_button =
            |id: &'static str, path: &'static str, area: WindowControlArea, danger: bool| {
                let hover_bg = if danger {
                    theme.danger_soft
                } else {
                    theme.surface_hover
                };
                let icon_color = if danger {
                    theme.danger
                } else {
                    theme.text_muted
                };
                div()
                    .id(id)
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(30.0))
                    .flex_none()
                    .rounded(px(8.0))
                    .cursor_pointer()
                    .hover(move |style| style.bg(rgb(hover_bg)))
                    .active(|style| style.opacity(0.75))
                    .window_control_area(area)
                    .child(icon_c(path, 16.0, rgb(icon_color)))
            };

        // Native non-client hit testing handles dragging, double-click maximize and snap layouts.
        let controls = div()
            .flex()
            .items_center()
            .gap(px(2.0))
            .pr(px(10.0))
            .child(
                icon_button("theme-toggle", theme_icon, 30.0, &theme)
                    .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_theme(cx))),
            )
            .child(
                div()
                    .w(px(1.0))
                    .h(px(16.0))
                    .mx(px(6.0))
                    .bg(rgb(theme.border))
                    .flex_none(),
            )
            .child(control_button(
                "win-min",
                icons::MINUS,
                WindowControlArea::Min,
                false,
            ))
            .child(control_button(
                "win-max",
                icons::MAXIMIZE,
                WindowControlArea::Max,
                false,
            ))
            .child(control_button(
                "win-close",
                icons::X,
                WindowControlArea::Close,
                true,
            ));

        div()
            .flex()
            .flex_row()
            .items_center()
            .h(px(TITLEBAR_HEIGHT))
            .w_full()
            .flex_none()
            .bg(rgb(theme.sidebar))
            .border_b_1()
            .border_color(rgb(theme.border))
            .child(brand)
            .child(
                div()
                    .flex_1()
                    .h_full()
                    .window_control_area(WindowControlArea::Drag),
            )
            .child(controls)
    }
}
