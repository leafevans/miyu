// SPDX-License-Identifier: MPL-2.0
//! Unified top bar: page breadcrumb + library actions on paper pages, and the
//! now-playing strip on the always-dark player surface.

use gpui::prelude::*;
use gpui::{
    Animation, AnimationExt as _, AnyElement, ClickEvent, Context, FontWeight, IntoElement,
    ParentElement, SharedString, Styled, Window, WindowControlArea, div, ease_out_quint,
    linear_color_stop, linear_gradient, px, relative, rgb, rgba,
};
use std::time::Duration;

use crate::app::{AppView, MAIN_PAD_X, Page, TITLEBAR_HEIGHT};
use crate::browser::BrowserMode;
use crate::components::hover_icon;
use crate::icons::{self, icon_c};
use crate::theme::{FONT_MONO, FONT_SANS, FONT_SERIF, Theme, type_scale};

impl AppView {
    pub(crate) fn render_titlebar(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let playing_screen = self.page == Page::Play && self.session.is_some();
        // In the full-window player the bar floats over the stage and fades in
        // when the auto-hidden chrome is revealed; otherwise it stays in flow.
        let floating = playing_screen && self.settings.fill_window;
        let theme = if playing_screen {
            Theme::dark()
        } else {
            self.theme()
        };
        if playing_screen {
            return self.render_player_bar(&theme, window.is_maximized(), cx, floating);
        }
        let vp_w = f32::from(window.viewport_size().width);
        self.render_page_bar(&theme, vp_w, window.is_maximized(), cx)
    }

