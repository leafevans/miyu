// SPDX-License-Identifier: MPL-2.0
//! Settings page: appearance, audio, controls, library folders and about.

use std::time::Duration;

use gpui::prelude::*;
use gpui::{
    Animation, AnimationExt as _, AnyElement, ClickEvent, Context, Div, ElementId, FontWeight,
    IntoElement, MouseButton, MouseDownEvent, ParentElement, SharedString, Stateful, Styled,
    Window, div, ease_out_quint, px, relative, rgb, rgba,
};

use crate::app::{AppView, MAIN_PAD_X};
use crate::browser::BrowserMode;
use crate::components::keycap;
use crate::i18n::{self, Language};
use crate::icons::{self, icon_c};
use crate::settings::{GameButton, ThemeMode, pretty_key};
use crate::theme::{FONT_MONO, FONT_SANS, Theme};

fn settings_card(theme: &Theme) -> Div {
    div()
        .flex()
        .flex_col()
        .w_full()
        .rounded(px(14.0))
        .bg(rgb(theme.surface))
        .border_1()
        .border_color(rgb(theme.border))
        .overflow_hidden()
}

fn card_header(
    theme: &Theme,
    icon_path: &'static str,
    title: &'static str,
    hint: &'static str,
) -> Div {
    let mut row = div()
        .flex()
        .items_center()
        .gap(px(8.0))
        .px(px(14.0))
        .pt(px(13.0))
        .pb(px(8.0))
        .w_full()
        .child(icon_c(icon_path, 14.0, rgb(theme.text_muted)))
        .child(
            div()
                .text_size(px(10.5))
                .font_family(FONT_MONO)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(rgb(theme.text_muted))
                .child(title.to_string()),
        );
    if !hint.is_empty() {
        row = row.child(
            div()
                .text_size(px(10.0))
                .font_family(FONT_SANS)
                .text_color(rgb(theme.text_faint))
                .child(hint.to_string()),
        );
    }
    row
}

fn setting_row(
    theme: &Theme,
    title: impl Into<SharedString>,
    description: impl Into<SharedString>,
    control: impl IntoElement,
    last: bool,
) -> Div {
    let mut row = div()
        .flex()
        .flex_row()
        .items_center()
        .justify_between()
        .gap(px(16.0))
        .w_full()
        .px(px(14.0))
        .py(px(10.0))
        .child(
            div()
                .flex()
                .flex_col()
                .gap(px(2.0))
                .flex_1()
                .min_w(px(0.0))
                .child(
                    div()
                        .text_size(px(12.5))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgb(theme.text))
                        .child(title.into()),
                )
                .child(
                    div()
                        .text_size(px(10.5))
                        .line_height(relative(1.45))
                        .font_family(FONT_SANS)
                        .text_color(rgb(theme.text_muted))
                        .child(description.into()),
                ),
        )
        .child(
            div()
                .flex()
                .items_center()
                .gap(px(6.0))
                .flex_none()
                .child(control),
        );
    if !last {
        row = row.border_b_1().border_color(rgb(theme.border));
    }
    row
}

fn segment(
    id: impl Into<ElementId>,
    label: &'static str,
    active: bool,
    theme: &Theme,
) -> Stateful<Div> {
    let hover_bg = theme.surface_hover;
    div()
        .id(id)
        .flex()
        .items_center()
        .justify_center()
        .gap(px(5.0))
        .h(px(26.0))
        .px(px(10.0))
        .rounded(px(7.0))
        .bg(if active {
            rgb(theme.surface_active)
        } else {
            rgba(0x00000000)
        })
        .border_1()
        .border_color(if active {
            rgb(theme.border_strong)
        } else {
            rgba(0x00000000)
        })
        .text_color(if active {
            rgb(theme.text)
        } else {
            rgb(theme.text_muted)
        })
        .text_size(px(11.5))
        .font_family(FONT_SANS)
        .font_weight(if active {
            FontWeight::MEDIUM
        } else {
            FontWeight::NORMAL
        })
        .cursor_pointer()
        .hover(move |style| style.bg(rgb(hover_bg)).text_color(rgb(theme.text)))
        .child(label)
}

