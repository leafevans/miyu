// SPDX-License-Identifier: MPL-2.0
//! Game view: pixel-perfect stage, session stats, save states and controls.

use gpui::prelude::*;
use gpui::{
    AnyElement, ClickEvent, Context, Div, FontWeight, ImageSource, IntoElement, ObjectFit,
    ParentElement, Styled, Window, div, img, px, relative, rgb, rgba,
};

use crate::app::{
    AppView, MAIN_PAD_BOTTOM, MAIN_PAD_TOP, MAIN_PAD_X, PLAYER_GAP, PLAYER_HEADER_GAP,
    PLAYER_HEADER_HEIGHT, PLAYER_PANEL_WIDTH, PLAYER_STAGE_PAD, Page, SIDEBAR_WIDTH,
    TITLEBAR_HEIGHT,
};
use crate::components::{keycap, platform_badge, section_label, status_dot};
use crate::i18n;
use crate::icons::{self, icon_c};
use crate::library::GameInfo;
use crate::settings::{GameButton, pretty_key};
use crate::theme::{FONT_MONO, FONT_SANS, Theme};

fn panel_card(theme: &Theme) -> Div {
    div()
        .flex()
        .flex_col()
        .gap(px(6.0))
        .w_full()
        .p(px(10.0))
        .rounded(px(14.0))
        .bg(rgb(theme.surface))
        .border_1()
        .border_color(rgb(theme.border))
}

fn stat_cell(theme: &Theme, label: &'static str, value: String) -> Div {
    div()
        .flex()
        .flex_col()
        .gap(px(2.0))
        .w(px(117.0))
        .px(px(9.0))
        .py(px(5.0))
        .rounded(px(9.0))
        .bg(rgb(theme.bg))
        .border_1()
        .border_color(rgb(theme.border))
        .child(
            div()
                .text_size(px(8.5))
                .font_family(FONT_MONO)
                .text_color(rgb(theme.text_faint))
                .child(label),
        )
        .child(
            div()
                .text_size(px(12.5))
                .font_family(FONT_MONO)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(rgb(theme.text))
                .child(value),
        )
}

impl AppView {
    pub(crate) fn render_player(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let theme = self.theme();
        let lang = self.lang;
        let vp = window.viewport_size();
        let avail_w = (f32::from(vp.width)
            - SIDEBAR_WIDTH
            - 2.0 * MAIN_PAD_X
            - PLAYER_PANEL_WIDTH
            - PLAYER_GAP
            - 2.0 * PLAYER_STAGE_PAD)
            .max(160.0);
        let avail_h = (f32::from(vp.height)
            - TITLEBAR_HEIGHT
            - MAIN_PAD_TOP
            - MAIN_PAD_BOTTOM
            - PLAYER_HEADER_HEIGHT
            - PLAYER_HEADER_GAP
            - 2.0 * PLAYER_STAGE_PAD)
            .max(120.0);
        self.viewport_avail = (avail_w, avail_h);

        let info: GameInfo = match self.current_game() {
            Some(info) => info.clone(),
            None => return div().into_any_element(),
        };
        let filename = info
            .path
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_default();
        let playing = self.playing;
        let fast_forward = self.fast_forward;
        let speed = self.settings.fast_forward_speed.max(2);
        let frame_image = self.frame_image.clone();
        let display_size = self.frame_display_size;
        let fps = self.stats.fps;
        let frame_ms = self.stats.frame_ms;
        let frames = self.stats.frames;
        let slots = self.slots;

        // Header
        let title_row = div()
            .flex()
            .items_center()
            .gap(px(8.0))
            .child(platform_badge(&theme, info.platform))
            .child(
                div()
                    .text_size(px(20.0))
                    .line_height(relative(1.15))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::BOLD)
                    .text_color(rgb(theme.text))
                    .overflow_hidden()
                    .text_ellipsis()
                    .child(info.title.clone()),
            )
            .when_some(info.game_code.clone(), |this, code| {
                this.child(
                    div()
                        .px(px(6.0))
                        .py(px(1.5))
                        .rounded(px(5.0))
                        .bg(rgb(theme.surface))
                        .border_1()
                        .border_color(rgb(theme.border))
                        .text_size(px(9.0))
                        .font_family(FONT_MONO)
                        .text_color(rgb(theme.text_faint))
                        .child(code),
                )
            });

        let dims = self
            .session
            .as_ref()
            .map(|session| (session.width(), session.height()))
            .unwrap_or((0, 0));
        let meta_row = div()
            .flex()
            .items_center()
            .gap(px(7.0))
            .mt(px(5.0))
            .text_size(px(10.5))
            .font_family(FONT_MONO)
            .text_color(rgb(theme.text_faint))
            .child(filename)
            .child(div().size(px(2.5)).rounded_full().bg(rgb(theme.text_faint)))
            .child(info.platform.long())
            .when(dims.0 > 0 && dims.1 > 0, |this| {
                this.child(div().size(px(2.5)).rounded_full().bg(rgb(theme.text_faint)))
                    .child(format!("{}×{}", dims.0, dims.1))
            });

