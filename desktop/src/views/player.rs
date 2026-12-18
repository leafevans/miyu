// SPDX-License-Identifier: MPL-2.0
//! Game view: pixel-perfect stage, clickable fast-forward toolbar, session
//! stats, save states and controls.

use std::time::Duration;

use gpui::prelude::*;
use gpui::{
    Animation, AnimationExt as _, AnyElement, ClickEvent, Context, Div, FontWeight, ImageSource,
    IntoElement, ObjectFit, ParentElement, Styled, Window, div, ease_out_quint, img, px, relative,
    rgb, rgba,
};

use crate::app::{
    AppView, FAST_FORWARD_SPEEDS, MAIN_PAD_BOTTOM, MAIN_PAD_TOP, MAIN_PAD_X, PLAYER_GAP,
    PLAYER_HEADER_GAP, PLAYER_HEADER_HEIGHT, PLAYER_PANEL_WIDTH, PLAYER_STAGE_PAD, Page,
    SIDEBAR_WIDTH, TITLEBAR_HEIGHT, effective_speed,
};
use crate::i18n;
use crate::icons::{self, icon_c};
use crate::library::{GameInfo, Platform};
use crate::settings::{GameButton, pretty_key};
use crate::theme::{FONT_MONO, FONT_SANS, Theme};

/// Horizontal padding inside a player panel card.
const CARD_PAD: f32 = 10.0;
/// Vertical gap between the pieces inside a player panel card.
const CARD_GAP: f32 = 5.0;
/// Player chrome changes are crisp: at most 120 ms, and only on the control
/// that changed. Nothing loops or pulses while the emulator is running.
const CONTROL_MOTION_MS: u64 = 120;

fn panel_card(theme: &Theme) -> Div {
    div()
        .flex()
        .flex_col()
        .gap(px(CARD_GAP))
        .w_full()
        .p(px(CARD_PAD))
        .rounded(px(14.0))
        .bg(rgb(theme.surface))
        .border_1()
        .border_color(rgb(theme.border))
}

/// In-panel section heading: larger than an eyebrow and in the primary text
/// colour so "SESSION", "SAVE STATES" and "CONTROLS" read as real structure.
fn panel_heading(theme: &Theme, label: &'static str) -> Div {
    div()
        .text_size(px(13.5))
        .line_height(relative(1.2))
        .font_family(FONT_SANS)
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(rgb(theme.text))
        .child(label)
}

fn platform_badge(theme: &Theme, platform: Platform) -> Div {
    let (fg, bg) = theme.platform_tint(platform);
    div()
        .flex()
        .items_center()
        .justify_center()
        .flex_none()
        .h(px(22.0))
        .px(px(8.0))
        .rounded(px(6.0))
        .bg(bg)
        .text_color(fg)
        .font_family(FONT_MONO)
        .font_weight(FontWeight::SEMIBOLD)
        .text_size(px(12.0))
        .line_height(relative(1.0))
        .child(platform.short())
}

fn meta_dot(theme: &Theme) -> Div {
    div()
        .size(px(3.0))
        .rounded_full()
        .bg(rgb(theme.text_faint))
        .flex_none()
}

fn stat_cell(
    theme: &Theme,
    label: &'static str,
    value: String,
    width: f32,
    value_color: u32,
) -> Div {
    div()
        .flex()
        .flex_col()
        .gap(px(2.0))
        .w(px(width))
        .px(px(9.0))
        .py(px(4.0))
        .rounded(px(10.0))
        .bg(rgb(theme.bg))
        .border_1()
        .border_color(rgb(theme.border))
        .child(
            div()
                .text_size(px(12.0))
                .line_height(relative(1.15))
                .font_family(FONT_MONO)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(rgb(theme.text_muted))
                .child(label),
        )
        .child(
            div()
                .text_size(px(17.0))
                .line_height(relative(1.1))
                .font_family(FONT_MONO)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(rgb(value_color))
                .child(value),
        )
}