fn toggle(id: impl Into<ElementId>, on: bool, theme: &Theme) -> Stateful<Div> {
    let mut toggle = div()
        .id(id)
        .flex()
        .items_center()
        .h(px(22.0))
        .w(px(38.0))
        .px(px(3.0))
        .flex_none()
        .rounded_full()
        .bg(if on {
            rgb(theme.accent)
        } else {
            rgb(theme.surface_hover)
        })
        .border_1()
        .border_color(if on {
            rgb(theme.accent)
        } else {
            rgb(theme.border_strong)
        })
        .cursor_pointer()
        .child(div().size(px(14.0)).rounded_full().bg(if on {
            rgb(theme.accent_text)
        } else {
            rgb(theme.text_muted)
        }));
    if on {
        toggle = toggle.justify_end();
    } else {
        toggle = toggle.justify_start();
    }
    toggle
}

impl AppView {
    pub(crate) fn render_settings(
        &mut self,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let lang = self.lang;
        let settings = self.settings.clone();
        let core_info = self.core_info.clone();
        let dll_path = self.dll_path.clone();
        let audio_available = self.audio.available();
        let audio_error = self.audio.error();
        let library_dirs = settings.library_dirs.clone();
        let rebind = self.rebind;
        let volume = settings.volume;
        let volume_percent = (volume * 100.0).round() as i32;
        let max_inner = 1080.0;
        // Leave room for the row padding, column gap and the card's 1 px borders
        // so the binding grid stays two columns instead of wrapping.
        let bind_w = (max_inner - 28.0 - 10.0 - 2.0) / 2.0;

        let header = div()
            .flex()
            .flex_col()
            .gap(px(5.0))
            .w_full()
            .mb(px(18.0))
            .child(
                div()
                    .text_size(px(24.0))
                    .line_height(relative(1.15))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::BOLD)
                    .text_color(rgb(theme.text))
                    .child(lang.t("Settings")),
            )
            .child(
                div()
                    .text_size(px(12.0))
                    .font_family(FONT_SANS)
                    .text_color(rgb(theme.text_muted))
                    .child(lang.t("Make Miyu feel like yours. Changes save automatically.")),
            );

