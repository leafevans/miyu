// SPDX-License-Identifier: MPL-2.0
//! Custom titlebar with brand, theme toggle and window controls.

use gpui::FontWeight;
use gpui::prelude::*;
use gpui::{
    ClickEvent, Context, IntoElement, ParentElement, Styled, Window, WindowControlArea, div, px,
    rgb,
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
                    .size(px(21.0))
                    .rounded(px(6.5))
                    .bg(rgb(theme.accent_soft))
                    .text_color(rgb(theme.accent))
                    .child(icon_c(icons::LOGO, 14.0, rgb(theme.accent))),
            )
            .child(
                div()
                    .text_size(px(13.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::BOLD)
                    .text_color(rgb(theme.text))
                    .child("Miyu"),
            )
            .child(
                div()
                    .px(px(5.0))
                    .py(px(1.0))
                    .rounded(px(4.0))
                    .bg(rgb(theme.surface))
                    .border_1()
                    .border_color(rgb(theme.border))
                    .text_color(rgb(theme.text_faint))
                    .font_family(FONT_MONO)
                    .text_size(px(8.5))
                    .child(desktop_label),
            );

        let control_button =
            |id: &'static str, path: &'static str, area: WindowControlArea, danger: bool| {
                let hover_bg = theme.surface_hover;
                let hover_fg = theme.text;
                div()
                    .id(id)
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(28.0))
                    .flex_none()
                    .rounded(px(7.0))
                    .text_color(rgb(theme.text_muted))
                    .hover(move |style| {
                        if danger {
                            style.bg(rgb(0xC9343B)).text_color(rgb(0xFFFFFF))
                        } else {
                            style.bg(rgb(hover_bg)).text_color(rgb(hover_fg))
                        }
                    })
                    .window_control_area(area)
                    .child(icon_c(path, 15.0, rgb(theme.text_muted)))
            };

        // Native non-client hit testing handles dragging, double-click maximize and snap layouts.
        let controls = div()
            .flex()
            .items_center()
            .gap(px(2.0))
            .pr(px(8.0))
            .child(
                icon_button("theme-toggle", theme_icon, 28.0, &theme)
                    .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_theme(cx))),
            )
            .child(
                div()
                    .w(px(1.0))
                    .h(px(14.0))
                    .mx(px(5.0))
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