    fn render_page_bar(
        &mut self,
        theme: &Theme,
        vp_w: f32,
        maximized: bool,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let theme = *theme;
        let lang = self.lang;
        let page = self.page;
        let page_label = match page {
            Page::Play => lang.t("Continue playing"),
            Page::Library => lang.t("Library"),
            Page::Settings => lang.t("Settings"),
        };
        let theme_icon = if theme.dark { icons::SUN } else { icons::MOON };

        let theme_button = div()
            .id("theme-toggle")
            .group("theme-toggle")
            .flex()
            .items_center()
            .justify_center()
            .size(px(36.0))
            .flex_none()
            .rounded_full()
            .border_1()
            .border_color(rgb(theme.border))
            .bg(rgb(theme.surface))
            .text_color(rgb(theme.text_muted))
            .cursor_pointer()
            .hover(move |style| style.bg(rgb(theme.surface_hover)))
            .active(|style| style.opacity(0.75))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_theme(cx)))
            .child(hover_icon(
                "theme-toggle",
                theme_icon,
                16.0,
                rgb(theme.text_muted),
                rgb(theme.text),
            ));

        let mut open_button = div()
            .id("topbar-open-rom")
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(40.0))
            .px(px(15.0))
            .flex_none()
            .rounded_full()
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .cursor_pointer()
            .hover(move |style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.88))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                this.open_browser(BrowserMode::OpenRom, cx)
            }))
            .child(icon_c(icons::PLUS, 15.0, rgb(theme.primary_text)))
            .child(
                div()
                    .text_size(px(type_scale::BODY))
                    .line_height(relative(1.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(lang.t("Open ROM")),
            );
        if vp_w >= 1120.0 {
            open_button = open_button.child(
                div()
                    .ml(px(2.0))
                    .h(px(24.0))
                    .px(px(7.0))
                    .flex()
                    .items_center()
                    .rounded(px(5.0))
                    .bg(rgb(theme.primary_text).opacity(0.10))
                    .text_color(rgb(theme.primary_text).opacity(0.72))
                    .font_family(FONT_MONO)
                    .text_size(px(type_scale::MICRO))
                    .line_height(relative(1.0))
                    .child("Ctrl O"),
            );
        }

        let controls = window_controls(&theme, "page", false, maximized);

        let left = div()
            .flex()
            .items_center()
            .gap(px(9.0))
            .h_full()
            .window_control_area(WindowControlArea::Drag)
            .child(
                div()
                    .flex()
                    .items_center()
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(type_scale::MICRO))
                    .line_height(relative(1.0))
                    .text_color(rgb(theme.text))
                    .child("POCKET LIBRARY"),
            )
            .child(
                div()
                    .text_size(px(type_scale::CAPTION))
                    .text_color(rgb(theme.text_faint).opacity(0.7))
                    .child("/"),
            )
            .child(
                div()
                    .size(px(4.0))
                    .rounded_full()
                    .bg(rgb(theme.accent))
                    .flex_none(),
            )
            .child(
                div()
                    .text_size(px(type_scale::DETAIL))
                    .line_height(relative(1.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(rgb(theme.text_muted))
                    .child(page_label),
            );

        let right = div()
            .flex()
            .items_center()
            .gap(px(8.0))
            .flex_none()
            .child(theme_button)
            .child(open_button)
            .child(controls);

        div()
            .flex()
            .items_center()
            .justify_between()
            .h(px(TITLEBAR_HEIGHT))
            .w_full()
            .flex_none()
            .pl(px(MAIN_PAD_X))
            .pr(px(12.0))
            .bg(rgb(theme.bg))
            .child(left)
            .child(
                div()
                    .flex_1()
                    .h_full()
                    .min_w(px(0.0))
                    .window_control_area(WindowControlArea::Drag),
            )
            .child(right)
            .into_any_element()
    }

    fn render_player_bar(
        &mut self,
        theme: &Theme,
        maximized: bool,
        cx: &mut Context<Self>,
        floating: bool,
    ) -> AnyElement {
        let theme = *theme;
        let lang = self.lang;
        let chrome_seq = self.player_chrome_seq;
        let Some(info) = self.current_game().cloned() else {
            return div().h(px(TITLEBAR_HEIGHT)).into_any_element();
        };
        let title_family = super::serif_family(&info.title);
        let panel_open = self.player_panel_open;
        let fps_text = if self.playing {
            format!("{:.1} FPS", self.stats.fps)
        } else {
            lang.t("Paused").to_string()
        };
        let live_color = if self.playing {
            theme.success
        } else {
            theme.warning
        };

        let brand = div()
            .flex()
            .items_center()
            .justify_center()
            .size(px(24.0))
            .flex_none()
            .child(icon_c(icons::BRAND, 23.0, rgb(theme.accent)));

        let back = div()
            .id("player-back")
            .group("player-back")
            .flex()
            .items_center()
            .gap(px(5.0))
            .h(px(34.0))
            .px(px(7.0))
            .rounded(px(9.0))
            .cursor_pointer()
            .text_color(rgb(theme.text_muted))
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text))
            })
            .on_click(cx.listener(|this, _: &ClickEvent, window, cx| {
                this.go_page(Page::Library, window, cx)
            }))
            .child(hover_icon(
                "player-back",
                icons::CHEVRON_LEFT,
                15.0,
                rgb(theme.text_muted),
                rgb(theme.text),
            ))
            .child(
                div()
                    .text_size(px(type_scale::DETAIL))
                    .line_height(relative(1.0))
                    .font_family(FONT_SANS)
                    .child(lang.t("Library")),
            );

        let sep = || {
            div()
                .w(px(1.0))
                .h(px(18.0))
                .flex_none()
                .bg(rgb(theme.text).opacity(0.12))
        };

        let mut title = div()
            .min_w(px(0.0))
            .overflow_hidden()
            .text_ellipsis()
            .max_w(px(320.0))
            .text_color(rgb(theme.text))
            .child(info.title.clone());
        title = match title_family {
            Some(FONT_SERIF) => title
                .font_family(FONT_SERIF)
                .font_weight(FontWeight::NORMAL)
                .italic()
                .text_size(px(28.0))
                .line_height(relative(1.0)),
            Some(family) => title
                .font_family(family)
                .font_weight(FontWeight::NORMAL)
                .text_size(px(22.0))
                .line_height(relative(1.12)),
            None => title
                .font_family(FONT_SANS)
                .font_weight(FontWeight::SEMIBOLD)
                .text_size(px(19.0))
                .line_height(relative(1.1)),
        };

        let platform = div()
            .flex()
            .items_center()
            .justify_center()
            .h(px(22.0))
            .px(px(7.0))
            .flex_none()
            .rounded(px(4.0))
            .border_1()
            .border_color(rgb(theme.accent).opacity(0.34))
            .bg(rgb(theme.accent).opacity(0.10))
            .font_family(FONT_MONO)
            .font_weight(FontWeight::SEMIBOLD)
            .text_size(px(type_scale::MICRO))
            .line_height(relative(1.0))
            .text_color(rgb(theme.accent))
            .child(info.platform.short());

        let fps = div()
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(34.0))
            .px(px(13.0))
            .rounded_full()
            .border_1()
            .border_color(rgb(theme.border))
            .font_family(FONT_MONO)
            .text_size(px(type_scale::MICRO))
            .line_height(relative(1.0))
            .text_color(rgb(theme.text_muted))
            .child(
                div()
                    .size(px(5.0))
                    .rounded_full()
                    .bg(rgb(live_color))
                    .flex_none(),
            )
            .child(fps_text);

        let info_button = div()
            .id("player-panel-toggle")
            .group("player-info")
            .flex()
            .items_center()
            .justify_center()
            .size(px(36.0))
            .flex_none()
            .rounded_full()
            .border_1()
            .border_color(if panel_open {
                rgb(theme.accent).opacity(0.55)
            } else {
                rgb(theme.border)
            })
            .bg(if panel_open {
                rgb(theme.accent_soft)
            } else {
                rgb(theme.surface)
            })
            .text_color(if panel_open {
                rgb(theme.accent)
            } else {
                rgb(theme.text_muted)
            })
            .cursor_pointer()
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text))
            })
            .active(|style| style.opacity(0.75))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_player_panel(cx)))
            .child(hover_icon(
                "player-info",
                icons::SETTINGS,
                17.0,
                rgb(if panel_open {
                    theme.accent
                } else {
                    theme.text_muted
                }),
                rgb(if panel_open { theme.accent } else { theme.text }),
            ));

        let controls = window_controls(&theme, "player", true, maximized);

        let bar = div()
            .flex()
            .items_center()
            .justify_between()
            .h(px(TITLEBAR_HEIGHT))
            .w_full()
            .flex_none()
            .pl(px(28.0))
            .pr(px(14.0))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(11.0))
                    .min_w(px(0.0))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(11.0))
                            .window_control_area(WindowControlArea::Drag)
                            .child(brand),
                    )
                    .child(sep())
                    .child(back)
                    .child(sep())
                    .child(title)
                    .child(platform),
            )
            .child(
                div()
                    .flex_1()
                    .h_full()
                    .min_w(px(0.0))
                    .window_control_area(WindowControlArea::Drag),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.0))
                    .flex_none()
                    .child(fps)
                    .child(info_button)
                    .child(controls),
            );
        if floating {
            // A soft ink gradient keeps the brand, title and window buttons
            // legible over the brightest frames without boxing the bar in.
            bar.absolute()
                .top(px(0.0))
                .left(px(0.0))
                .right(px(0.0))
                .bg(linear_gradient(
                    180.0,
                    linear_color_stop(rgba(0x090710F2), 0.0),
                    linear_color_stop(rgba(0x09071000), 1.0),
                ))
                .with_animation(
                    ("player-top-chrome", chrome_seq),
                    Animation::new(Duration::from_millis(180)).with_easing(ease_out_quint()),
                    |el, t| el.opacity(t),
                )
                .into_any_element()
        } else {
            bar.bg(rgb(theme.bg)).into_any_element()
        }
    }
}

