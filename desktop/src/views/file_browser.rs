// SPDX-License-Identifier: MPL-2.0
//! Modal file/folder browser overlay.

use gpui::prelude::*;
use gpui::{
    AnyElement, ClickEvent, Context, FontWeight, IntoElement, MouseButton, MouseDownEvent,
    ParentElement, Styled, Window, div, px, relative, rgb, rgba,
};

use super::icon_button;
use crate::app::{AppView, Overlay};
use crate::browser::{BrowserMode, quick_locations};
use crate::i18n::{self, Lang};
use crate::icons::{self, icon_c};
use crate::library::{Platform, format_size};
use crate::theme::{FONT_MONO, FONT_SANS};

impl AppView {
    pub(crate) fn render_file_browser(
        &mut self,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let theme = self.theme();
        let lang = self.lang;
        let Some(Overlay::FileBrowser(browser)) = &self.overlay else {
            return div().into_any_element();
        };
        let mode = browser.mode;
        let dir = browser.dir.clone();
        let entries = browser.entries.clone();
        let error = browser.error.clone();
        let spots = quick_locations();
        let title = if mode == BrowserMode::OpenRom {
            lang.t("Open ROM")
        } else {
            lang.t("Add a folder")
        };
        let subtitle = if mode == BrowserMode::OpenRom {
            lang.t("Choose a Game Boy, Game Boy Color or Game Boy Advance ROM.")
        } else {
            lang.t("Choose a folder to scan for ROMs and add to your library.")
        };

        let header = div()
            .flex()
            .flex_row()
            .items_center()
            .gap(px(13.0))
            .w_full()
            .px(px(22.0))
            .py(px(17.0))
            .flex_none()
            .border_b_1()
            .border_color(rgb(theme.border))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(40.0))
                    .flex_none()
                    .rounded(px(12.0))
                    .bg(rgb(theme.accent_soft))
                    .border_1()
                    .border_color(rgb(theme.accent).opacity(0.22))
                    .text_color(rgb(theme.accent))
                    .child(icon_c(
                        if mode == BrowserMode::OpenRom {
                            icons::FOLDER_OPEN
                        } else {
                            icons::FOLDER
                        },
                        19.0,
                        rgb(theme.accent),
                    )),
            )
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(3.0))
                    .flex_1()
                    .min_w(px(0.0))
                    .child(
                        div()
                            .text_size(px(19.0))
                            .line_height(relative(1.25))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child(title),
                    )
                    .child(
                        div()
                            .text_size(px(13.5))
                            .line_height(relative(1.45))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(subtitle),
                    ),
            )
            .child(
                icon_button("browser-close", icons::X, 32.0, &theme).on_click(
                    cx.listener(|this, _: &ClickEvent, window, cx| this.close_overlay(window, cx)),
                ),
            );

        // Quick locations sidebar: a quiet vertical rail with a leading accent bar
        // on the active location.
        let mut quick = div()
            .id("browser-quick")
            .flex()
            .flex_col()
            .gap(px(3.0))
            .w(px(204.0))
            .flex_none()
            .h_full()
            .min_h(px(0.0))
            .overflow_y_scroll()
            .px(px(10.0))
            .py(px(14.0))
            .bg(rgb(theme.sidebar))
            .border_r_1()
            .border_color(rgb(theme.border))
            .child(
                div()
                    .px(px(9.0))
                    .pb(px(8.0))
                    .text_size(px(12.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(rgb(theme.text_faint))
                    .child(lang.t("QUICK ACCESS")),
            );
        for (index, (label, path)) in spots.iter().enumerate() {
            let target = path.clone();
            let active = *path == dir;
            let hover_bg = theme.surface_hover;
            let accent = theme.accent;
            let is_root = path.parent().is_none_or(|parent| parent == path);
            let quick_icon = if *label == "Home" {
                icons::HOME
            } else if is_root {
                icons::MONITOR
            } else {
                icons::FOLDER
            };
            quick = quick.child(
                div()
                    .id(("quick", index))
                    .relative()
                    .flex()
                    .items_center()
                    .gap(px(9.0))
                    .h(px(38.0))
                    .px(px(9.0))
                    .rounded(px(10.0))
                    .bg(if active {
                        rgb(theme.surface_active)
                    } else {
                        rgba(0x00000000)
                    })
                    .text_color(rgb(if active { theme.text } else { theme.text_muted }))
                    .text_size(px(13.5))
                    .font_family(FONT_SANS)
                    .font_weight(if active {
                        FontWeight::SEMIBOLD
                    } else {
                        FontWeight::MEDIUM
                    })
                    .cursor_pointer()
                    .hover(move |style| {
                        if active {
                            style
                        } else {
                            style.bg(rgb(hover_bg))
                        }
                    })
                    .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
                        this.browser_navigate(target.clone(), cx)
                    }))
                    .when(active, |this| {
                        this.child(
                            div()
                                .absolute()
                                .left(px(0.0))
                                .top(px(11.0))
                                .bottom(px(11.0))
                                .w(px(3.0))
                                .rounded_full()
                                .bg(rgb(accent)),
                        )
                    })
                    .child(icon_c(
                        quick_icon,
                        15.0,
                        rgb(if active { accent } else { theme.text_faint }),
                    ))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .overflow_hidden()
                            .text_ellipsis()
                            .child(lang.t(label)),
                    ),
            );
        }

        // Toolbar: 34px controls, a sunken path field and the refresh action.
        let up_button = div()
            .id("browser-up")
            .flex()
            .items_center()
            .justify_center()
            .size(px(34.0))
            .flex_none()
            .rounded(px(10.0))
            .bg(rgb(theme.bg))
            .border_1()
            .border_color(rgb(theme.border))
            .text_color(rgb(theme.text_muted))
            .cursor_pointer()
            .hover(|style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .border_color(rgb(theme.border_strong))
            })
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.browser_up(cx)))
            .child(icon_c(icons::ARROW_UP, 15.0, rgb(theme.text_muted)));
        let refresh_button = div()
            .id("browser-refresh")
            .flex()
            .items_center()
            .justify_center()
            .size(px(34.0))
            .flex_none()
            .rounded(px(10.0))
            .bg(rgb(theme.bg))
            .border_1()
            .border_color(rgb(theme.border))
            .text_color(rgb(theme.text_muted))
            .cursor_pointer()
            .hover(|style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .border_color(rgb(theme.border_strong))
            })
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.browser_reload(cx)))
            .child(icon_c(icons::REFRESH, 15.0, rgb(theme.text_muted)));
        let toolbar = div()
            .flex()
            .flex_row()
            .items_center()
            .gap(px(8.0))
            .w_full()
            .px(px(14.0))
            .pt(px(12.0))
            .pb(px(10.0))
            .flex_none()
            .child(up_button)
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.0))
                    .flex_1()
                    .min_w(px(0.0))
                    .h(px(34.0))
                    .px(px(12.0))
                    .rounded(px(10.0))
                    .bg(rgb(theme.bg))
                    .border_1()
                    .border_color(rgb(theme.border))
                    .text_color(rgb(theme.text_muted))
                    .child(icon_c(icons::FOLDER, 14.0, rgb(theme.text_faint)))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .text_size(px(12.5))
                            .font_family(FONT_MONO)
                            .overflow_hidden()
                            .text_ellipsis()
                            .child(dir.display().to_string()),
                    ),
            )
            .child(refresh_button);

        let mut list = div()
            .id("browser-list")
            .flex()
            .flex_col()
            .gap(px(1.0))
            .flex_1()
            .min_h(px(0.0))
            .w_full()
            .overflow_y_scroll()
            .px(px(10.0))
            .py(px(4.0));
        if let Some(err) = &error {
            list = list.child(
                div()
                    .m(px(8.0))
                    .px(px(14.0))
                    .py(px(11.0))
                    .rounded(px(12.0))
                    .bg(rgb(theme.danger_soft))
                    .border_1()
                    .border_color(rgb(theme.danger).opacity(0.30))
                    .text_color(rgb(theme.danger))
                    .text_size(px(13.5))
                    .line_height(relative(1.45))
                    .font_family(FONT_SANS)
                    .child(localize_browser_error(lang, err)),
            );
        }
        if entries.is_empty() && error.is_none() {
            list = list.child(
                div()
                    .flex()
                    .flex_col()
                    .items_center()
                    .justify_center()
                    .gap(px(9.0))
                    .h(px(290.0))
                    .w_full()
                    .text_center()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(52.0))
                            .rounded(px(16.0))
                            .bg(rgb(theme.surface_hover))
                            .text_color(rgb(theme.text_faint))
                            .mb(px(4.0))
                            .child(icon_c(icons::FOLDER, 23.0, rgb(theme.text_faint))),
                    )
                    .child(
                        div()
                            .text_size(px(15.5))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child(if mode == BrowserMode::OpenRom {
                                lang.t("No ROMs in this folder")
                            } else {
                                lang.t("No subfolders")
                            }),
                    )
                    .child(
                        div()
                            .max_w(px(380.0))
                            .text_size(px(13.0))
                            .line_height(relative(1.5))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(if mode == BrowserMode::OpenRom {
                                lang.t("Look in another folder for .gb, .gbc or .gba files.")
                            } else {
                                lang.t(
                                    "You can still choose this folder for your library, or navigate to another one.",
                                )
                            }),
                    ),
            );
        }
        for (index, entry) in entries.iter().enumerate() {
            let hover_bg = theme.surface_hover;
            let info = entry.info.clone();
            let subtitle = info.as_ref().map(|i| i.title.clone()).unwrap_or_default();
            let platform = info.as_ref().map(|i| i.platform).unwrap_or(Platform::Gb);
            let show_subtitle = !entry.is_dir && !subtitle.is_empty() && subtitle != entry.name;
            let size = format_size(entry.size);
            let is_dir = entry.is_dir;
            let mut name_col = div()
                .flex()
                .flex_col()
                .gap(px(2.0))
                .flex_1()
                .min_w(px(0.0))
                .child(
                    div()
                        .text_size(px(14.0))
                        .line_height(relative(1.35))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgb(theme.text))
                        .overflow_hidden()
                        .text_ellipsis()
                        .child(entry.name.clone()),
                );
            if show_subtitle {
                name_col = name_col.child(
                    div()
                        .text_size(px(12.5))
                        .font_family(FONT_MONO)
                        .text_color(rgb(theme.text_faint))
                        .overflow_hidden()
                        .text_ellipsis()
                        .child(subtitle),
                );
            }
            let left_icon: AnyElement = if is_dir {
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(34.0))
                    .flex_none()
                    .rounded(px(9.0))
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text_muted))
                    .child(icon_c(icons::FOLDER, 16.0, rgb(theme.text_muted)))
                    .into_any_element()
            } else {
                let (fg, bg) = theme.platform_tint(platform);
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .w(px(42.0))
                    .h(px(26.0))
                    .flex_none()
                    .rounded(px(8.0))
                    .bg(bg)
                    .border_1()
                    .border_color(fg.opacity(0.22))
                    .text_color(fg)
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(12.0))
                    .child(platform.short())
                    .into_any_element()
            };
            let right: AnyElement = if is_dir {
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(26.0))
                    .flex_none()
                    .text_color(rgb(theme.text_faint))
                    .child(icon_c(icons::CHEVRON_RIGHT, 14.0, rgb(theme.text_faint)))
                    .into_any_element()
            } else {
                div()
                    .flex()
                    .items_center()
                    .gap(px(9.0))
                    .flex_none()
                    .child(
                        div()
                            .text_size(px(12.5))
                            .font_family(FONT_MONO)
                            .text_color(rgb(theme.text_faint))
                            .child(size),
                    )
                    .child(icon_c(icons::PLAY, 12.0, rgb(theme.text_faint)))
                    .into_any_element()
            };
            let row = div()
                .id(("browser-row", index))
                .flex()
                .flex_row()
                .items_center()
                .gap(px(11.0))
                .h(px(52.0))
                .px(px(10.0))
                .w_full()
                .flex_none()
                .rounded(px(11.0))
                .cursor_pointer()
                .hover(move |style| style.bg(rgb(hover_bg)))
                .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                    this.browser_entry_clicked(index, window, cx)
                }))
                .child(left_icon)
                .child(name_col)
                .child(right);
            list = list.child(row);
        }

        let cancel = div()
            .id("browser-cancel")
            .flex()
            .items_center()
            .justify_center()
            .h(px(36.0))
            .px(px(14.0))
            .flex_none()
            .rounded(px(10.0))
            .text_size(px(13.5))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::MEDIUM)
            .text_color(rgb(theme.text_muted))
            .cursor_pointer()
            .hover(|style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text))
            })
            .on_click(
                cx.listener(|this, _: &ClickEvent, window, cx| this.close_overlay(window, cx)),
            )
            .child(lang.t("Cancel"));
        let mut footer_right = div()
            .flex()
            .items_center()
            .gap(px(8.0))
            .flex_none()
            .child(cancel);
        if mode == BrowserMode::AddFolder {
            footer_right = footer_right.child(
                div()
                    .id("browser-use-folder")
                    .flex()
                    .items_center()
                    .gap(px(7.0))
                    .h(px(36.0))
                    .px(px(15.0))
                    .flex_none()
                    .rounded(px(10.0))
                    .bg(rgb(theme.primary))
                    .text_color(rgb(theme.primary_text))
                    .text_size(px(13.5))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::SEMIBOLD)
                    .cursor_pointer()
                    .hover(|style| style.bg(rgb(theme.primary_hover)))
                    .on_click(cx.listener(|this, _: &ClickEvent, window, cx| {
                        this.browser_select_folder(window, cx)
                    }))
                    .child(icon_c(icons::CHECK, 15.0, rgb(theme.primary_text)))
                    .child(lang.t("Use this folder")),
            );
        }
        let footer = div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .gap(px(12.0))
            .w_full()
            .px(px(22.0))
            .py(px(13.0))
            .flex_none()
            .border_t_1()
            .border_color(rgb(theme.border))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(7.0))
                    .flex_1()
                    .min_w(px(0.0))
                    .text_size(px(12.5))
                    .line_height(relative(1.4))
                    .font_family(FONT_SANS)
                    .text_color(rgb(theme.text_muted))
                    .child(icon_c(icons::INFO, 14.0, rgb(theme.text_faint)))
                    .child(if mode == BrowserMode::OpenRom {
                        lang.t("Single click opens a ROM · Esc closes")
                    } else {
                        lang.t("Browse into a folder, then choose Use this folder")
                    }),
            )
            .child(footer_right);

        let panel = div()
            .id("browser-panel")
            .flex()
            .flex_col()
            .w(px(900.0))
            .h(px(592.0))
            .rounded(px(20.0))
            .bg(rgb(theme.surface))
            .border_1()
            .border_color(rgb(theme.border_strong))
            .shadow(theme.popover_shadow())
            .overflow_hidden()
            .on_mouse_down(MouseButton::Left, |_: &MouseDownEvent, _window, cx| {
                cx.stop_propagation()
            })
            .child(header)
            .child(
                div()
                    .flex()
                    .flex_row()
                    .flex_1()
                    .min_h(px(0.0))
                    .w_full()
                    .child(quick)
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .flex_1()
                            .min_w(px(0.0))
                            .min_h(px(0.0))
                            .h_full()
                            .child(toolbar)
                            .child(list),
                    ),
            )
            .child(footer);

        div()
            .id("browser-backdrop")
            .absolute()
            .inset_0()
            .flex()
            .items_center()
            .justify_center()
            .bg(rgba(theme.overlay))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _: &MouseDownEvent, window, cx| this.close_overlay(window, cx)),
            )
            .child(panel)
            .into_any_element()
    }
}

/// Translate the small set of browser errors whose text is built in `browser.rs`.
fn localize_browser_error(lang: Lang, error: &str) -> String {
    if let Some(rest) = error.strip_prefix("Not a folder: ") {
        return i18n::tf(lang, "Not a folder: {0}", &[rest]);
    }
    if let Some(rest) = error.strip_prefix("Cannot open ")
        && let Some((path, detail)) = rest.split_once(": ")
    {
        return i18n::tf(lang, "Cannot open {0}: {1}", &[path, detail]);
    }
    error.to_string()
}
