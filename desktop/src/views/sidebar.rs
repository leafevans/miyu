// SPDX-License-Identifier: MPL-2.0
//! The dark "spine": an 84 px bookshelf rail with brand, three destinations
//! and a quiet core-status footer. All library actions live in the top bar, so
//! the navigation stays small and recedes behind the content.

use gpui::prelude::*;
use gpui::{
    ClickEvent, Context, FontWeight, IntoElement, ParentElement, Styled, Window, div, px, relative,
    rgb,
};

use crate::app::{AppView, Page, SIDEBAR_WIDTH};
use crate::icons::{self, icon_c};
use crate::theme::{FONT_MONO, FONT_SANS, FONT_SERIF};

const RAIL_LIGHT: u32 = 0x171512;
const RAIL_DARK: u32 = 0x090807;
const RAIL_TEXT: u32 = 0xF4EFE5;
const RAIL_ACCENT: u32 = 0xFF7A4B;

impl AppView {
    pub(crate) fn render_sidebar(
        &mut self,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let lang = self.lang;
        let page = self.page;
        let rail_bg = if theme.dark { RAIL_DARK } else { RAIL_LIGHT };
        let core_ok = self.core_info.is_ok();

        let brand =
            div()
                .id("rail-brand")
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(4.0))
                .w_full()
                .h(px(78.0))
                .flex_none()
                .cursor_pointer()
                .child(icon_c(icons::BRAND, 30.0, rgb(RAIL_ACCENT)))
                .child(
                    div()
                        .font_family(FONT_SERIF)
                        .italic()
                        .font_weight(FontWeight::NORMAL)
                        .text_size(px(19.0))
                        .line_height(relative(1.0))
                        .text_color(rgb(RAIL_TEXT))
                        .child("miyu"),
                )
                .on_click(cx.listener(|this, _: &ClickEvent, window, cx| {
                    this.go_page(Page::Play, window, cx)
                }));

        let nav_item = |target: Page, icon_path: &'static str, label: &'static str| {
            let active = page == target;
            let text_color = if active { RAIL_TEXT } else { 0x8F887D };
            let hover_bg = 0x22FFFFFFu32;
            div()
                .id(("rail-nav", target as usize))
                .relative()
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(6.0))
                .w(px(64.0))
                .h(px(62.0))
                .flex_none()
                .rounded(px(16.0))
                .cursor_pointer()
                .text_color(rgb(text_color))
                .hover(move |style| style.bg(rgba_hover(hover_bg)))
                .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                    this.go_page(target, window, cx)
                }))
                .when(active, |this| {
                    this.child(
                        div()
                            .absolute()
                            .left(px(-10.0))
                            .top(px(20.0))
                            .w(px(3.0))
                            .h(px(22.0))
                            .rounded_full()
                            .bg(rgb(RAIL_ACCENT))
                            .flex_none(),
                    )
                })
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .size(px(22.0))
                        .child(icon_c(
                            icon_path,
                            20.0,
                            rgb(if active { RAIL_ACCENT } else { 0x8F887D }),
                        )),
                )
                .child(
                    div()
                        .w_full()
                        .max_w(px(72.0))
                        .overflow_hidden()
                        .text_ellipsis()
                        .text_center()
                        .text_size(px(9.2))
                        .line_height(relative(1.0))
                        .font_family(FONT_SANS)
                        .font_weight(if active {
                            FontWeight::MEDIUM
                        } else {
                            FontWeight::NORMAL
                        })
                        .text_color(rgb(if active { RAIL_TEXT } else { 0x9B9387 }))
                        .child(label),
                )
        };

        let nav = div()
            .flex()
            .flex_col()
            .items_center()
            .gap(px(7.0))
            .w_full()
            .mt(px(38.0))
            .flex_none()
            .child(nav_item(Page::Play, icons::HOME, lang.t("Play")))
            .child(nav_item(Page::Library, icons::LIBRARY, lang.t("Library")))
            .child(nav_item(
                Page::Settings,
                icons::SETTINGS,
                lang.t("Settings"),
            ));

        let status_color = if core_ok { 0x7ED7A2 } else { 0xF3C987 };
        let status_label = if core_ok {
            "CORE READY"
        } else {
            "CORE OFFLINE"
        };
        let footer = div()
            .mt_auto()
            .mb(px(24.0))
            .flex()
            .flex_col()
            .items_center()
            .gap(px(8.0))
            .w_full()
            .flex_none()
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(12.0))
                    .rounded_full()
                    .bg(rgb(status_color).opacity(0.15))
                    .child(div().size(px(5.0)).rounded_full().bg(rgb(status_color))),
            )
            .child(
                div()
                    .w_full()
                    .max_w(px(78.0))
                    .overflow_hidden()
                    .text_ellipsis()
                    .text_center()
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::MEDIUM)
                    .text_size(px(8.0))
                    .line_height(relative(1.0))
                    .text_color(rgb(0x8C857A))
                    .child(status_label),
            );

        div()
            .flex()
            .flex_col()
            .items_center()
            .w(px(SIDEBAR_WIDTH))
            .h_full()
            .flex_none()
            .relative()
            .bg(rgb(rail_bg))
            .child(brand)
            .child(nav)
            .child(footer)
    }
}

fn rgba_hover(_color: u32) -> gpui::Hsla {
    gpui::Hsla::from(gpui::rgba(0xFFFFFF0F))
}