        // Appearance
        let theme_control = div()
            .flex()
            .items_center()
            .gap(px(2.0))
            .p(px(2.0))
            .rounded(px(9.0))
            .bg(rgb(theme.bg))
            .border_1()
            .border_color(rgb(theme.border))
            .child(
                segment(
                    "theme-dark",
                    lang.t("Dark"),
                    settings.theme == ThemeMode::Dark,
                    &theme,
                )
                .on_click(
                    cx.listener(|this, _: &ClickEvent, _, cx| this.set_theme(ThemeMode::Dark, cx)),
                ),
            )
            .child(
                segment(
                    "theme-light",
                    lang.t("Light"),
                    settings.theme == ThemeMode::Light,
                    &theme,
                )
                .on_click(
                    cx.listener(|this, _: &ClickEvent, _, cx| this.set_theme(ThemeMode::Light, cx)),
                ),
            );
        let language_open = self.language_menu_open;
        let language_menu_key = self.language_menu_seq;
        let language_hover = theme.surface_hover;
        let chevron = icon_c(
            if language_open {
                icons::CHEVRON_UP
            } else {
                icons::CHEVRON_DOWN
            },
            12.0,
            rgb(if language_open {
                theme.text
            } else {
                theme.text_muted
            }),
        );
        let language_trigger = div()
            .id("language-trigger")
            .flex()
            .items_center()
            .justify_between()
            .gap(px(10.0))
            .h(px(34.0))
            .min_w(px(164.0))
            .pl(px(11.0))
            .pr(px(9.0))
            .rounded(px(10.0))
            .bg(rgb(theme.bg))
            .border_1()
            .border_color(rgb(if language_open {
                theme.border_strong
            } else {
                theme.border
            }))
            .text_color(rgb(theme.text))
            .cursor_pointer()
            .hover(move |style| {
                style
                    .bg(rgb(language_hover))
                    .border_color(rgb(theme.border_strong))
            })
            .active(|style| style.opacity(0.85))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|_, _: &MouseDownEvent, _, cx| {
                    cx.stop_propagation();
                }),
            )
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_language_menu(cx)))
            .child(
                div()
                    .text_size(px(12.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::MEDIUM)
                    .child(settings.language.label(lang)),
            )
            .child(chevron);

        let mut language_menu = div()
            .id("language-menu")
            .flex()
            .flex_col()
            .gap(px(1.0))
            .w(px(320.0))
            .p(px(5.0))
            .rounded(px(12.0))
            .bg(rgb(theme.surface_raised))
            .border_1()
            .border_color(rgb(theme.border_strong))
            .shadow(theme.popover_shadow());
        for language in Language::ALL {
            let active = settings.language == language;
            let is_system = language == Language::System;
            let option_hover = theme.surface_hover;
            let row = div()
                .id(("language-option", language as usize))
                .flex()
                .items_center()
                .justify_between()
                .gap(px(10.0))
                .h(px(34.0))
                .px(px(9.0))
                .rounded(px(8.0))
                .bg(if active {
                    rgb(theme.surface_active)
                } else {
                    rgba(0x00000000)
                })
                .cursor_pointer()
                .hover(move |style| style.bg(rgb(option_hover)))
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|_, _: &MouseDownEvent, _, cx| {
                        cx.stop_propagation();
                    }),
                )
                .on_click(
                    cx.listener(move |this, _: &ClickEvent, _, cx| this.set_language(language, cx)),
                )
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(7.0))
                        .min_w(px(0.0))
                        .child(
                            div()
                                .text_size(px(12.0))
                                .font_family(FONT_SANS)
                                .font_weight(if active {
                                    FontWeight::SEMIBOLD
                                } else {
                                    FontWeight::NORMAL
                                })
                                .text_color(rgb(if active { theme.text } else { theme.text_muted }))
                                .child(language.label(lang)),
                        )
                        .when(is_system, |this| {
                            this.child(
                                div()
                                    .text_size(px(10.0))
                                    .font_family(FONT_SANS)
                                    .text_color(rgb(theme.text_faint))
                                    .child(format!("· {}", lang.native_name())),
                            )
                        }),
                )
                .when(active, |this| {
                    this.child(icon_c(icons::CHECK, 13.0, rgb(theme.accent)))
                });
            language_menu = language_menu.child(row);
        }
        let language_menu = div().flex().justify_end().w_full().pt(px(6.0)).child(
            language_menu.relative().with_animation(
                ("language-menu", language_menu_key),
                Animation::new(Duration::from_millis(180)).with_easing(ease_out_quint()),
                |el, t| el.opacity(t).top(px(-6.0 * (1.0 - t))),
            ),
        );
        let language_row = div()
            .flex()
            .flex_col()
            .w_full()
            .px(px(14.0))
            .py(px(10.0))
            .border_b_1()
            .border_color(rgb(theme.border))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_center()
                    .justify_between()
                    .gap(px(16.0))
                    .w_full()
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(2.0))
                            .flex_1()
                            .min_w(px(0.0))
                            .child(
                                div()
                                    .text_size(px(12.5))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(rgb(theme.text))
                                    .child(lang.t("Language")),
                            )
                            .child(
                                div()
                                    .text_size(px(10.5))
                                    .line_height(relative(1.45))
                                    .font_family(FONT_SANS)
                                    .text_color(rgb(theme.text_muted))
                                    .child(lang.t(
                                        "Interface language. Follow the Windows display language, or set it explicitly.",
                                    )),
                            ),
                    )
                    .child(language_trigger),
            )
            .when(language_open, |this| this.child(language_menu));
        let scale_toggle = toggle("toggle-scale", settings.integer_scale, &theme)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_pixel_scale(cx)));
        let ff_options = [2u32, 3, 4, 6];
        let mut ff_control = div()
            .flex()
            .items_center()
            .gap(px(2.0))
            .p(px(2.0))
            .rounded(px(9.0))
            .bg(rgb(theme.bg))
            .border_1()
            .border_color(rgb(theme.border));
        for speed in ff_options {
            let active = settings.fast_forward_speed == speed;
            ff_control = ff_control.child(
                segment(
                    ("ff-speed", speed as usize),
                    if speed == 2 {
                        "2×"
                    } else if speed == 3 {
                        "3×"
                    } else if speed == 4 {
                        "4×"
                    } else {
                        "6×"
                    },
                    active,
                    &theme,
                )
                .on_click(
                    cx.listener(move |this, _: &ClickEvent, _, cx| this.set_ff_speed(speed, cx)),
                ),
            );
        }
        let appearance = settings_card(&theme)
            .child(card_header(&theme, icons::SUN, lang.t("Appearance"), lang.t("Theme, pixels and fast-forward")))
            .child(setting_row(&theme, lang.t("Theme"), lang.t("Dark is tuned for low-light sessions; Light keeps things airy."), theme_control, false))
            .child(language_row)
            .child(setting_row(&theme, lang.t("Pixel-perfect scaling"), lang.t("Integer-scale the game canvas with nearest-neighbour pixels. Turn off to fill the stage."), scale_toggle, false))
            .child(setting_row(&theme, lang.t("Fast-forward speed"), lang.t("How fast holding Tab runs the game above normal speed."), ff_control, true));

        // Audio
        let audio_toggle = toggle("toggle-audio", settings.audio_enabled, &theme)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_audio_enabled(cx)));
        let mute_toggle = toggle("toggle-mute", settings.muted, &theme)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_mute(cx)));
        let mut volume_bar = div().flex().items_center().gap(px(2.0)).h(px(22.0));
        let filled = (volume * 10.0).ceil() as usize;
        for i in 0..10 {
            volume_bar = volume_bar.child(div().w(px(11.0)).h(px(4.0)).rounded_full().bg(
                if i < filled && settings.audio_enabled && !settings.muted {
                    rgb(theme.accent)
                } else {
                    rgb(theme.border_strong)
                },
            ));
        }
        let volume_minus = div()
            .id("volume-minus")
            .flex()
            .items_center()
            .justify_center()
            .size(px(26.0))
            .rounded(px(7.0))
            .bg(rgb(theme.bg))
            .border_1()
            .border_color(rgb(theme.border))
            .text_color(rgb(theme.text_muted))
            .cursor_pointer()
            .hover(|style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text))
            })
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.adjust_volume(-0.05, cx)))
            .child(icon_c(icons::MINUS, 12.0, rgb(theme.text_muted)));
        let volume_plus = div()
            .id("volume-plus")
            .flex()
            .items_center()
            .justify_center()
            .size(px(26.0))
            .rounded(px(7.0))
            .bg(rgb(theme.bg))
            .border_1()
            .border_color(rgb(theme.border))
            .text_color(rgb(theme.text_muted))
            .cursor_pointer()
            .hover(|style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text))
            })
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.adjust_volume(0.05, cx)))
            .child(icon_c(icons::PLUS, 12.0, rgb(theme.text_muted)));
        let volume_control = div()
            .flex()
            .items_center()
            .gap(px(6.0))
            .child(volume_minus)
            .child(volume_bar)
            .child(
                div()
                    .w(px(34.0))
                    .text_size(px(10.5))
                    .font_family(FONT_MONO)
                    .text_color(rgb(theme.text_muted))
                    .text_right()
                    .child(format!("{volume_percent}%")),
            )
            .child(volume_plus);
        let audio_status = if let Some(err) = &audio_error {
            i18n::tf(
                lang,
                "Audio device unavailable ({0}). The game still runs silently.",
                &[err],
            )
        } else if !audio_available {
            lang.t("No audio device found. The game still runs silently.")
                .to_string()
        } else {
            i18n::tf(
                lang,
                "Output device is ready at {0} Hz stereo.",
                &[&self.audio.sample_rate().to_string()],
            )
        };
        let audio = settings_card(&theme)
            .child(card_header(
                &theme,
                icons::VOLUME,
                lang.t("Audio"),
                lang.t("Playback and volume"),
            ))
            .child(setting_row(
                &theme,
                lang.t("Audio output"),
                audio_status,
                audio_toggle,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Mute"),
                lang.t("Silence audio without changing the volume level."),
                mute_toggle,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Volume"),
                lang.t("Master volume for emulated sound. You can also use the − and + buttons."),
                volume_control,
                true,
            ));

        // Controls
        let mut controls_card = settings_card(&theme).child(card_header(
            &theme,
            icons::KEYBOARD,
            lang.t("Controls"),
            lang.t("Click a binding, then press a key · Esc cancels"),
        ));
        controls_card = controls_card.child(
            div()
                .flex()
                .flex_col()
                .gap(px(8.0))
                .px(px(14.0))
                .pt(px(4.0))
                .pb(px(14.0))
                .w_full()
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .flex_wrap()
                        .gap(px(10.0))
                        .w_full()
                        .children(binding_rows(&theme, lang, &settings.keymap, rebind, bind_w, cx)),
                )
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_between()
                        .gap(px(10.0))
                        .mt(px(2.0))
                        .child(
                            div()
                                .text_size(px(10.5))
                                .font_family(FONT_SANS)
                                .text_color(rgb(theme.text_faint))
                                .child(lang.t("Bindings are stored in settings.json. Keys already in use are swapped automatically.")),
                        )
                        .child(
                            div()
                                .id("reset-keymap")
                                .flex()
                                .items_center()
                                .gap(px(6.0))
                                .h(px(28.0))
                                .px(px(9.0))
                                .rounded(px(8.0))
                                .flex_none()
                                .border_1()
                                .border_color(rgb(theme.border))
                                .text_color(rgb(theme.text_muted))
                                .text_size(px(11.0))
                                .font_family(FONT_SANS)
                                .cursor_pointer()
                                .hover(|style| style.bg(rgb(theme.surface_hover)).text_color(rgb(theme.text)))
                                .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.reset_keymap(cx)))
                                .child(icon_c(icons::REFRESH, 12.0, rgb(theme.text_muted)))
                                .child(lang.t("Reset to defaults")),
                        ),
                ),
        );

        // App shortcuts
        let shortcut = |key: &'static str, label: &'static str| {
            div()
                .flex()
                .items_center()
                .gap(px(7.0))
                .child(keycap(&theme, key))
                .child(
                    div()
                        .text_size(px(11.0))
                        .font_family(FONT_SANS)
                        .text_color(rgb(theme.text_muted))
                        .child(label),
                )
        };
        let shortcuts = settings_card(&theme)
            .child(card_header(
                &theme,
                icons::SPARKLES,
                lang.t("App shortcuts"),
                lang.t("Fixed for now"),
            ))
            .child(
                div()
                    .flex()
                    .flex_row()
                    .flex_wrap()
                    .gap_x(px(18.0))
                    .gap_y(px(9.0))
                    .px(px(14.0))
                    .pb(px(14.0))
                    .pt(px(2.0))
                    .w_full()
                    .child(shortcut("Ctrl O", lang.t("Open ROM")))
                    .child(shortcut("Space", lang.t("Pause / resume")))
                    .child(shortcut("F12", lang.t("Screenshot to PNG")))
                    .child(shortcut("Tab", lang.t("Fast-forward while held")))
                    .child(shortcut("F5", lang.t("Save slot 1")))
                    .child(shortcut("F9", lang.t("Load slot 1")))
                    .child(shortcut("Ctrl R", lang.t("Reset console")))
                    .child(shortcut("F11", lang.t("Fullscreen")))
                    .child(shortcut("Ctrl ,", lang.t("Open settings"))),
            );

        // Library folders
        let mut folders_card = settings_card(&theme).child(
            div()
                .flex()
                .items_center()
                .justify_between()
                .w_full()
                .child(card_header(
                    &theme,
                    icons::FOLDER,
                    lang.t("Library folders"),
                    lang.t("Scanned for .gb, .gbc and .gba files"),
                )),
        );
        if library_dirs.is_empty() {
            folders_card = folders_card.child(
                div()
                    .px(px(14.0))
                    .pb(px(14.0))
                    .pt(px(2.0))
                    .text_size(px(11.0))
                    .font_family(FONT_SANS)
                    .text_color(rgb(theme.text_faint))
                    .child(lang.t("No folders yet. Add one to build your library.")),
            );
        } else {
            let mut list = div().flex().flex_col().w_full().px(px(14.0)).pb(px(10.0));
            for (index, dir) in library_dirs.iter().enumerate() {
                let label = crate::app::display_path(dir);
                let del_path = dir.clone();
                let del_btn = div()
                    .id(("remove-lib", index))
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(26.0))
                    .rounded(px(7.0))
                    .text_color(rgb(theme.text_faint))
                    .cursor_pointer()
                    .hover(|style| {
                        style
                            .bg(rgb(theme.danger_soft))
                            .text_color(rgb(theme.danger))
                    })
                    .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
                        this.remove_library_dir(&del_path, cx)
                    }))
                    .child(icon_c(icons::TRASH, 13.0, rgb(theme.text_faint)));
                list = list.child(
                    div()
                        .id(("lib-row", index))
                        .flex()
                        .items_center()
                        .gap(px(9.0))
                        .h(px(38.0))
                        .px(px(8.0))
                        .rounded(px(9.0))
                        .hover(|style| style.bg(rgb(theme.surface_hover)))
                        .child(icon_c(icons::FOLDER, 14.0, rgb(theme.text_muted)))
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .text_size(px(11.0))
                                .font_family(FONT_MONO)
                                .text_color(rgb(theme.text_muted))
                                .overflow_hidden()
                                .text_ellipsis()
                                .child(label),
                        )
                        .child(del_btn),
                );
            }
            folders_card = folders_card.child(list);
        }
        folders_card = folders_card.child(
            div()
                .flex()
                .items_center()
                .gap(px(8.0))
                .px(px(14.0))
                .pb(px(14.0))
                .child(
                    div()
                        .id("settings-add-folder")
                        .flex()
                        .items_center()
                        .gap(px(7.0))
                        .h(px(30.0))
                        .px(px(10.0))
                        .rounded(px(8.0))
                        .bg(rgb(theme.primary))
                        .text_color(rgb(theme.primary_text))
                        .text_size(px(11.0))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::SEMIBOLD)
                        .cursor_pointer()
                        .hover(|style| style.bg(rgb(theme.primary_hover)))
                        .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                            this.open_browser(BrowserMode::AddFolder, cx)
                        }))
                        .child(icon_c(icons::PLUS, 12.0, rgb(theme.primary_text)))
                        .child(lang.t("Add folder")),
                )
                .child(
                    div()
                        .id("settings-rescan")
                        .flex()
                        .items_center()
                        .gap(px(7.0))
                        .h(px(30.0))
                        .px(px(10.0))
                        .rounded(px(8.0))
                        .bg(rgb(theme.surface))
                        .border_1()
                        .border_color(rgb(theme.border))
                        .text_color(rgb(theme.text))
                        .text_size(px(11.0))
                        .font_family(FONT_SANS)
                        .cursor_pointer()
                        .hover(|style| style.bg(rgb(theme.surface_hover)))
                        .on_click(
                            cx.listener(|this, _: &ClickEvent, _, cx| this.rescan_library(cx)),
                        )
                        .child(icon_c(icons::REFRESH, 12.0, rgb(theme.text)))
                        .child(lang.t("Rescan library")),
                ),
        );

        // About
        let core_label = match &core_info {
            Ok(info) => format!("Miyu {} · C ABI {}", info.version, info.abi),
            Err(err) => i18n::tf(lang, "Unavailable · {0}", &[err]),
        };
        let core_color = if core_info.is_ok() {
            theme.text_muted
        } else {
            theme.danger
        };
        let dll_label = dll_path
            .as_ref()
            .map(|p| p.display().to_string())
            .unwrap_or_else(|| lang.t("miyu.dll not found").to_string());
        let about = settings_card(&theme)
            .child(card_header(&theme, icons::INFO, lang.t("About"), ""))
            .child(setting_row(
                &theme,
                lang.t("Miyu Desktop"),
                lang.t("A native, calm frontend for the Miyu emulator."),
                div()
                    .text_size(px(10.5))
                    .font_family(FONT_MONO)
                    .text_color(rgb(theme.text_muted))
                    .child("v0.1.0"),
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Emulation core"),
                lang.t("Loaded at runtime through the versioned C ABI."),
                div()
                    .text_size(px(10.5))
                    .font_family(FONT_MONO)
                    .text_color(rgb(core_color))
                    .child(core_label),
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Core library"),
                lang.t("Override with the MIYU_DLL environment variable if needed."),
                div()
                    .max_w(px(360.0))
                    .overflow_hidden()
                    .text_ellipsis()
                    .text_size(px(10.0))
                    .font_family(FONT_MONO)
                    .text_color(rgb(theme.text_faint))
                    .child(dll_label),
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Interface"),
                lang.t("GPUI 0.3 on Windows · dark and light themes."),
                div()
                    .text_size(px(10.5))
                    .font_family(FONT_MONO)
                    .text_color(rgb(theme.text_faint))
                    .child("GPUI 0.3"),
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Fonts"),
                lang.t("HarmonyOS Sans Fonts are used in this application (© Huawei Device Co., Ltd., HarmonyOS Sans Fonts License Agreement). Maple Mono © 2022 The Maple Mono Project Authors (SIL OFL 1.1)."),
                div(),
                true,
            ));

        let content = div()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .w_full()
            .max_w(px(max_inner))
            .child(header)
            .child(appearance)
            .child(audio)
            .child(controls_card)
            .child(shortcuts)
            .child(folders_card)
            .child(about);

        div()
            .id("settings-scroll")
            .flex()
            .flex_col()
            .items_center()
            .flex_1()
            .min_h(px(0.0))
            .w_full()
            .h_full()
            .overflow_y_scroll()
            .px(px(MAIN_PAD_X))
            .pt(px(24.0))
            .pb(px(28.0))
            .child(content)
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
    for button in order {
        let waiting = rebind == Some(button);
        let key = pretty_key(keymap.get(button));
        let fg = if waiting { theme.accent } else { theme.text };
        let border = if waiting { theme.accent } else { theme.border };
        let hover_bg = theme.surface_hover;
        let right: AnyElement = if waiting {
            div()
                .text_size(px(10.0))
                .font_family(FONT_MONO)
                .text_color(rgb(theme.accent))
                .child(lang.t("Press a key…"))
                .into_any_element()
        } else {
            keycap(theme, key).into_any_element()
        };
        rows.push(
            div()
                .id(("binding", button as usize))
                .flex()
                .items_center()
                .justify_between()
                .gap(px(8.0))
                .w(px(width))
                .h(px(38.0))
                .px(px(10.0))
                .rounded(px(9.0))
                .bg(rgb(if waiting { theme.accent_soft } else { theme.bg }))
                .border_1()
                .border_color(rgb(border))
                .cursor_pointer()
                .hover(move |style| style.bg(rgb(hover_bg)))
                .on_click(
                    cx.listener(move |this, _: &ClickEvent, _, cx| this.begin_rebind(button, cx)),
                )
                .child(
                    div()
                        .text_size(px(11.5))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgb(fg))
                        .child(i18n::button_label(lang, button)),
                )
                .child(right)
                .into_any_element(),
        );
    }
    rows
}