        let pause_icon = if playing { icons::PAUSE } else { icons::PLAY };
        let pause_label = if playing {
            lang.t("Pause")
        } else {
            lang.t("Resume")
        };
        let pause_button = div()
            .id("player-pause")
            .flex()
            .items_center()
            .gap(px(7.0))
            .h(px(32.0))
            .px(px(12.0))
            .rounded(px(9.0))
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .text_size(px(12.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::SEMIBOLD)
            .cursor_pointer()
            .hover(|style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.88))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_pause(cx)))
            .child(icon_c(pause_icon, 12.0, rgb(theme.primary_text)))
            .child(pause_label);

        let reset_button = div()
            .id("player-reset")
            .flex()
            .items_center()
            .gap(px(7.0))
            .h(px(32.0))
            .px(px(11.0))
            .rounded(px(9.0))
            .bg(rgb(theme.surface))
            .border_1()
            .border_color(rgb(theme.border))
            .text_color(rgb(theme.text))
            .text_size(px(12.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::MEDIUM)
            .cursor_pointer()
            .hover(|style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .border_color(rgb(theme.border_strong))
            })
            .active(|style| style.opacity(0.8))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.reset_game(cx)))
            .child(icon_c(icons::RESET, 13.0, rgb(theme.text)))
            .child(lang.t("Reset"));

        let mut header_right = div().flex().items_center().gap(px(8.0)).flex_none();
        if fast_forward && playing {
            header_right = header_right.child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(5.0))
                    .h(px(24.0))
                    .px(px(8.0))
                    .rounded_full()
                    .bg(rgb(theme.accent_soft))
                    .text_color(rgb(theme.accent))
                    .font_family(FONT_MONO)
                    .text_size(px(10.0))
                    .child(i18n::tf(lang, "FF {0}", &[&format!("{speed}×")])),
            );
        }
        header_right = header_right.child(pause_button).child(reset_button);

        let header = div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .gap(px(14.0))
            .h(px(PLAYER_HEADER_HEIGHT))
            .mb(px(PLAYER_HEADER_GAP))
            .w_full()
            .flex_none()
            .child(
                div()
                    .flex()
                    .flex_col()
                    .flex_1()
                    .min_w(px(0.0))
                    .child(title_row)
                    .child(meta_row),
            )
            .child(header_right);

        // Stage
        let stage_content: AnyElement = match frame_image {
            Some(image) if display_size.0 > 0.0 && display_size.1 > 0.0 => div()
                .flex()
                .items_center()
                .justify_center()
                .child(
                    img(ImageSource::Render(image))
                        .w(px(display_size.0))
                        .h(px(display_size.1))
                        .object_fit(ObjectFit::Fill),
                )
                .into_any_element(),
            _ => div()
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(10.0))
                .text_color(rgb(theme.text_faint))
                .child(icon_c(icons::LOGO, 28.0, rgb(theme.accent)))
                .child(
                    div()
                        .text_size(px(11.5))
                        .font_family(FONT_MONO)
                        .child(lang.t("Preparing frame…")),
                )
                .into_any_element(),
        };

        let mut stage = div()
            .id("player-stage")
            .relative()
            .flex()
            .items_center()
            .justify_center()
            .flex_1()
            .min_w(px(0.0))
            .h_full()
            .rounded(px(18.0))
            .bg(rgb(theme.viewport))
            .border_1()
            .border_color(rgb(theme.viewport_border))
            .overflow_hidden()
            .shadow(theme.card_shadow())
            .p(px(PLAYER_STAGE_PAD))
            .child(stage_content);

        if !playing {
            stage = stage.child(
                div()
                    .absolute()
                    .bottom(px(16.0))
                    .left_0()
                    .right_0()
                    .flex()
                    .justify_center()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(7.0))
                            .h(px(30.0))
                            .px(px(12.0))
                            .rounded_full()
                            .bg(rgba(0x0B0B0CD9))
                            .border_1()
                            .border_color(rgba(0xFFFFFF24))
                            .text_color(rgb(0xF4F4F5))
                            .text_size(px(11.0))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::MEDIUM)
                            .child(icon_c(icons::PAUSE, 11.0, rgb(0xF4F4F5)))
                            .child(lang.t("Paused · Space to resume")),
                    ),
            );
        }

        // Session card
        let status_color = if playing { theme.accent } else { theme.warning };
        let status_bg = if playing {
            theme.accent_soft
        } else {
            theme.surface_hover
        };
        let status_text = if playing {
            lang.t("Running")
        } else {
            lang.t("Paused")
        };
        let fps_text = if playing {
            format!("{fps:.1}")
        } else {
            "—".to_string()
        };
        let ms_text = if playing {
            format!("{frame_ms:.2}")
        } else {
            "—".to_string()
        };
        let frames_text = frames.to_string();
        let speed_text = if playing {
            if fast_forward {
                format!("{speed}.0×")
            } else {
                "1.0×".to_string()
            }
        } else {
            "—".to_string()
        };
        let audio_text = if !self.settings.audio_enabled || self.settings.muted {
            lang.t("Muted").to_string()
        } else if self.audio.available() {
            format!("WaveOut · {} kHz", self.audio.sample_rate() / 1000)
        } else {
            lang.t("Audio unavailable").to_string()
        };
        let audio_color =
            if self.settings.audio_enabled && !self.settings.muted && self.audio.available() {
                theme.accent
            } else {
                theme.text_faint
            };

        let session_card = panel_card(&theme)
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .w_full()
                    .child(section_label(&theme, lang.t("SESSION")))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(5.0))
                            .h(px(20.0))
                            .px(px(7.0))
                            .rounded_full()
                            .bg(rgb(status_bg))
                            .child(status_dot(rgb(status_color), 5.0))
                            .child(
                                div()
                                    .text_size(px(9.5))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(rgb(status_color))
                                    .child(status_text),
                            ),
                    ),
            )
            .child(
                div()
                    .flex()
                    .flex_wrap()
                    .gap(px(7.0))
                    .child(stat_cell(&theme, lang.t("FPS"), fps_text))
                    .child(stat_cell(&theme, lang.t("FRAME MS"), ms_text))
                    .child(stat_cell(&theme, lang.t("FRAMES"), frames_text))
                    .child(stat_cell(&theme, lang.t("SPEED"), speed_text)),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.0))
                    .mt(px(1.0))
                    .w_full()
                    .text_color(rgb(audio_color))
                    .child(icon_c(
                        if self.settings.audio_enabled && !self.settings.muted {
                            icons::VOLUME
                        } else {
                            icons::VOLUME_OFF
                        },
                        12.0,
                        rgb(audio_color),
                    ))
                    .child(
                        div()
                            .text_size(px(10.0))
                            .font_family(FONT_MONO)
                            .child(audio_text),
                    ),
            );

        // Save states card
        let mut slots_card = panel_card(&theme).child(
            div()
                .flex()
                .items_center()
                .justify_between()
                .w_full()
                .child(section_label(&theme, lang.t("SAVE STATES")))
                .child(
                    div()
                        .text_size(px(9.0))
                        .font_family(FONT_MONO)
                        .text_color(rgb(theme.text_faint))
                        .child("F5 / F9"),
                ),
        );
        for idx in 0..3 {
            let slot = idx + 1;
            let saved = slots[idx];
            let time_label = match saved {
                Some(ts) => super::rel_time(lang, ts),
                None => lang.t("Empty").to_string(),
            };
            let save_btn = div()
                .id(("save-slot", idx))
                .flex()
                .items_center()
                .justify_center()
                .size(px(26.0))
                .flex_none()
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
                .active(|style| style.opacity(0.75))
                .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| this.save_slot(slot, cx)))
                .child(icon_c(icons::SAVE, 12.0, rgb(theme.text_muted)));
            let load_base = div()
                .id(("load-slot", idx))
                .flex()
                .items_center()
                .justify_center()
                .size(px(26.0))
                .flex_none()
                .rounded(px(7.0))
                .bg(rgb(theme.bg))
                .border_1()
                .border_color(rgb(theme.border))
                .text_color(rgb(if saved.is_some() {
                    theme.text_muted
                } else {
                    theme.text_faint
                }))
                .child(icon_c(
                    icons::LOAD,
                    12.0,
                    rgb(if saved.is_some() {
                        theme.text_muted
                    } else {
                        theme.text_faint
                    }),
                ));
            let load_btn = if saved.is_some() {
                load_base
                    .cursor_pointer()
                    .hover(|style| {
                        style
                            .bg(rgb(theme.surface_hover))
                            .text_color(rgb(theme.text))
                    })
                    .active(|style| style.opacity(0.75))
                    .on_click(cx.listener(move |this, _: &ClickEvent, window, cx| {
                        this.load_slot(slot, window, cx)
                    }))
            } else {
                load_base.opacity(0.4)
            };
            slots_card = slots_card.child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap(px(6.0))
                    .w_full()
                    .h(px(29.0))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(1.0))
                            .child(
                                div()
                                    .text_size(px(11.5))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(rgb(theme.text))
                                    .child(i18n::tf(lang, "Slot {0}", &[&slot.to_string()])),
                            )
                            .child(
                                div()
                                    .text_size(px(9.5))
                                    .font_family(FONT_MONO)
                                    .text_color(rgb(theme.text_faint))
                                    .child(time_label),
                            ),
                    )
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(5.0))
                            .child(save_btn)
                            .child(load_btn),
                    ),
            );
        }

        // Controls card
        let keymap = self.settings.keymap.clone();
        let mut controls_card = panel_card(&theme).child(
            div()
                .flex()
                .items_center()
                .justify_between()
                .w_full()
                .child(section_label(&theme, lang.t("CONTROLS")))
                .child(
                    div()
                        .id("player-edit-controls")
                        .flex()
                        .items_center()
                        .gap(px(3.0))
                        .h(px(20.0))
                        .px(px(5.0))
                        .rounded(px(5.0))
                        .cursor_pointer()
                        .text_color(rgb(theme.text_faint))
                        .text_size(px(10.0))
                        .font_family(FONT_SANS)
                        .hover(|style| {
                            style
                                .bg(rgb(theme.surface_hover))
                                .text_color(rgb(theme.text))
                        })
                        .on_click(cx.listener(|this, _: &ClickEvent, window, cx| {
                            this.go_page(Page::Settings, window, cx)
                        }))
                        .child(lang.t("Edit"))
                        .child(icon_c(icons::CHEVRON_RIGHT, 10.0, rgb(theme.text_faint))),
                ),
        );
        let mut rows: Vec<(&'static str, String)> = vec![
            ("A", pretty_key(keymap.get(GameButton::A))),
            ("B", pretty_key(keymap.get(GameButton::B))),
            ("L", pretty_key(keymap.get(GameButton::L))),
            ("R", pretty_key(keymap.get(GameButton::R))),
            (
                i18n::button_label(lang, GameButton::Start),
                pretty_key(keymap.get(GameButton::Start)),
            ),
            (
                i18n::button_label(lang, GameButton::Select),
                pretty_key(keymap.get(GameButton::Select)),
            ),
        ];
        let dpad = format!(
            "{} {} {} {}",
            pretty_key(keymap.get(GameButton::Up)),
            pretty_key(keymap.get(GameButton::Left)),
            pretty_key(keymap.get(GameButton::Down)),
            pretty_key(keymap.get(GameButton::Right)),
        );
        rows.push(("D-pad", dpad));
        let mut grid = div()
            .flex()
            .flex_wrap()
            .gap_x(px(6.0))
            .gap_y(px(6.0))
            .w_full();
        for (label, key) in rows {
            let label = if label == "D-pad" {
                lang.t("D-pad")
            } else {
                label
            };
            grid = grid.child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap(px(4.0))
                    .w(px(120.0))
                    .h(px(20.0))
                    .child(
                        div()
                            .text_size(px(10.5))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(label),
                    )
                    .child(keycap(&theme, key)),
            );
        }
        controls_card = controls_card.child(grid);

        let mut panel = div()
            .id("player-panel")
            .flex()
            .flex_col()
            .gap(px(8.0))
            .w(px(PLAYER_PANEL_WIDTH))
            .flex_none()
            .h_full()
            .min_h(px(0.0))
            .overflow_y_scroll()
            .child(session_card)
            .child(slots_card)
            .child(controls_card);
        if let Some(error) = self.error.clone() {
            panel = panel.child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.0))
                    .p(px(9.0))
                    .rounded(px(9.0))
                    .bg(rgb(theme.danger_soft))
                    .text_color(rgb(theme.danger))
                    .text_size(px(10.5))
                    .font_family(FONT_SANS)
                    .child(icon_c(icons::ALERT, 13.0, rgb(theme.danger)))
                    .child(div().flex_1().child(error)),
            );
        }

        let body = div()
            .flex()
            .flex_row()
            .flex_1()
            .min_h(px(0.0))
            .w_full()
            .gap(px(PLAYER_GAP))
            .child(stage)
            .child(panel);

        let mut wrapper = div()
            .flex()
            .flex_col()
            .flex_1()
            .min_w(px(0.0))
            .min_h(px(0.0))
            .w_full()
            .h_full()
            .px(px(MAIN_PAD_X))
            .pt(px(MAIN_PAD_TOP))
            .pb(px(MAIN_PAD_BOTTOM))
            .child(header);
        if let Some(note) = self.stats.last_error.clone() {
            wrapper = wrapper.child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.0))
                    .mb(px(8.0))
                    .text_size(px(10.5))
                    .text_color(rgb(theme.text_faint))
                    .child(icon_c(icons::INFO, 12.0, rgb(theme.text_faint)))
                    .child(note),
            );
        }
        wrapper.child(body).into_any_element()
    }
}
