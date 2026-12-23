// SPDX-License-Identifier: MPL-2.0
//! Player: an always-dark theater. The game frame owns the window; transport
//! controls live in one floating dock and session stats, save slots and the
//! current control map live in a slide-over drawer opened from the top bar or
//! the save button.

use gpui::prelude::*;
use gpui::{
    Animation, AnimationExt as _, AnyElement, ClickEvent, Context, FontWeight, ImageSource,
    IntoElement, ObjectFit, ParentElement, Styled, Window, div, ease_out_quint, img,
    linear_color_stop, linear_gradient, px, relative, rgb, rgba,
};
use std::time::Duration;

use crate::app::{
    AppView, FAST_FORWARD_SPEEDS, TITLEBAR_HEIGHT, effective_speed, player_stage_size,
};
use crate::i18n;
use crate::icons::{self, icon_c};
use crate::settings::{GameButton, pretty_key};
use crate::theme::{FONT_MONO, FONT_SANS, Theme, type_scale};

const PLAYER_CREAM: u32 = 0xF4EEE2;
const PLAYER_INK: u32 = 0x151119;
const PLAYER_DOCK: u32 = 0x16131B;

impl AppView {
    pub(crate) fn render_player(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let theme = Theme::dark();
        let lang = self.lang;
        let vp = window.viewport_size();
        let vp_w = f32::from(vp.width);
        let vp_h = f32::from(vp.height);

        if self.current_game().is_none() {
            return div().into_any_element();
        }
        let playing = self.playing;
        let fast_forward = self.fast_forward.is_active();
        let speed = effective_speed(true, self.settings.fast_forward_speed);
        let fill_window = self.settings.fill_window;
        let chrome_visible = self.player_chrome_shown();
        let chrome_seq = self.player_chrome_seq;
        let panel_open = self.player_panel_open;

        // Shape the stage: in the full-window player it owns the whole client
        // area and the chrome floats above it; with the setting off the framed
        // poster theater keeps its reserved title bar, dock and caption rows.
        let (game_w, game_h) = self
            .session
            .as_ref()
            .map(|session| (session.width() as f32, session.height() as f32))
            .unwrap_or((160.0, 144.0));
        let aspect = if game_w > 0.0 && game_h > 0.0 {
            game_w / game_h
        } else {
            160.0 / 144.0
        };
        let (stage_w, stage_h) = player_stage_size(vp_w, vp_h, aspect, fill_window);
        // Where the stage sits in the window: the full-window stage is the
        // whole client area; the framed theater is horizontally centred under
        // the 76 px title bar, after the column's 8 px top padding. The frame
        // layout needs the absolute position to mirror GPUI's device-pixel
        // snap for the painted image quad.
        let (stage_x, stage_y) = if fill_window {
            (0.0, 0.0)
        } else {
            ((vp_w - stage_w) / 2.0, TITLEBAR_HEIGHT + 8.0)
        };
        self.stage_rect = (stage_x, stage_y, stage_w, stage_h);
        // A paused player does not tick, so a resize, fullscreen switch, DPI
        // move or fill-mode change must re-scale the last presented frame here;
        // otherwise the frozen image would keep its old size until resume.
        self.refresh_frame_scaling(window);
        let frame_image = self.frame_image.clone();
        // `(left, top, width, height)` relative to the stage, already aligned
        // to whole device pixels by `frame_layout`.
        let display = self.frame_display_rect;

        // ---- Stage ---------------------------------------------------------
        let stage_content: AnyElement = match frame_image {
            Some(image) if display.2 > 0.0 && display.3 > 0.0 => {
                let mut frame = img(ImageSource::Render(image))
                    .w(px(display.2))
                    .h(px(display.3))
                    .object_fit(ObjectFit::Fill);
                if !fill_window {
                    // GPUI only clips children to the parent's rectangle, so a
                    // full-bleed frame would paint square corners over the
                    // rounded framed stage. The image carries the radius too.
                    frame = frame.rounded(px(9.0));
                }
                div()
                    .absolute()
                    .left(px(display.0))
                    .top(px(display.1))
                    .w(px(display.2))
                    .h(px(display.3))
                    .child(frame)
                    .into_any_element()
            }
            _ => div()
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(10.0))
                .size_full()
                .text_color(rgb(theme.text_muted))
                .child(icon_c(icons::BRAND, 26.0, rgb(theme.accent)))
                .child(
                    div()
                        .text_size(px(type_scale::META))
                        .line_height(relative(1.2))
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
            .flex_none()
            .w(px(stage_w))
            .h(px(stage_h))
            .overflow_hidden()
            .bg(rgb(0x07060C))
            .child(stage_content);
        if !fill_window {
            // Framed theater: the rounded poster stage with shadow. The border
            // is an overlay painted after the frame rather than a `border_1`
            // on the stage: a border insets absolutely positioned children by
            // a logical pixel in taffy and the full-bleed frame painted over
            // the border line anyway, so the outlined rounded stage was never
            // visible. The overlay keeps the stage's outer size and shadow
            // untouched and draws the hairline on top of the image.
            stage = stage.rounded(px(9.0)).shadow(theme.popover_shadow()).child(
                div()
                    .absolute()
                    .inset_0()
                    .rounded(px(9.0))
                    .border_1()
                    .border_color(rgb(theme.text).opacity(0.10)),
            );
        } else {
            // Full-window backdrop: Fit mode letterboxes against a soft warm-ink
            // gradient instead of flat black, so the bars read as part of the
            // theater. Cover and Stretch paint over every pixel of it.
            stage = stage.bg(linear_gradient(
                180.0,
                linear_color_stop(rgb(0x0B0918), 0.0),
                linear_color_stop(rgb(0x040309), 1.0),
            ));
        }

        if fast_forward && playing {
            let badge_text = i18n::tf(lang, "FF {0}", &[&format!("{speed}×")]);
            // Keep the badge clear of the floating title bar while the chrome
            // is revealed; it tucks into the corner when the chrome is hidden.
            let badge_top = if fill_window {
                if chrome_visible {
                    TITLEBAR_HEIGHT + 10.0
                } else {
                    14.0
                }
            } else {
                12.0
            };
            let badge_left = if fill_window { 16.0 } else { 12.0 };
            stage = stage.child(
                div()
                    .absolute()
                    .top(px(badge_top))
                    .left(px(badge_left))
                    .flex()
                    .items_center()
                    .gap(px(6.0))
                    .h(px(28.0))
                    .px(px(10.0))
                    .rounded_full()
                    .bg(rgb(theme.accent))
                    .text_color(rgb(theme.accent_text))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(type_scale::CAPTION))
                    .line_height(relative(1.0))
                    .shadow(theme.card_shadow())
                    .child(icon_c(icons::FAST_FORWARD, 13.0, rgb(theme.accent_text)))
                    .child(badge_text),
            );
        }
        if !playing {
            // The paused pill sits above the floating dock when it is shown,
            // or low in the corner when the chrome is auto-hidden.
            let paused_bottom = if fill_window {
                if chrome_visible { 150.0 } else { 24.0 }
            } else {
                14.0
            };
            // Dim the frozen frame a little so the paused state reads at a glance
            // and the resume pill stays the brightest thing over the game.
            stage = stage.child(div().absolute().inset_0().bg(linear_gradient(
                180.0,
                linear_color_stop(rgba(0x05040852), 0.0),
                linear_color_stop(rgba(0x0504088C), 1.0),
            )));
            stage = stage.child(
                div()
                    .absolute()
                    .bottom(px(paused_bottom))
                    .left(px(0.0))
                    .right(px(0.0))
                    .flex()
                    .justify_center()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(7.0))
                            .h(px(32.0))
                            .px(px(13.0))
                            .rounded_full()
                            .bg(rgba(0x111017E6))
                            .border_1()
                            .border_color(rgba(0xF8F1E42E))
                            .text_color(rgb(PLAYER_CREAM))
                            .text_size(px(type_scale::META))
                            .line_height(relative(1.2))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::MEDIUM)
                            .shadow(theme.card_shadow())
                            .child(icon_c(icons::PAUSE, 12.0, rgb(PLAYER_CREAM)))
                            .child(lang.t("Paused · Space to resume")),
                    ),
            );
        }

        // ---- Dock ----------------------------------------------------------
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
            .gap(px(9.0))
            .h(px(46.0))
            .pl(px(4.0))
            .pr(px(12.0))
            .flex_none()
            .rounded(px(14.0))
            .cursor_pointer()
            .text_color(rgb(PLAYER_CREAM))
            .hover(move |style| style.bg(rgb(theme.surface_hover)))
            .active(|style| style.opacity(0.82))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_pause(cx)))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .size(px(38.0))
                    .flex_none()
                    .rounded_full()
                    .bg(rgb(PLAYER_CREAM))
                    .text_color(rgb(PLAYER_INK))
                    .child(icon_c(pause_icon, 16.0, rgb(PLAYER_INK))),
            )
            .child(
                div()
                    .text_size(px(type_scale::BODY))
                    .line_height(relative(1.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(pause_label),
            );

        let reset_button = div()
            .id("player-reset")
            .flex()
            .items_center()
            .gap(px(7.0))
            .h(px(40.0))
            .px(px(9.0))
            .flex_none()
            .rounded(px(11.0))
            .cursor_pointer()
            .text_color(rgb(theme.text_muted))
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text))
            })
            .active(|style| style.opacity(0.8))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.reset_game(cx)))
            .child(icon_c(icons::RESET, 16.0, rgb(theme.text_muted)))
            .child(
                div()
                    .text_size(px(type_scale::DETAIL))
                    .line_height(relative(1.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::MEDIUM)
                    .child(lang.t("Reset")),
            );

        let sep = || {
            div()
                .w(px(1.0))
                .h(px(24.0))
                .mx(px(6.0))
                .flex_none()
                .bg(rgb(theme.text).opacity(0.10))
        };

        // Fast-forward toggle: click the explicit label/icon to latch; Tab hold
        // still lights the same control. The speed selector chooses the rate.
        let ff_toggle = div()
            .id("player-ff-toggle")
            .flex()
            .items_center()
            .gap(px(7.0))
            .h(px(38.0))
            .px(px(9.0))
            .flex_none()
            .rounded(px(11.0))
            .cursor_pointer()
            .bg(rgb(if fast_forward {
                theme.accent_soft
            } else {
                PLAYER_DOCK
            }))
            .hover(move |style| style.bg(rgb(theme.surface_hover)))
            .active(|style| style.opacity(0.82))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_fast_forward(cx)))
            .child(icon_c(
                icons::FAST_FORWARD,
                17.0,
                rgb(if fast_forward {
                    theme.accent
                } else {
                    theme.text_muted
                }),
            ))
            .child(
                div()
                    .text_size(px(type_scale::META))
                    .line_height(relative(1.0))
                    .font_family(FONT_SANS)
                    .font_weight(if fast_forward {
                        FontWeight::SEMIBOLD
                    } else {
                        FontWeight::MEDIUM
                    })
                    .text_color(rgb(if fast_forward {
                        theme.accent
                    } else {
                        theme.text_muted
                    }))
                    .child(lang.t("Fast-forward")),
            );

        let mut speed_control = div()
            .flex()
            .items_center()
            .gap(px(2.0))
            .p(px(3.0))
            .h(px(38.0))
            .flex_none()
            .rounded(px(11.0))
            .bg(rgba(0xFFFFFF08))
            .border_1()
            .border_color(rgba(0xFFFFFF0D));
        for option in FAST_FORWARD_SPEEDS {
            let selected = option == speed;
            speed_control =
                speed_control.child(
                    div()
                        .id(("player-speed", option as usize))
                        .flex()
                        .items_center()
                        .justify_center()
                        .h(px(30.0))
                        .w(px(34.0))
                        .flex_none()
                        .rounded(px(8.0))
                        .bg(if selected {
                            rgb(theme.accent)
                        } else {
                            rgba(0x00000000)
                        })
                        .text_color(rgb(if selected {
                            theme.accent_text
                        } else {
                            theme.text_faint
                        }))
                        .font_family(FONT_MONO)
                        .font_weight(if selected {
                            FontWeight::SEMIBOLD
                        } else {
                            FontWeight::NORMAL
                        })
                        .text_size(px(type_scale::CAPTION))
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
                        .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| {
                            this.set_ff_speed(option, cx)
                        }))
                        .child(format!("{option}×")),
                );
        }

        let save_button = div()
            .id("player-save-panel")
            .flex()
            .items_center()
            .gap(px(7.0))
            .h(px(40.0))
            .px(px(9.0))
            .flex_none()
            .rounded(px(11.0))
            .cursor_pointer()
            .bg(if panel_open {
                rgb(theme.accent_soft)
            } else {
                rgb(PLAYER_DOCK)
            })
            .text_color(rgb(if panel_open {
                theme.accent
            } else {
                theme.text_muted
            }))
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text))
            })
            .active(|style| style.opacity(0.8))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_player_panel(cx)))
            .child(icon_c(
                icons::SAVE,
                16.0,
                rgb(if panel_open {
                    theme.accent
                } else {
                    theme.text_muted
                }),
            ))
            .child(
                div()
                    .text_size(px(type_scale::DETAIL))
                    .line_height(relative(1.0))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::MEDIUM)
                    .child(lang.t("SAVE STATES")),
            )
            .child(icon_c(icons::CHEVRON_DOWN, 12.0, rgb(theme.text_faint)));

        let screenshot_button = div()
            .id("player-screenshot")
            .flex()
            .items_center()
            .justify_center()
            .size(px(36.0))
            .flex_none()
            .rounded(px(10.0))
            .cursor_pointer()
            .text_color(rgb(theme.text_muted))
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text))
            })
            .active(|style| style.opacity(0.8))
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.take_screenshot(cx)))
            .child(icon_c(icons::CAMERA, 17.0, rgb(theme.text_muted)));

        let fullscreen_button = div()
            .id("player-fullscreen")
            .flex()
            .items_center()
            .justify_center()
            .size(px(36.0))
            .flex_none()
            .rounded(px(10.0))
            .cursor_pointer()
            .text_color(rgb(theme.text_muted))
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text))
            })
            .active(|style| style.opacity(0.8))
            .on_click(cx.listener(|_, _: &ClickEvent, window, _| window.toggle_fullscreen()))
            .child(icon_c(icons::MONITOR, 17.0, rgb(theme.text_muted)));

        let dock = div()
            .relative()
            .flex()
            .items_center()
            .gap(px(2.0))
            .h(px(64.0))
            .px(px(11.0))
            .flex_none()
            .rounded(px(20.0))
            .bg(rgb(PLAYER_DOCK))
            .border_1()
            .border_color(rgba(0xF5EFE31C))
            .shadow(theme.popover_shadow())
            .child(pause_button)
            .child(reset_button)
            .child(sep())
            .child(ff_toggle)
            .child(speed_control)
            .child(sep())
            .child(save_button)
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(1.0))
                    .ml(px(8.0))
                    .flex_none()
                    .child(screenshot_button)
                    .child(fullscreen_button),
            );

        // ---- Tiny keyboard legend under the dock. --------------------------
        let legend_item = |key: &'static str, label: &'static str| {
            div()
                .flex()
                .items_center()
                .gap(px(6.0))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_center()
                        .h(px(20.0))
                        .min_w(px(24.0))
                        .px(px(6.0))
                        .rounded(px(4.0))
                        .border_1()
                        .border_color(rgba(0xF5EFE326))
                        .font_family(FONT_MONO)
                        .font_weight(FontWeight::MEDIUM)
                        .text_size(px(type_scale::MICRO))
                        .line_height(relative(1.0))
                        .text_color(rgb(theme.text_faint))
                        .child(key),
                )
                .child(
                    div()
                        .text_size(px(type_scale::CAPTION))
                        .line_height(relative(1.0))
                        .font_family(FONT_SANS)
                        .text_color(rgb(0x7F796F))
                        .child(label),
                )
        };
        let mut legend = div()
            .flex()
            .items_center()
            .gap(px(15.0))
            .child(legend_item("Space", lang.t("Pause")))
            .child(legend_item("Tab", lang.t("Fast-forward")));
        if vp_w >= 1160.0 {
            legend = legend
                .child(legend_item("F5", lang.t("Save slot 1")))
                .child(legend_item("F9", lang.t("Load slot 1")));
        }

        // ---- Main column. ---------------------------------------------------
        let caption_h = 20.0;
        // The transport dock and key legend. In the framed theater they sit in
        // flow under the stage; in the full-window player they float at the
        // bottom of the game and fade in only while the chrome is revealed.
        let bottom_chrome = div()
            .flex()
            .flex_col()
            .items_center()
            .child(dock)
            .child(div().h(px(9.0)).flex_none())
            .child(
                div()
                    .h(px(caption_h))
                    .flex()
                    .items_center()
                    .justify_center()
                    .flex_none()
                    .child(legend),
            );
        let mut bottom_chrome = Some(bottom_chrome);
        let mut column = div().flex().flex_col().items_center().w_full().h_full();
        if fill_window {
            // The stage already is the whole client area; the chrome is an overlay.
            column = column.child(stage);
        } else {
            column = column
                .pt(px(8.0))
                .child(stage)
                .child(div().h(px(24.0)).flex_none())
                .child(bottom_chrome.take().expect("bottom chrome"))
                .child(div().h(px(18.0)).flex_none());
        }
        let mut main = div()
            .id("player-main")
            .relative()
            .flex()
            .flex_col()
            .items_center()
            .size_full()
            .child(column);
        if fill_window {
            // Edge-to-edge stage backdrop; the scaled frame is clipped by the
            // stage, so Cover crops and Fit letterboxes against this dark ink.
            main = main.bg(rgb(0x050409));
            if chrome_visible && let Some(chrome) = bottom_chrome.take() {
                main = main.child(
                    div()
                        .id("player-bottom-chrome")
                        .absolute()
                        .left(px(0.0))
                        .right(px(0.0))
                        .bottom(px(0.0))
                        .flex()
                        .flex_col()
                        .items_center()
                        .pt(px(28.0))
                        .pb(px(14.0))
                        // A soft ink gradient keeps the legend and dock legible
                        // over the brightest frames without a hard bar edge.
                        .bg(linear_gradient(
                            180.0,
                            linear_color_stop(rgba(0x09071000), 0.0),
                            linear_color_stop(rgba(0x090710D9), 1.0),
                        ))
                        .child(chrome)
                        .with_animation(
                            ("player-bottom-chrome", chrome_seq),
                            Animation::new(Duration::from_millis(180))
                                .with_easing(ease_out_quint()),
                            |el, t| el.opacity(t),
                        ),
                );
            }
        } else {
            // Original theater gradient behind the framed poster stage.
            main = main.bg(linear_gradient(
                180.0,
                linear_color_stop(rgb(theme.bg), 0.0),
                linear_color_stop(rgb(0x090710), 1.0),
            ));
        }

        if let Some(note) = self.stats.last_error.clone().or_else(|| self.error.clone()) {
            // Keep the error pill below the floating title bar when it is shown.
            let error_top = if fill_window {
                if chrome_visible {
                    TITLEBAR_HEIGHT + 10.0
                } else {
                    10.0
                }
            } else {
                4.0
            };
            main = main.child(
                div()
                    .absolute()
                    .top(px(error_top))
                    .left(px(18.0))
                    .right(px(18.0))
                    .flex()
                    .justify_center()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(7.0))
                            .h(px(28.0))
                            .px(px(11.0))
                            .rounded_full()
                            .bg(rgb(theme.danger_soft))
                            .border_1()
                            .border_color(rgb(theme.danger).opacity(0.32))
                            .text_color(rgb(theme.danger))
                            .text_size(px(type_scale::META))
                            .line_height(relative(1.2))
                            .font_family(FONT_SANS)
                            .child(icon_c(icons::ALERT, 13.0, rgb(theme.danger)))
                            .child(
                                div()
                                    .min_w(px(0.0))
                                    .max_w(px(680.0))
                                    .overflow_hidden()
                                    .text_ellipsis()
                                    .child(note),
                            ),
                    ),
            );
        }

        if panel_open {
            let scrim = div()
                .id("player-drawer-scrim")
                .absolute()
                .inset_0()
                .bg(rgba(0x050406A6))
                .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_player_panel(cx)));
            let drawer = self.render_player_drawer(&theme, cx, vp_w);
            main = main.child(div().absolute().inset_0().child(scrim).child(drawer));
        }

        main.into_any_element()
    }

    fn render_player_drawer(
        &mut self,
        theme: &Theme,
        cx: &mut Context<Self>,
        vp_w: f32,
    ) -> AnyElement {
        let theme = *theme;
        let lang = self.lang;
        let playing = self.playing;
        let fast_forward = self.fast_forward.is_active();
        let speed = effective_speed(true, self.settings.fast_forward_speed);
        let slots = self.slots;

        let fps_text = if playing {
            format!("{:.1}", self.stats.fps)
        } else {
            "—".to_string()
        };
        let ms_text = if playing {
            format!("{:.2}", self.stats.frame_ms)
        } else {
            "—".to_string()
        };
        let frames_text = self.stats.frames.to_string();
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
        let status_color = if playing {
            theme.success
        } else {
            theme.warning
        };
        let status_text = if playing {
            lang.t("Running")
        } else {
            lang.t("Paused")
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

        let close_button = div()
            .id("player-drawer-close")
            .flex()
            .items_center()
            .justify_center()
            .size(px(30.0))
            .flex_none()
            .rounded(px(8.0))
            .cursor_pointer()
            .text_color(rgb(theme.text_muted))
            .hover(move |style| {
                style
                    .bg(rgb(theme.surface_hover))
                    .text_color(rgb(theme.text))
            })
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_player_panel(cx)))
            .child(icon_c(icons::X, 15.0, rgb(theme.text_muted)));

        let header = div()
            .flex()
            .items_center()
            .justify_between()
            .h(px(56.0))
            .px(px(16.0))
            .flex_none()
            .border_b_1()
            .border_color(rgb(theme.border))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.0))
                    .child(
                        div()
                            .size(px(5.0))
                            .rounded_full()
                            .bg(rgb(status_color))
                            .flex_none(),
                    )
                    .child(
                        div()
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_size(px(type_scale::MICRO))
                            .line_height(relative(1.0))
                            .text_color(rgb(theme.text_muted))
                            .child(lang.t("SESSION")),
                    )
                    .child(
                        div()
                            .text_size(px(type_scale::DETAIL))
                            .line_height(relative(1.0))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(theme.text))
                            .child(status_text),
                    ),
            )
            .child(close_button);

        let stat = |label: &'static str, value: String, color: u32| {
            div()
                .flex()
                .flex_col()
                .gap(px(5.0))
                .w(px(133.0))
                .flex_none()
                .px(px(11.0))
                .py(px(10.0))
                .rounded(px(11.0))
                .bg(rgb(theme.bg))
                .border_1()
                .border_color(rgb(theme.border))
                .child(
                    div()
                        .font_family(FONT_MONO)
                        .text_size(px(type_scale::MICRO))
                        .line_height(relative(1.0))
                        .text_color(rgb(theme.text_faint))
                        .child(label.to_string()),
                )
                .child(
                    div()
                        .font_family(FONT_MONO)
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_size(px(type_scale::READOUT))
                        .line_height(relative(1.0))
                        .text_color(rgb(color))
                        .child(value),
                )
        };

        let stats = div()
            .flex()
            .flex_wrap()
            .gap(px(6.0))
            .child(stat(lang.t("FPS"), fps_text, theme.text))
            .child(stat(lang.t("FRAME MS"), ms_text, theme.text))
            .child(stat(lang.t("FRAMES"), frames_text, theme.text))
            .child(stat(lang.t("SPEED"), speed_text, speed_color));

        let audio_line = div()
            .flex()
            .items_center()
            .gap(px(7.0))
            .text_color(rgb(if audio_on {
                theme.text_muted
            } else {
                theme.text_faint
            }))
            .child(icon_c(
                if self.settings.audio_enabled && !self.settings.muted {
                    icons::VOLUME
                } else {
                    icons::VOLUME_OFF
                },
                13.0,
                rgb(if audio_on {
                    theme.accent
                } else {
                    theme.text_faint
                }),
            ))
            .child(
                div()
                    .text_size(px(type_scale::CAPTION))
                    .line_height(relative(1.1))
                    .font_family(FONT_MONO)
                    .child(audio_text),
            );

        let section_label = |label: &'static str, hint: Option<&'static str>| {
            let mut row = div()
                .flex()
                .items_center()
                .justify_between()
                .w_full()
                .child(
                    div()
                        .font_family(FONT_MONO)
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_size(px(type_scale::MICRO))
                        .line_height(relative(1.0))
                        .text_color(rgb(theme.text_muted))
                        .child(label),
                );
            if let Some(hint) = hint {
                row = row.child(
                    div()
                        .font_family(FONT_MONO)
                        .text_size(px(type_scale::MICRO))
                        .line_height(relative(1.0))
                        .text_color(rgb(theme.text_faint))
                        .child(hint),
                );
            }
            row
        };

        let mut slots_section = div()
            .flex()
            .flex_col()
            .w_full()
            .gap(px(4.0))
            .child(section_label(lang.t("SAVE STATES"), Some("F5 / F9")));
        for (idx, saved) in slots.into_iter().enumerate() {
            let slot = idx + 1;
            let time_label = match saved {
                Some(ts) => super::rel_time(lang, ts),
                None => lang.t("Empty").to_string(),
            };
            let save_btn = div()
                .id(("drawer-save-slot", idx))
                .flex()
                .items_center()
                .justify_center()
                .size(px(28.0))
                .flex_none()
                .rounded(px(8.0))
                .border_1()
                .border_color(rgb(theme.border))
                .bg(rgb(theme.bg))
                .cursor_pointer()
                .hover(move |style| {
                    style
                        .bg(rgb(theme.surface_hover))
                        .border_color(rgb(theme.border_strong))
                })
                .active(|style| style.opacity(0.75))
                .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| this.save_slot(slot, cx)))
                .child(icon_c(icons::SAVE, 13.0, rgb(theme.text_muted)));
            let load_fg = if saved.is_some() {
                theme.text_muted
            } else {
                theme.text_faint
            };
            let mut load_btn = div()
                .id(("drawer-load-slot", idx))
                .flex()
                .items_center()
                .justify_center()
                .size(px(28.0))
                .flex_none()
                .rounded(px(8.0))
                .border_1()
                .border_color(rgb(theme.border))
                .bg(rgb(theme.bg))
                .text_color(rgb(load_fg))
                .child(icon_c(icons::LOAD, 13.0, rgb(load_fg)));
            load_btn = if saved.is_some() {
                load_btn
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
                load_btn.opacity(0.38)
            };
            slots_section = slots_section.child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .w_full()
                    .h(px(42.0))
                    .border_b_1()
                    .border_color(rgb(theme.text).opacity(0.065))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(2.0))
                            .child(
                                div()
                                    .text_size(px(type_scale::DETAIL))
                                    .line_height(relative(1.1))
                                    .font_family(FONT_SANS)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(rgb(theme.text))
                                    .child(i18n::tf(lang, "Slot {0}", &[&slot.to_string()])),
                            )
                            .child(
                                div()
                                    .text_size(px(type_scale::MICRO))
                                    .line_height(relative(1.0))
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

        // Controls: one compact full-width legend of seven game buttons, with
        // the four d-pad keys grouped on the final row.
        let keymap = self.settings.keymap.clone();
        let mut controls_section = div().flex().flex_col().w_full().gap(px(7.0)).child(
            div()
                .flex()
                .items_center()
                .justify_between()
                .w_full()
                .child(section_label(lang.t("CONTROLS"), None))
                .child(
                    div()
                        .id("drawer-edit-controls")
                        .flex()
                        .items_center()
                        .gap(px(2.0))
                        .h(px(22.0))
                        .px(px(5.0))
                        .rounded(px(6.0))
                        .cursor_pointer()
                        .text_color(rgb(theme.accent))
                        .hover(move |style| style.bg(rgb(theme.surface_hover)))
                        .on_click(cx.listener(|this, _: &ClickEvent, window, cx| {
                            this.go_page(crate::app::Page::Settings, window, cx)
                        }))
                        .child(
                            div()
                                .text_size(px(type_scale::CAPTION))
                                .line_height(relative(1.0))
                                .font_family(FONT_SANS)
                                .font_weight(FontWeight::MEDIUM)
                                .child(lang.t("Edit")),
                        )
                        .child(icon_c(icons::CHEVRON_RIGHT, 11.0, rgb(theme.accent))),
                ),
        );
        let rows: Vec<(&'static str, String)> = vec![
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
            (
                lang.t("D-pad"),
                format!(
                    "{} {} {} {}",
                    pretty_key(keymap.get(GameButton::Up)),
                    pretty_key(keymap.get(GameButton::Left)),
                    pretty_key(keymap.get(GameButton::Down)),
                    pretty_key(keymap.get(GameButton::Right)),
                ),
            ),
        ];
        let mut small_rows = div().flex().flex_col().w_full().gap(px(0.0));
        for (label, key) in rows {
            small_rows = small_rows.child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap(px(8.0))
                    .w_full()
                    .h(px(25.0))
                    .border_b_1()
                    .border_color(rgb(theme.text).opacity(0.055))
                    .child(
                        div()
                            .text_size(px(type_scale::META))
                            .line_height(relative(1.0))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(rgb(theme.text_muted))
                            .child(label),
                    )
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_center()
                            .h(px(20.0))
                            .min_w(px(22.0))
                            .px(px(5.0))
                            .rounded(px(5.0))
                            .border_1()
                            .border_color(rgb(theme.border_strong))
                            .bg(rgb(theme.bg))
                            .font_family(FONT_MONO)
                            .font_weight(FontWeight::MEDIUM)
                            .text_size(px(type_scale::MICRO))
                            .line_height(relative(1.0))
                            .text_color(rgb(theme.text))
                            .child(key),
                    ),
            );
        }
        controls_section = controls_section.child(small_rows);

        let mut scroll_body = div()
            .flex()
            .flex_col()
            .gap(px(15.0))
            .p(px(14.0))
            .child(stats)
            .child(audio_line)
            .child(slots_section)
            .child(controls_section);
        if let Some(note) = self.stats.last_error.clone().or_else(|| self.error.clone()) {
            scroll_body = scroll_body.child(
                div()
                    .flex()
                    .items_start()
                    .gap(px(6.0))
                    .text_size(px(type_scale::META))
                    .line_height(relative(1.4))
                    .font_family(FONT_SANS)
                    .text_color(rgb(theme.danger))
                    .child(icon_c(icons::ALERT, 13.0, rgb(theme.danger)))
                    .child(div().flex_1().min_w(px(0.0)).child(note)),
            );
        }

        let panel_w = 312.0_f32.min(vp_w - 32.0).max(240.0);
        // The drawer lives inside `main`, which is the whole window in
        // full-window mode. Drop it below the revealed floating title bar so
        // its header and close button never collide with the window controls.
        let panel_top = if self.fill_window_active() {
            TITLEBAR_HEIGHT + 8.0
        } else {
            12.0
        };
        div()
            .id("player-drawer")
            .occlude()
            .absolute()
            .top(px(panel_top))
            .bottom(px(12.0))
            .right(px(20.0))
            .w(px(panel_w))
            .flex()
            .flex_col()
            .rounded(px(20.0))
            .bg(rgb(theme.surface))
            .border_1()
            .border_color(rgb(theme.border_strong).opacity(0.65))
            .shadow(theme.popover_shadow())
            .overflow_hidden()
            .child(header)
            .child(
                div()
                    .id("player-drawer-scroll")
                    .flex()
                    .flex_col()
                    .flex_1()
                    .min_h(px(0.0))
                    .overflow_y_scroll()
                    .child(scroll_body),
            )
            .into_any_element()
    }
}