/// Native window buttons. player switches the neutral tones to the dark
/// theater palette; the close button keeps the only danger hint.
///
/// `maximized` comes from the platform window at render time, so the middle
/// button shows the overlapping-window restore glyph while the window is
/// maximized and returns to the single-square maximize glyph otherwise.
fn window_controls(
    theme: &Theme,
    id_prefix: &'static str,
    player: bool,
    maximized: bool,
) -> impl IntoElement {
    let theme = *theme;
    let button = |id: &'static str, path: &'static str, area: WindowControlArea, danger: bool| {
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
            .id(SharedString::from(format!("{id_prefix}-{id}")))
            .flex()
            .items_center()
            .justify_center()
            .size(px(32.0))
            .flex_none()
            .rounded(px(8.0))
            .text_color(rgb(icon_color))
            .cursor_pointer()
            .hover(move |style| style.bg(rgb(hover_bg)))
            .active(|style| style.opacity(0.75))
            .window_control_area(area)
            .child(icon_c(path, 15.0, rgb(icon_color)))
    };
    div()
        .flex()
        .items_center()
        .gap(px(1.0))
        .ml(px(8.0))
        .pl(px(12.0))
        .border_l_1()
        .border_color(if player {
            rgb(theme.text).opacity(0.12)
        } else {
            rgb(theme.border)
        })
        .child(button(
            "win-min",
            icons::MINUS,
            WindowControlArea::Min,
            false,
        ))
        .child(button(
            "win-max",
            maximize_icon(maximized),
            WindowControlArea::Max,
            false,
        ))
        .child(button(
            "win-close",
            icons::X,
            WindowControlArea::Close,
            true,
        ))
}

/// Glyph for the middle window control: overlapping squares while maximized.
fn maximize_icon(maximized: bool) -> &'static str {
    if maximized {
        icons::RESTORE
    } else {
        icons::MAXIMIZE
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maximize_control_shows_restore_glyph_only_while_maximized() {
        assert_eq!(maximize_icon(false), icons::MAXIMIZE);
        assert_eq!(maximize_icon(true), icons::RESTORE);
        assert_eq!(icons::RESTORE, "icons/copy.svg");
    }
}
