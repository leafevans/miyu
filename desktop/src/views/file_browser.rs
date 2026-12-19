// SPDX-License-Identifier: MPL-2.0
//! Modal file/folder browser overlay.
//!
//! A warm-paper sheet over an ink scrim: editorial title and current path in
//! the header, quick locations on a paper rail, hairline rows for folders and
//! ROMs, and a quiet footer with the keyboard hint and the primary action.

use gpui::prelude::*;
use gpui::{
    AnyElement, ClickEvent, Context, FontWeight, IntoElement, MouseButton, MouseDownEvent,
    ParentElement, SharedString, Styled, Window, div, px, relative, rgb, rgba,
};

use crate::app::{AppView, Overlay};
use crate::browser::{BrowserMode, quick_locations};
use crate::i18n::{self, Lang};
use crate::icons::{self, icon_c};
use crate::library::{Platform, format_size};
use crate::theme::{FONT_MONO, FONT_SANS, FONT_SERIF};

impl AppView {
    pub(crate) fn render_file_browser(
        &mut self,
        window: &mut Window,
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
        let serif = lang_uses_serif(lang);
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
        let vp = window.viewport_size();
        let panel_w = (f32::from(vp.width) - 88.0).clamp(780.0, 980.0);
        let panel_h = (f32::from(vp.height) - 76.0).clamp(560.0, 672.0);
        let can_up = dir.parent().is_some_and(|parent| parent != dir.as_path());

        // ---- header: title, subtitle, close and the current path ---------
        let header_icon = if mode == BrowserMode::OpenRom {
            icons::FOLDER_OPEN
        } else {
            icons::FOLDER
        };
        let close_button = div()
            .id("browser-close")
            .flex()
            .items_center()
            .justify_center()
            .size(px(36.0))
            .flex_none()
            .rounded_full()
            .border_1()
            .border_color(rgb(theme.border))
            .cursor_pointer()
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .border_color(rgb(theme.border_strong))
            })
            .active(|style| style.opacity(0.8))
            .on_click(
                cx.listener(|this, _: &ClickEvent, window, cx| this.close_overlay(window, cx)),
            )
            .child(icon_c(icons::X, 15.0, rgb(theme.text_muted)));

        let mut up_button = div()
            .id("browser-up")
            .flex()
            .items_center()
            .justify_center()
            .size(px(38.0))
            .flex_none()
            .rounded(px(10.0))
            .bg(rgb(theme.bg))
            .border_1()
            .border_color(rgb(theme.border));
        if can_up {
            up_button = up_button
                .cursor_pointer()
                .hover(move |style| {
                    style
                        .bg(rgb(theme.surface_hover))
                        .border_color(rgb(theme.border_strong))
                })
                .active(|style| style.opacity(0.82))
                .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.browser_up(cx)));
        } else {
            // At a drive root there is nowhere to go up to; the control rests
            // in a disabled state instead of inviting a dead click.
            up_button = up_button.opacity(0.38);
        }
        let up_button = up_button.child(icon_c(icons::ARROW_UP, 15.0, rgb(theme.text_muted)));

        let refresh_button = div()
            .id("browser-refresh")
            .flex()
            .items_center()
            .justify_center()
            .size(px(38.0))
            .flex_none()
            .rounded(px(10.0))
            .bg(rgb(theme.bg))
            .border_1()
            .border_color(rgb(theme.border))
            .cursor_pointer()
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .border_color(rgb(theme.border_strong))
            })
            .active(|style| style.opacity(0.82))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.browser_reload(cx)))
            .child(icon_c(icons::REFRESH, 15.0, rgb(theme.text_muted)));

        let title_size = if serif { 34.0 } else { 24.0 };
        let header = div()
            .flex()
            .flex_col()
            .w_full()
            .flex_none()
            .px(px(28.0))
            .pt(px(22.0))
            .pb(px(18.0))
            .border_b_1()
            .border_color(rgb(theme.border))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(14.0))
                    .w_full()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(44.0))
                            .flex_none()
                            .rounded(px(12.0))
                            .bg(rgb(theme.accent_soft))
                            .border_1()
                            .border_color(rgb(theme.accent).opacity(0.22))
                            .child(icon_c(header_icon, 20.0, rgb(theme.accent))),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(4.0))
                            .flex_1()
                            .min_w(px(0.0))
                            .child(
                                div()
                                    .text_size(px(title_size))
                                    .line_height(relative(1.02))
                                    .font_family(if serif { FONT_SERIF } else { FONT_SANS })
                                    .font_weight(if serif {
                                        FontWeight::NORMAL
                                    } else {
                                        FontWeight::SEMIBOLD
                                    })
                                    .text_color(rgb(theme.text))
                                    .overflow_hidden()
                                    .whitespace_nowrap()
                                    .text_ellipsis()
                                    .child(title),
                            )
                            .child(
                                div()
                                    .text_size(px(13.0))
                                    .line_height(relative(1.45))
                                    .font_family(FONT_SANS)
                                    .text_color(rgb(theme.text_muted))
                                    .child(subtitle),
                            ),
                    )
                    .child(close_button),
            )
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .gap(px(8.0))
                    .mt(px(16.0))
                    .w_full()
                    .child(up_button)
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(9.0))
                            .flex_1()
                            .min_w(px(0.0))
                            .h(px(38.0))
                            .px(px(12.0))
                            .rounded(px(10.0))
                            .bg(rgb(theme.bg))
                            .border_1()
                            .border_color(rgb(theme.border))
                            .child(icon_c(icons::FOLDER, 14.0, rgb(theme.accent)))
                            .child(
                                div()
                                    .flex_1()
                                    .min_w(px(0.0))
                                    .text_size(px(12.5))
                                    .line_height(relative(1.2))
                                    .font_family(FONT_MONO)
                                    .text_color(rgb(theme.text_muted))
                                    .overflow_hidden()
                                    .whitespace_nowrap()
                                    .text_ellipsis()
                                    .child(dir.display().to_string()),
                            ),
                    )
                    .child(refresh_button),
            );

        // ---- quick locations rail ---------------------------------------
        let mut quick = div()
            .id("browser-quick")
            .flex()
            .flex_col()
            .gap(px(2.0))
            .w(px(236.0))
            .flex_none()
            .h_full()
            .min_h(px(0.0))
            .overflow_y_scroll()
            .px(px(16.0))
            .pt(px(16.0))
            .pb(px(16.0))
            .bg(rgb(theme.bg))
            .border_r_1()
            .border_color(rgb(theme.border))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(7.0))
                    .px(px(8.0))
                    .pb(px(10.0))
                    .child(
                        div()
                            .size(px(5.0))
                            .rounded(px(1.5))
                            .bg(rgb(theme.accent))
                            .flex_none(),
                    )
                    .child(
                        div()
                            .text_size(px(10.5))
                            .line_height(relative(1.0))
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text_muted))
                            .child(lang.t("QUICK ACCESS")),
                    ),
            );
        let mut drives_separator_added = false;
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
            if is_root && !drives_separator_added {
                drives_separator_added = true;
                quick = quick.child(
                    div()
                        .mx(px(4.0))
                        .my(px(7.0))
                        .h(px(1.0))
                        .bg(rgb(theme.border))
                        .flex_none(),
                );
            }
            quick = quick.child(
                div()
                    .id(("quick", index))
                    .relative()
                    .flex()
                    .items_center()
                    .gap(px(9.0))
                    .h(px(38.0))
                    .px(px(9.0))
                    .flex_none()
                    .rounded(px(9.0))
                    .bg(if active {
                        rgb(theme.accent_soft)
                    } else {
                        rgba(0x00000000)
                    })
                    .text_color(rgb(if active { theme.text } else { theme.text_muted }))
                    .text_size(px(13.0))
                    .line_height(relative(1.0))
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
                                .top(px(10.0))
                                .bottom(px(10.0))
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
                            .whitespace_nowrap()
                            .text_ellipsis()
                            .child(lang.t(label)),
                    ),
            );
        }

        // ---- clean hairline rows ----------------------------------------
        let mut list = div()
            .id("browser-list")
            .flex()
            .flex_col()
            .flex_1()
            .min_h(px(0.0))
            .w_full()
            .overflow_y_scroll();

        if let Some(err) = &error {
            list = list.child(
                div()
                    .flex()
                    .flex_row()
                    .items_start()
                    .gap(px(9.0))
                    .mx(px(20.0))
                    .mt(px(16.0))
                    .px(px(14.0))
                    .py(px(12.0))
                    .rounded(px(12.0))
                    .bg(rgb(theme.danger_soft))
                    .border_1()
                    .border_color(rgb(theme.danger).opacity(0.28))
                    .child(icon_c(icons::ALERT, 15.0, rgb(theme.danger)))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .text_size(px(13.0))
                            .line_height(relative(1.45))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.danger))
                            .child(localize_browser_error(lang, err)),
                    ),
            );
        }
        if entries.is_empty() && error.is_none() {
            list = list.child(
                div()
                    .flex()
                    .flex_col()
                    .items_center()
                    .justify_center()
                    .gap(px(8.0))
                    .h(px(300.0))
                    .w_full()
                    .px(px(24.0))
                    .text_center()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(54.0))
                            .rounded_full()
                            .bg(rgb(theme.accent_soft))
                            .border_1()
                            .border_color(rgb(theme.accent).opacity(0.18))
                            .mb(px(6.0))
                            .child(icon_c(icons::FOLDER, 22.0, rgb(theme.accent))),
                    )
                    .child(
                        div()
                            .text_size(px(17.0))
                            .line_height(relative(1.3))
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
                            .max_w(px(360.0))
                            .text_size(px(12.5))
                            .line_height(relative(1.55))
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
            let group: SharedString = SharedString::from(format!("browser-row-{index}"));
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
                        .line_height(relative(1.32))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgb(theme.text))
                        .overflow_hidden()
                        .whitespace_nowrap()
                        .text_ellipsis()
                        .child(entry.name.clone()),
                );
            if show_subtitle {
                name_col = name_col.child(
                    div()
                        .text_size(px(11.5))
                        .line_height(relative(1.3))
                        .font_family(FONT_MONO)
                        .text_color(rgb(theme.text_faint))
                        .overflow_hidden()
                        .whitespace_nowrap()
                        .text_ellipsis()
                        .child(subtitle),
                );
            }

            let left_icon: AnyElement = if is_dir {
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .w(px(40.0))
                    .flex_none()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(34.0))
                            .rounded(px(9.0))
                            .bg(rgb(theme.bg))
                            .border_1()
                            .border_color(rgb(theme.border))
                            .child(icon_c(icons::FOLDER, 16.0, rgb(theme.text_muted))),
                    )
                    .into_any_element()
            } else {
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .w(px(40.0))
                    .flex_none()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .h(px(24.0))
                            .px(px(7.0))
                            .rounded(px(6.0))
                            .bg(rgb(theme.bg))
                            .border_1()
                            .border_color(rgb(theme.border_strong))
                            .text_size(px(10.0))
                            .line_height(relative(1.0))
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child(platform.short()),
                    )
                    .into_any_element()
            };

            let right: AnyElement = if is_dir {
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(28.0))
                    .flex_none()
                    .child(icon_c(icons::CHEVRON_RIGHT, 15.0, rgb(theme.text_faint)))
                    .into_any_element()
            } else {
                let group_button = group.clone();
                let group_icon = group.clone();
                div()
                    .flex()
                    .items_center()
                    .gap(px(10.0))
                    .flex_none()
                    .child(
                        div()
                            .flex_none()
                            .text_size(px(11.0))
                            .line_height(relative(1.0))
                            .font_family(FONT_MONO)
                            .text_color(rgb(theme.text_muted))
                            .child(size),
                    )
                    .child(
                        div()
                            .relative()
                            .flex()
                            .items_center()
                            .justify_center()
                            .size(px(28.0))
                            .flex_none()
                            .rounded_full()
                            .border_1()
                            .border_color(rgb(theme.border_strong))
                            .group_hover(group_button, move |style| {
                                style.bg(rgb(theme.accent)).border_color(rgb(theme.accent))
                            })
                            .child(icon_c(icons::PLAY, 11.0, rgb(theme.text)))
                            .child(
                                div()
                                    .absolute()
                                    .inset_0()
                                    .flex()
                                    .items_center()
                                    .justify_center()
                                    .opacity(0.0)
                                    .group_hover(group_icon, |style| style.opacity(1.0))
                                    .child(icon_c(icons::PLAY, 11.0, rgb(theme.accent_text))),
                            ),
                    )
                    .into_any_element()
            };

            let mut row = div()
                .id(("browser-row", index))
                .group(group)
                .flex()
                .flex_row()
                .items_center()
                .gap(px(11.0))
                .h(px(54.0))
                .px(px(20.0))
                .w_full()
                .flex_none()
                .cursor_pointer()
                .hover(move |style| style.bg(rgb(theme.surface_hover)))
                .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                    this.browser_entry_clicked(index, window, cx)
                }))
                .child(left_icon)
                .child(name_col)
                .child(right);
            if index + 1 < entries.len() {
                row = row.border_b_1().border_color(rgb(theme.border));
            }
            list = list.child(row);
        }

        // ---- footer: keyboard hint + actions ----------------------------
        let cancel = div()
            .id("browser-cancel")
            .flex()
            .items_center()
            .justify_center()
            .h(px(38.0))
            .px(px(16.0))
            .flex_none()
            .rounded_full()
            .border_1()
            .border_color(rgb(theme.border_strong))
            .text_size(px(13.0))
            .line_height(relative(1.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::MEDIUM)
            .text_color(rgb(theme.text))
            .cursor_pointer()
            .hover(move |style| style.bg(rgb(theme.surface_hover)))
            .active(|style| style.opacity(0.86))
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
            let use_folder = div()
                .id("browser-use-folder")
                .flex()
                .items_center()
                .justify_center()
                .gap(px(8.0))
                .h(px(40.0))
                .px(px(18.0))
                .flex_none()
                .rounded_full()
                .bg(rgb(theme.primary))
                .text_color(rgb(theme.primary_text))
                .text_size(px(13.0))
                .line_height(relative(1.0))
                .font_family(FONT_SANS)
                .font_weight(FontWeight::SEMIBOLD)
                .cursor_pointer()
                .hover(move |style| style.bg(rgb(theme.primary_hover)))
                .active(|style| style.opacity(0.88))
                .on_click(cx.listener(|this, _: &ClickEvent, window, cx| {
                    this.browser_select_folder(window, cx)
                }))
                .child(icon_c(icons::CHECK, 15.0, rgb(theme.primary_text)))
                .child(lang.t("Use this folder"));
            footer_right = footer_right.child(use_folder);
        }
        let hint = if mode == BrowserMode::OpenRom {
            lang.t("Single click opens a ROM · Esc closes")
        } else {
            lang.t("Browse into a folder, then choose Use this folder")
        };
        let footer = div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .gap(px(16.0))
            .w_full()
            .flex_none()
            .px(px(28.0))
            .py(px(14.0))
            .border_t_1()
            .border_color(rgb(theme.border))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.0))
                    .flex_1()
                    .min_w(px(0.0))
                    .child(icon_c(icons::INFO, 14.0, rgb(theme.text_faint)))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .text_size(px(12.0))
                            .line_height(relative(1.4))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(hint),
                    ),
            )
            .child(footer_right);

        // ---- sheet over ink scrim ---------------------------------------
        let panel = div()
            .id("browser-panel")
            .flex()
            .flex_col()
            .w(px(panel_w))
            .h(px(panel_h))
            .rounded(px(22.0))
            .bg(rgb(theme.surface_raised))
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

/// Latin-script copy uses Instrument Serif; CJK and Cyrillic copy falls back to
/// the UI sans so the bundled display face never renders tofu.
fn lang_uses_serif(lang: Lang) -> bool {
    !matches!(lang, Lang::ZhHans | Lang::ZhHant | Lang::Ja | Lang::Ru)
}

/// Translate the small set of browser errors whose text is built in browser.rs.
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