fn keycap(theme: &Theme, label: String) -> Div {
    div()
        .flex()
        .items_center()
        .justify_center()
        .flex_none()
        .h(px(22.0))
        .min_w(px(22.0))
        .px(px(6.0))
        .rounded(px(6.0))
        .bg(rgb(theme.bg))
        .border_1()
        .border_color(rgb(theme.border))
        .text_color(rgb(theme.text_muted))
        .font_family(FONT_MONO)
        .font_weight(FontWeight::MEDIUM)
        .text_size(px(12.0))
        .line_height(relative(1.0))
        .child(label)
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
        let content_w = f32::from(vp.width) - SIDEBAR_WIDTH - 2.0 * MAIN_PAD_X;
        let avail_w =
            (content_w - PLAYER_PANEL_WIDTH - PLAYER_GAP - 2.0 * PLAYER_STAGE_PAD).max(160.0);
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
        let fast_forward = self.fast_forward.is_active();
        let tab_held = self.fast_forward.is_tab_held();
        let speed = self.settings.fast_forward_speed.clamp(2, 8);
        let frame_image = self.frame_image.clone();
        let display_size = self.frame_display_size;
        let fps = self.stats.fps;
        let frame_ms = self.stats.frame_ms;
        let frames = self.stats.frames;
        let slots = self.slots;

        // Two equal columns inside a card: stat cells and key-binding rows use
        // separate widths so each grid fills the card inner width exactly.
        // Account for the card's 1 px border on both sides so the second column
        // never wraps onto its own line.
        let card_inner_w = PLAYER_PANEL_WIDTH - 2.0 * CARD_PAD - 2.0;
        let stat_w = (card_inner_w - 6.0) / 2.0;
        let row_w = (card_inner_w - 8.0) / 2.0;

        // ---- Header row 1: title + session actions -------------------------

        let title_row = div()
            .flex()
            .items_center()
            .gap(px(10.0))
            .min_w(px(0.0))
            .child(platform_badge(&theme, info.platform))
            .child(
                div()
                    .min_w(px(0.0))
                    .text_size(px(23.0))
                    .line_height(relative(1.12))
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
                        .flex_none()
                        .px(px(7.0))
                        .py(px(2.0))
                        .rounded(px(6.0))
                        .bg(rgb(theme.surface))
                        .border_1()
                        .border_color(rgb(theme.border))
                        .text_size(px(12.0))
                        .line_height(relative(1.2))
                        .font_family(FONT_MONO)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgb(theme.text_muted))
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
            .gap(px(8.0))
            .mt(px(5.0))
            .min_w(px(0.0))
            .overflow_hidden()
            .text_size(px(12.5))
            .line_height(relative(1.25))
            .font_family(FONT_MONO)
            .text_color(rgb(theme.text_muted))
            .child(
                div()
                    .min_w(px(0.0))
                    .overflow_hidden()
                    .text_ellipsis()
                    .child(filename),
            )
            .child(
                // Keep the dots, platform and resolution on one line; the
                // filename to the left absorbs any narrowing with an ellipsis.
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.0))
                    .flex_none()
                    .child(meta_dot(&theme))
                    .child(info.platform.long())
                    .when(dims.0 > 0 && dims.1 > 0, |this| {
                        this.child(meta_dot(&theme))
                            .child(format!("{}×{}", dims.0, dims.1))
                    }),
            );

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
            .gap(px(8.0))
            .h(px(36.0))
            .px(px(15.0))
            .rounded(px(10.0))
            .bg(rgb(theme.primary))
            .text_color(rgb(theme.primary_text))
            .text_size(px(14.0))
            .line_height(relative(1.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::SEMIBOLD)
            .cursor_pointer()
            .hover(move |style| style.bg(rgb(theme.primary_hover)))
            .active(|style| style.opacity(0.88))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_pause(cx)))
            .child(icon_c(pause_icon, 14.0, rgb(theme.primary_text)))
            .child(pause_label);

        let reset_button = div()
            .id("player-reset")
            .flex()
            .items_center()
            .gap(px(7.0))
            .h(px(36.0))
            .px(px(14.0))
            .rounded(px(10.0))
            .bg(rgb(theme.surface))
            .border_1()
            .border_color(rgb(theme.border_strong))
            .text_color(rgb(theme.text))
            .text_size(px(14.0))
            .line_height(relative(1.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::MEDIUM)
            .cursor_pointer()
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .border_color(rgb(theme.border_strong))
            })
            .active(|style| style.opacity(0.82))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.reset_game(cx)))
            .child(icon_c(icons::RESET, 15.0, rgb(theme.text)))
            .child(lang.t("Reset"));

        let header_left = div()
            .flex()
            .flex_col()
            .flex_1()
            .min_w(px(0.0))
            .overflow_hidden()
            .child(title_row)
            .child(meta_row);
        let header_actions = div()
            .flex()
            .items_center()
            .gap(px(8.0))
            .flex_none()
            .child(pause_button)
            .child(reset_button);
        let header_top = div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .gap(px(16.0))
            .w_full()
            .child(header_left)
            .child(header_actions);

        // ---- Header row 2: clickable fast-forward + speed selector ---------

        // The toggle is a real button: accent fill, inverted speed badge and a
        // live badge on the stage when active. Clicking it latches fast-forward
        // on/off; holding Tab lights the same control without latching.
        let ff_bg = if fast_forward {
            theme.accent
        } else {
            theme.surface
        };
        let ff_fg = if fast_forward {
            theme.accent_text
        } else {
            theme.text
        };
        let ff_border = if fast_forward {
            theme.accent
        } else {
            theme.border_strong
        };
        let ff_pill_bg = if fast_forward {
            theme.accent_text
        } else {
            theme.accent_soft
        };
        let ff_pill_fg = if fast_forward {
            theme.accent
        } else {
            theme.accent
        };
        let ff_button = div()
            .id("player-ff-toggle")
            .relative()
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(38.0))
            .px(px(13.0))
            .rounded(px(11.0))
            .bg(rgb(ff_bg))
            .border_1()
            .border_color(rgb(ff_border))
            .text_color(rgb(ff_fg))
            .text_size(px(14.0))
            .line_height(relative(1.0))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::SEMIBOLD)
            .cursor_pointer()
            .hover(move |style| {
                if fast_forward {
                    style.opacity(0.92)
                } else {
                    style
                        .bg(rgb(theme.surface_hover))
                        .border_color(rgb(theme.border_strong))
                }
            })
            .active(|style| style.opacity(0.82))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_fast_forward(cx)))
            .child(icon_c(icons::FAST_FORWARD, 16.0, rgb(ff_fg)))
            .child(lang.t("Fast-forward"))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .h(px(22.0))
                    .px(px(7.0))
                    .rounded(px(6.0))
                    .bg(rgb(ff_pill_bg))
                    .text_color(rgb(ff_pill_fg))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(12.5))
                    .line_height(relative(1.0))
                    .child(format!("{speed}×")),
            )
            .with_animation(
                (
                    "player-ff-pulse",
                    if fast_forward { 1usize } else { 0usize },
                ),
                Animation::new(Duration::from_millis(CONTROL_MOTION_MS))
                    .with_easing(ease_out_quint()),
                |el, t| el.opacity(0.72 + 0.28 * t).top(px(1.5 * (1.0 - t))),
            );

        let mut speed_control = div()
            .flex()
            .items_center()
            .gap(px(2.0))
            .p(px(3.0))
            .h(px(38.0))
            .flex_none()
            .rounded(px(11.0))
            .bg(rgb(theme.bg))
            .border_1()
            .border_color(rgb(theme.border));
        for option in FAST_FORWARD_SPEEDS {
            let selected = option == speed;
            let segment = div()
                .id(("player-ff-speed", option as usize))
                .flex()
                .items_center()
                .justify_center()
                .h(px(30.0))
                .min_w(px(42.0))
                .px(px(8.0))
                .rounded(px(8.0))
                .bg(if selected {
                    rgb(theme.accent_soft)
                } else {
                    rgba(0x00000000)
                })
                .border_1()
                .border_color(if selected {
                    rgb(theme.accent)
                } else {
                    rgba(0x00000000)
                })
                .text_color(rgb(if selected {
                    theme.accent
                } else {
                    theme.text_muted
                }))
                .font_family(FONT_MONO)
                .font_weight(if selected {
                    FontWeight::SEMIBOLD
                } else {
                    FontWeight::MEDIUM
                })
                .text_size(px(13.5))
                .line_height(relative(1.0))
                .cursor_pointer()
                .hover(move |style| {
                    if selected {
                        style.opacity(0.92)
                    } else {
                        style
                            .bg(rgb(theme.surface_hover))
                            .text_color(rgb(theme.text))
                    }
                })
                .active(|style| style.opacity(0.78))
                .on_click(
                    cx.listener(move |this, _: &ClickEvent, _, cx| this.set_ff_speed(option, cx)),
                )
                .child(format!("{option}×"))
                .with_animation(
                    (
                        "player-ff-segment",
                        option as usize * 2 + if selected { 1 } else { 0 },
                    ),
                    Animation::new(Duration::from_millis(CONTROL_MOTION_MS))
                        .with_easing(ease_out_quint()),
                    |el, t| el.opacity(0.74 + 0.26 * t),
                );
            speed_control = speed_control.child(segment);
        }

        let hint_fg = if tab_held {
            theme.accent
        } else {
            theme.text_muted
        };
        let hint = div()
            .flex()
            .items_center()
            .gap(px(6.0))
            .flex_none()
            .text_size(px(12.5))
            .line_height(relative(1.2))
            .font_family(FONT_SANS)
            .font_weight(FontWeight::MEDIUM)
            .text_color(rgb(hint_fg))
            .child(icon_c(
                icons::KEYBOARD,
                14.0,
                rgb(if tab_held {
                    theme.accent
                } else {
                    theme.text_faint
                }),
            ))
            .child(lang.t("Click to toggle · Hold Tab"));

        let mut toolbar = div()
            .flex()
            .items_center()
            .gap(px(10.0))
            .w_full()
            .h(px(38.0))
            .child(ff_button)
            .child(
                div()
                    .flex_none()
                    .text_size(px(13.0))
                    .line_height(relative(1.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(rgb(theme.text_muted))
                    .child(lang.t("Speed")),
            )
            .child(speed_control);
        // Keep the Tab hint only when the row has room for it (hidden at the
        // minimum window width so long locales never squeeze the controls).
        if content_w >= 800.0 {
            toolbar = toolbar.child(div().flex_1()).child(hint);
        }

        let header = div()
            .flex()
            .flex_col()
            .justify_center()
            .gap(px(8.0))
            .h(px(PLAYER_HEADER_HEIGHT))
            .mb(px(PLAYER_HEADER_GAP))
            .w_full()
            .flex_none()
            .child(header_top)
            .child(toolbar);

        // ---- Stage ---------------------------------------------------------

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
                .text_color(rgb(theme.text_muted))
                .child(icon_c(icons::LOGO, 30.0, rgb(theme.accent)))
                .child(
                    div()
                        .text_size(px(12.5))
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

        if fast_forward && playing {
            // Floating live badge: even while looking at the game it is obvious
            // that fast-forward is engaged and at which multiplier.
            let badge_text = i18n::tf(lang, "FF {0}", &[&format!("{speed}×")]);
            stage = stage.child(
                div()
                    .absolute()
                    .left(px(14.0))
                    .top(px(14.0))
                    .flex()
                    .items_center()
                    .gap(px(6.0))
                    .h(px(30.0))
                    .px(px(11.0))
                    .rounded_full()
                    .bg(rgb(theme.accent))
                    .text_color(rgb(theme.accent_text))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(12.5))
                    .line_height(relative(1.0))
                    .shadow(theme.card_shadow())
                    .child(icon_c(icons::FAST_FORWARD, 14.0, rgb(theme.accent_text)))
                    .child(badge_text)
                    .with_animation(
                        ("player-ff-badge", speed as usize),
                        Animation::new(Duration::from_millis(CONTROL_MOTION_MS))
                            .with_easing(ease_out_quint()),
                        |el, t| el.opacity(t).top(px(14.0 - 6.0 * (1.0 - t))),
                    ),
            );
        }

        if !playing {
            stage = stage.child(
                div()
                    .absolute()
                    .bottom(px(18.0))
                    .left_0()
                    .right_0()
                    .flex()
                    .justify_center()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(8.0))
                            .h(px(34.0))
                            .px(px(14.0))
                            .rounded_full()
                            .bg(rgba(0x0B0B0CE6))
                            .border_1()
                            .border_color(rgba(0xFFFFFF2E))
                            .text_color(rgb(0xF4F4F5))
                            .text_size(px(12.5))
                            .line_height(relative(1.2))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::MEDIUM)
                            .child(icon_c(icons::PAUSE, 13.0, rgb(0xF4F4F5)))
                            .child(lang.t("Paused · Space to resume")),
                    ),
            );
        }

        // ---- Session card --------------------------------------------------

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
        let effective = effective_speed(fast_forward, speed);
        let speed_text = if playing {
            format!("{effective}.0×")
        } else {
            "—".to_string()
        };
        let speed_color = if playing && fast_forward {
            theme.accent
        } else {
            theme.text
        };
        let audio_text = if !self.settings.audio_enabled || self.settings.muted {
            lang.t("Muted").to_string()
        } else if self.audio.available() {
            format!("WaveOut · {} kHz", self.audio.sample_rate() / 1000)
        } else {
            lang.t("Audio unavailable").to_string()
        };
        let audio_on =
            self.settings.audio_enabled && !self.settings.muted && self.audio.available();
        let audio_color = if audio_on {
            theme.accent
        } else {
            theme.text_muted
        };

        let session_card = panel_card(&theme)
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .w_full()
                    .h(px(22.0))
                    .child(panel_heading(&theme, lang.t("SESSION")))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(6.0))
                            .h(px(22.0))
                            .px(px(8.0))
                            .rounded_full()
                            .bg(rgb(status_bg))
                            .child(
                                div()
                                    .size(px(5.0))
                                    .rounded_full()
                                    .bg(rgb(status_color))
                                    .flex_none(),
                            )
                            .child(
                                div()
                                    .text_size(px(12.0))
                                    .line_height(relative(1.0))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(rgb(status_color))
                                    .child(status_text),
                            ),
                    ),
            )
            .child(
                div()
                    .flex()
                    .flex_wrap()
                    .gap(px(6.0))
                    .w_full()
                    .child(stat_cell(
                        &theme,
                        lang.t("FPS"),
                        fps_text,
                        stat_w,
                        theme.text,
                    ))
                    .child(stat_cell(
                        &theme,
                        lang.t("FRAME MS"),
                        ms_text,
                        stat_w,
                        theme.text,
                    ))
                    .child(stat_cell(
                        &theme,
                        lang.t("FRAMES"),
                        frames_text,
                        stat_w,
                        theme.text,
                    ))
                    .child(stat_cell(
                        &theme,
                        lang.t("SPEED"),
                        speed_text,
                        stat_w,
                        speed_color,
                    )),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(7.0))
                    .w_full()
                    .text_color(rgb(audio_color))
                    .child(icon_c(
                        if self.settings.audio_enabled && !self.settings.muted {
                            icons::VOLUME
                        } else {
                            icons::VOLUME_OFF
                        },
                        14.0,
                        rgb(audio_color),
                    ))
                    .child(
                        div()
                            .text_size(px(12.5))
                            .line_height(relative(1.15))
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::MEDIUM)
                            .child(audio_text),
                    ),
            );

        // ---- Save states card ---------------------------------------------

        let mut slots_card = panel_card(&theme).child(
            div()
                .flex()
                .items_center()
                .justify_between()
                .w_full()
                .child(panel_heading(&theme, lang.t("SAVE STATES")))
                .child(
                    div()
                        .text_size(px(12.0))
                        .line_height(relative(1.0))
                        .font_family(FONT_MONO)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgb(theme.text_faint))
                        .child("F5 / F9"),
                ),
        );
        for (idx, saved) in slots.into_iter().enumerate() {
            let slot = idx + 1;
            let time_label = match saved {
                Some(ts) => super::rel_time(lang, ts),
                None => lang.t("Empty").to_string(),
            };
            let save_btn = div()
                .id(("save-slot", idx))
                .flex()
                .items_center()
                .justify_center()
                .size(px(30.0))
                .flex_none()
                .rounded(px(8.0))
                .bg(rgb(theme.bg))
                .border_1()
                .border_color(rgb(theme.border))
                .text_color(rgb(theme.text_muted))
                .cursor_pointer()
                .hover(move |style| {
                    style
                        .bg(rgb(theme.surface_hover))
                        .border_color(rgb(theme.border_strong))
                        .text_color(rgb(theme.text))
                })
                .active(|style| style.opacity(0.75))
                .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| this.save_slot(slot, cx)))
                .child(icon_c(icons::SAVE, 14.0, rgb(theme.text_muted)));
            let load_fg = if saved.is_some() {
                theme.text_muted
            } else {
                theme.text_faint
            };
            let load_base = div()
                .id(("load-slot", idx))
                .flex()
                .items_center()
                .justify_center()
                .size(px(30.0))
                .flex_none()
                .rounded(px(8.0))
                .bg(rgb(theme.bg))
                .border_1()
                .border_color(rgb(theme.border))
                .text_color(rgb(load_fg))
                .child(icon_c(icons::LOAD, 14.0, rgb(load_fg)));
            let load_btn = if saved.is_some() {
                load_base
                    .cursor_pointer()
                    .hover(move |style| {
                        style
                            .bg(rgb(theme.surface_hover))
                            .border_color(rgb(theme.border_strong))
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
                    .gap(px(8.0))
                    .w_full()
                    .h(px(30.0))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(1.0))
                            .min_w(px(0.0))
                            .child(
                                div()
                                    .text_size(px(14.0))
                                    .line_height(relative(1.1))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(rgb(theme.text))
                                    .child(i18n::tf(lang, "Slot {0}", &[&slot.to_string()])),
                            )
                            .child(
                                div()
                                    .text_size(px(12.0))
                                    .line_height(relative(1.1))
                                    .font_family(FONT_MONO)
                                    .text_color(rgb(theme.text_faint))
                                    .child(time_label),
                            ),
                    )
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(6.0))
                            .flex_none()
                            .child(save_btn)
                            .child(load_btn),
                    ),
            );
        }

        // ---- Controls card -------------------------------------------------

        let keymap = self.settings.keymap.clone();
        let mut controls_card = panel_card(&theme).child(
            div()
                .flex()
                .items_center()
                .justify_between()
                .w_full()
                .h(px(22.0))
                .child(panel_heading(&theme, lang.t("CONTROLS")))
                .child(
                    div()
                        .id("player-edit-controls")
                        .flex()
                        .items_center()
                        .gap(px(3.0))
                        .h(px(22.0))
                        .px(px(7.0))
                        .rounded(px(7.0))
                        .cursor_pointer()
                        .text_color(rgb(theme.text_muted))
                        .text_size(px(13.0))
                        .line_height(relative(1.0))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::MEDIUM)
                        .hover(move |style| {
                            style
                                .bg(rgb(theme.surface_hover))
                                .text_color(rgb(theme.text))
                        })
                        .active(|style| style.opacity(0.75))
                        .on_click(cx.listener(|this, _: &ClickEvent, window, cx| {
                            this.go_page(Page::Settings, window, cx)
                        }))
                        .child(lang.t("Edit"))
                        .child(icon_c(icons::CHEVRON_RIGHT, 12.0, rgb(theme.text_muted))),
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
            .gap_x(px(8.0))
            .gap_y(px(5.0))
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
                    .gap(px(5.0))
                    .w(px(row_w))
                    .h(px(24.0))
                    .child(
                        div()
                            .min_w(px(0.0))
                            .overflow_hidden()
                            .text_ellipsis()
                            .text_size(px(13.5))
                            .line_height(relative(1.0))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(rgb(theme.text_muted))
                            .child(label),
                    )
                    .child(keycap(&theme, key)),
            );
        }
        controls_card = controls_card.child(grid);

        // ---- Right-hand panel ----------------------------------------------

        let mut panel = div()
            .id("player-panel")
            .flex()
            .flex_col()
            .gap(px(7.0))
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
                    .gap(px(7.0))
                    .p(px(10.0))
                    .rounded(px(10.0))
                    .bg(rgb(theme.danger_soft))
                    .text_color(rgb(theme.danger))
                    .text_size(px(12.5))
                    .line_height(relative(1.3))
                    .font_family(FONT_SANS)
                    .child(icon_c(icons::ALERT, 15.0, rgb(theme.danger)))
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
                    .gap(px(7.0))
                    .mb(px(8.0))
                    .text_size(px(12.5))
                    .text_color(rgb(theme.text_muted))
                    .child(icon_c(icons::INFO, 14.0, rgb(theme.text_muted)))
                    .child(note),
            );
        }
        wrapper.child(body).into_any_element()
    }
}
