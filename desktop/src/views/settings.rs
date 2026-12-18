// SPDX-License-Identifier: MPL-2.0
//! Settings page: appearance, audio, controls, library folders and about.

use std::time::Duration;

use gpui::prelude::*;
use gpui::{
    Anchor, Animation, AnimationExt as _, AnyElement, Bounds, BoxShadow, ClickEvent, Context, Div,
    ElementId, FontWeight, Hsla, IntoElement, MouseButton, MouseDownEvent, ParentElement, Rgba,
    ScrollEvent, SharedString, Stateful, Styled, Window, anchored, deferred, div, ease_out_quint,
    point, px, relative, rgb, rgba, size,
};

use crate::app::{AppView, MAIN_PAD_X, SIDEBAR_WIDTH};
use crate::browser::BrowserMode;
use crate::components::{
    Segment, anchor_bounds, anchor_probe, animated_segments, animated_toggle, keycap,
};
use crate::i18n::{self, Language};
use crate::icons::{self, icon_c};
use crate::settings::{GameButton, ThemeMode, pretty_key};
use crate::theme::{FONT_MONO, FONT_SANS, Theme};

/// Widest the settings column grows before it centres itself in the main area.
const MAX_INNER: f32 = 1080.0;
/// Horizontal padding inside every settings card.
const CARD_PAD_X: f32 = 22.0;
/// Corner radius shared by all cards.
const CARD_RADIUS: f32 = 16.0;

/// Language trigger geometry (kept in sync with the popover anchor).
const LANG_TRIGGER_MIN_W: f32 = 208.0;
const LANG_TRIGGER_H: f32 = 42.0;
/// Floating language popover: 430 px wide, a full-width System row followed by
/// the ten concrete languages in two columns of five 38 px rows. That keeps the
/// popover about 270 px tall, so it fits under the trigger in the 1200×680 and
/// 1040×660 windows without covering the trigger or the card.
const LANG_POPOVER_W: f32 = 430.0;
const LANG_POPOVER_GAP: f32 = 8.0;
const LANG_OPTION_W: f32 = 206.0;
const LANG_OPTION_H: f32 = 38.0;
/// Id of the zero-paint canvas probe that records the trigger's bounds.
const LANG_ANCHOR_ID: &str = "language-anchor";

fn settings_card(theme: &Theme) -> Div {
    div()
        .flex()
        .flex_col()
        .w_full()
        .rounded(px(CARD_RADIUS))
        .bg(rgb(theme.surface))
        .border_1()
        .border_color(rgb(theme.border))
        .overflow_hidden()
}

/// Card header: a soft accent icon tile, a 13 px semibold section label and an
/// optional 12.5 px hint that sits flush right and wraps instead of clipping.
fn card_header(
    theme: &Theme,
    icon_path: &'static str,
    title: &'static str,
    hint: &'static str,
) -> Div {
    let mut row = div()
        .flex()
        .flex_row()
        .items_center()
        .gap(px(9.0))
        .px(px(CARD_PAD_X))
        .pt(px(16.0))
        .pb(px(10.0))
        .w_full()
        .child(
            div()
                .flex()
                .items_center()
                .justify_center()
                .flex_none()
                .size(px(26.0))
                .rounded(px(8.0))
                .bg(rgb(theme.accent_soft))
                .child(icon_c(icon_path, 15.0, rgb(theme.accent))),
        )
        .child(
            div()
                .flex_none()
                .text_size(px(13.0))
                .line_height(relative(1.2))
                .font_family(FONT_SANS)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(rgb(theme.text_muted))
                .child(title.to_string()),
        );
    if !hint.is_empty() {
        row = row.child(
            div()
                .flex_1()
                .min_w(px(0.0))
                .text_right()
                .text_size(px(12.5))
                .line_height(relative(1.4))
                .font_family(FONT_SANS)
                .text_color(rgb(theme.text_faint))
                .child(hint.to_string()),
        );
    }
    row
}

/// One setting row: 15 px medium title, 13 px muted description, control on the
/// right, and a hairline below everything but the last row.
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
        .gap(px(24.0))
        .w_full()
        .px(px(CARD_PAD_X))
        .py(px(16.0))
        .child(
            div()
                .flex()
                .flex_col()
                .gap(px(4.0))
                .flex_1()
                .min_w(px(0.0))
                .child(
                    div()
                        .text_size(px(15.0))
                        .line_height(relative(1.35))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(rgb(theme.text))
                        .child(title.into()),
                )
                .child(
                    div()
                        .text_size(px(13.0))
                        .line_height(relative(1.5))
                        .font_family(FONT_SANS)
                        .text_color(rgb(theme.text_muted))
                        .child(description.into()),
                ),
        )
        .child(
            div()
                .flex()
                .items_center()
                .justify_end()
                .gap(px(8.0))
                .flex_none()
                .child(control),
        );
    if !last {
        row = row.border_b_1().border_color(rgb(theme.border));
    }
    row
}

/// Animated opacity of the popover's drop shadow. GPUI multiplies element
/// opacity into each primitive separately (no group compositing), so a shadow
/// at full strength would show through the translucent panel mid-fade; ramping
/// the ink by `t³` keeps it hidden until the panel is nearly opaque.
fn popover_shadow(theme: &Theme, strength: f32) -> Vec<BoxShadow> {
    let base = rgba(theme.shadow);
    let k = strength.clamp(0.0, 1.0);
    let ink = |factor: f32| {
        Hsla::from(Rgba {
            a: (base.a * factor * k).clamp(0.0, 1.0),
            ..base
        })
    };
    vec![
        // Resting shadow matches theme.popover_shadow() (0, 20, blur 56) plus a
        // tighter contact shadow so the panel reads as lifted off the card.
        BoxShadow::new(px(0.0), px(20.0), ink(1.0)).blur_radius(px(56.0)),
        BoxShadow::new(px(0.0), px(2.0), ink(0.5)).blur_radius(px(10.0)),
    ]
}

/// One language option row. Label color is inherited from the row so the hover
/// state can brighten both text and background; the check icon marks the
/// current choice so selection never relies on color alone.
fn language_option(
    language: Language,
    label: &'static str,
    resolved_native: &'static str,
    active: bool,
    theme: &Theme,
    cx: &mut Context<AppView>,
) -> Stateful<Div> {
    let option_hover = theme.surface_hover;
    let hover_text = theme.text;
    let is_system = language == Language::System;
    let mut row = div()
        .id(("language-option", language as usize))
        .flex()
        .items_center()
        .justify_between()
        .gap(px(8.0))
        .h(px(LANG_OPTION_H))
        .px(px(11.0))
        .rounded(px(10.0))
        .bg(if active {
            rgb(theme.accent_soft)
        } else {
            rgba(0x00000000)
        })
        .text_color(rgb(if active { theme.text } else { theme.text_muted }))
        .cursor_pointer()
        .hover(move |style| style.bg(rgb(option_hover)).text_color(rgb(hover_text)))
        .on_mouse_down(
            MouseButton::Left,
            cx.listener(|this, _: &MouseDownEvent, window, cx| {
                // Keep keyboard focus on the app root so Esc can dismiss the
                // popover, and stop the root's click-outside handler from
                // closing it before the option's click fires.
                window.focus(&this.focus_handle, cx);
                cx.stop_propagation();
            }),
        )
        .on_click(cx.listener(move |this, _: &ClickEvent, _, cx| this.set_language(language, cx)))
        .child(
            div()
                .flex()
                .items_center()
                .gap(px(6.0))
                .min_w(px(0.0))
                .child(
                    div()
                        .text_size(px(13.5))
                        .line_height(relative(1.2))
                        .font_family(FONT_SANS)
                        .font_weight(if active {
                            FontWeight::SEMIBOLD
                        } else {
                            FontWeight::MEDIUM
                        })
                        .child(label),
                )
                .when(is_system, |this| {
                    this.child(
                        div()
                            .text_size(px(12.0))
                            .line_height(relative(1.2))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_faint))
                            .child(format!("· {resolved_native}")),
                    )
                }),
        );
    if active {
        row = row.child(icon_c(icons::CHECK, 15.0, rgb(theme.accent)));
    }
    row
}

impl AppView {
    pub(crate) fn render_settings(
        &mut self,
        window: &mut Window,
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

        // Match the shell: sidebar 232, MAIN_PAD_X each side, centered up to MAX_INNER.
        let viewport_w = f32::from(window.viewport_size().width);
        let main_w = (viewport_w - SIDEBAR_WIDTH - 2.0 * MAIN_PAD_X).max(320.0);
        let content_w = main_w.min(MAX_INNER);
        // Inner row width of a card: minus its 1 px borders and horizontal padding.
        let inner_w = (content_w - 2.0 * CARD_PAD_X - 2.0).max(0.0);
        // Two equal binding columns with an 8 px gutter at every supported width.
        let bind_w = ((inner_w - 8.0) / 2.0).max(160.0);

        let header = div()
            .flex()
            .flex_row()
            .items_center()
            .gap(px(14.0))
            .w_full()
            .mb(px(22.0))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .flex_none()
                    .size(px(46.0))
                    .rounded(px(14.0))
                    .bg(rgb(theme.accent_soft))
                    .child(icon_c(icons::SETTINGS, 22.0, rgb(theme.accent))),
            )
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(5.0))
                    .flex_1()
                    .min_w(px(0.0))
                    .child(
                        div()
                            .text_size(px(30.0))
                            .line_height(relative(1.15))
                            .font_family(FONT_SANS)
                            .font_weight(FontWeight::BOLD)
                            .text_color(rgb(theme.text))
                            .child(lang.t("Settings")),
                    )
                    .child(
                        div()
                            .text_size(px(13.5))
                            .line_height(relative(1.5))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(
                                lang.t("Make Miyu feel like yours. Changes save automatically."),
                            ),
                    ),
            );

        // ---- Appearance ---------------------------------------------------
        let theme_control = animated_segments(
            "theme-segments",
            vec![
                Segment::new(
                    "theme-dark",
                    lang.t("Dark"),
                    cx.listener(|this, _: &ClickEvent, _, cx| this.set_theme(ThemeMode::Dark, cx)),
                )
                .icon(icons::MOON),
                Segment::new(
                    "theme-light",
                    lang.t("Light"),
                    cx.listener(|this, _: &ClickEvent, _, cx| this.set_theme(ThemeMode::Light, cx)),
                )
                .icon(icons::SUN),
            ],
            usize::from(settings.theme == ThemeMode::Light),
            88.0,
            &theme,
        );

        // Language trigger: 42 px tall, 208 px minimum, accent outline while open.
        let language_open = self.language_menu_open;
        let language_menu_seq = self.language_menu_seq;
        let trigger_hover = theme.surface_hover;
        let trigger_border = if language_open {
            theme.accent
        } else {
            theme.border_strong
        };
        let language_trigger = div()
            .id("language-trigger")
            .flex()
            .items_center()
            .justify_between()
            .gap(px(12.0))
            .h(px(LANG_TRIGGER_H))
            .min_w(px(LANG_TRIGGER_MIN_W))
            .pl(px(14.0))
            .pr(px(12.0))
            .rounded(px(12.0))
            .bg(rgb(if language_open {
                theme.surface_hover
            } else {
                theme.bg
            }))
            .border_1()
            .border_color(rgb(if language_open {
                theme.accent
            } else {
                theme.border
            }))
            .text_color(rgb(theme.text))
            .cursor_pointer()
            .hover(move |style| {
                style
                    .bg(rgb(trigger_hover))
                    .border_color(rgb(trigger_border))
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _: &MouseDownEvent, window, cx| {
                    // Same as the options: keep root focus (Esc) and let the
                    // click toggle the menu instead of click-outside closing it.
                    window.focus(&this.focus_handle, cx);
                    cx.stop_propagation();
                }),
            )
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_language_menu(cx)))
            .child(
                div()
                    .text_size(px(13.5))
                    .line_height(relative(1.2))
                    .font_family(FONT_SANS)
                    .font_weight(FontWeight::MEDIUM)
                    .child(settings.language.label(lang)),
            )
            .child(icon_c(
                if language_open {
                    icons::CHEVRON_UP
                } else {
                    icons::CHEVRON_DOWN
                },
                15.0,
                rgb(if language_open {
                    theme.accent
                } else {
                    theme.text_muted
                }),
            ));
        let language_anchor_id = ElementId::from(LANG_ANCHOR_ID);
        let language_trigger = div()
            .relative()
            .flex_none()
            .child(language_trigger)
            .child(anchor_probe(language_anchor_id.clone()));

        // Floating popover content (rendered only while open). It is a normal
        // `Div` in flow terms only for the deferred layer below; the layer
        // itself is an absolutely positioned, deferred `anchored()` sibling of
        // the scroll content, so it never reflows the card and is never clipped.
        let popover_panel = if language_open {
            let mut options = div().flex().flex_row().flex_wrap().gap(px(4.0)).w_full();
            for language in Language::ALL {
                if language == Language::System {
                    continue;
                }
                let active = settings.language == language;
                options = options.child(
                    language_option(
                        language,
                        language.label(lang),
                        lang.native_name(),
                        active,
                        &theme,
                        cx,
                    )
                    .w(px(LANG_OPTION_W)),
                );
            }
            let system_active = settings.language == Language::System;
            let panel = div()
                .id("language-menu")
                .flex()
                .flex_col()
                .w(px(LANG_POPOVER_W))
                .p(px(6.0))
                .rounded(px(16.0))
                .bg(rgb(theme.surface_raised))
                .border_1()
                .border_color(rgb(theme.border_strong))
                .occlude()
                // Clicks on the panel's padding must not reach the root's
                // click-outside handler; options stop propagation themselves.
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|this, _: &MouseDownEvent, window, cx| {
                        window.focus(&this.focus_handle, cx);
                        cx.stop_propagation();
                    }),
                )
                .child(
                    language_option(
                        Language::System,
                        lang.t("System"),
                        lang.native_name(),
                        system_active,
                        &theme,
                        cx,
                    )
                    .w_full(),
                )
                .child(
                    div()
                        .h(px(1.0))
                        .w_full()
                        .bg(rgb(theme.border))
                        .mt(px(6.0))
                        .mb(px(6.0)),
                )
                .child(options)
                .with_animation(
                    ("language-popover", language_menu_seq),
                    Animation::new(Duration::from_millis(180)).with_easing(ease_out_quint()),
                    move |el, t| {
                        el.opacity(t)
                            // Slide the last 6 px up into place while fading in.
                            .top(px(6.0 * (1.0 - t)))
                            // Ramp the shadow ink by t³ to avoid shadow show-through.
                            .shadow(popover_shadow(&theme, t * t * t))
                    },
                );
            Some(panel)
        } else {
            None
        };

        let popover_layer = popover_panel.map(|panel| {
            // The probe recorded the trigger's window bounds on the previous
            // frame. Opening the popover does not move the trigger (the layer is
            // deferred/absolute and out of flow), so those are still current.
            let fallback = Bounds::new(
                point(
                    px((viewport_w
                        - SIDEBAR_WIDTH
                        - MAIN_PAD_X
                        - CARD_PAD_X
                        - 1.0
                        - LANG_TRIGGER_MIN_W)
                        .max(16.0)),
                    px(340.0),
                ),
                size(px(LANG_TRIGGER_MIN_W), px(LANG_TRIGGER_H)),
            );
            let anchor = anchor_bounds(&language_anchor_id).unwrap_or(fallback);
            deferred(
                anchored()
                    // Popover's top-right corner on the trigger's bottom-right
                    // corner: right-aligned dropdown, 8 px below the trigger.
                    .anchor(Anchor::TopRight)
                    .attach(anchor, Anchor::BottomRight)
                    .offset(point(px(0.0), px(LANG_POPOVER_GAP)))
                    // Flip above the trigger when there is no room below and keep
                    // a 12 px safety margin from every window edge.
                    .snap_to_window_with_margin(px(12.0))
                    .child(panel),
            )
            // Paint after every normal element in the tree, above the cards.
            .with_priority(20)
        });

        let scale_toggle = animated_toggle("toggle-scale", settings.integer_scale, &theme)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_pixel_scale(cx)));

        let ff_options = [2u32, 3, 4, 6];
        let ff_active = ff_options
            .iter()
            .position(|&speed| speed == settings.fast_forward_speed)
            .unwrap_or(0);
        let mut ff_segments = Vec::with_capacity(ff_options.len());
        for speed in ff_options {
            let label: &'static str = match speed {
                2 => "2×",
                3 => "3×",
                4 => "4×",
                _ => "6×",
            };
            ff_segments.push(Segment::new(
                ("ff-speed", speed as usize),
                label,
                cx.listener(move |this, _: &ClickEvent, _, cx| this.set_ff_speed(speed, cx)),
            ));
        }
        let ff_control =
            animated_segments("ff-speed-segments", ff_segments, ff_active, 46.0, &theme);

        let appearance = settings_card(&theme)
            .child(card_header(
                &theme,
                icons::SUN,
                lang.t("Appearance"),
                lang.t("Theme, pixels and fast-forward"),
            ))
            .child(setting_row(
                &theme,
                lang.t("Theme"),
                lang.t("Dark is tuned for low-light sessions; Light keeps things airy."),
                theme_control,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Language"),
                lang.t(
                    "Interface language. Follow the Windows display language, or set it explicitly.",
                ),
                language_trigger,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Pixel-perfect scaling"),
                lang.t(
                    "Integer-scale the game canvas with nearest-neighbour pixels. Turn off to fill the stage.",
                ),
                scale_toggle,
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Fast-forward speed"),
                lang.t(
                    "How fast fast-forward runs above normal speed, whether toggled in the player or held with Tab.",
                ),
                ff_control,
                true,
            ));

        // ---- Audio --------------------------------------------------------
        let audio_toggle = animated_toggle("toggle-audio", settings.audio_enabled, &theme)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_audio_enabled(cx)));
        let mute_toggle = animated_toggle("toggle-mute", settings.muted, &theme)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.toggle_mute(cx)));

        let mut volume_bar = div().flex().items_center().gap(px(2.0)).h(px(32.0));
        let filled = (volume * 10.0).ceil() as usize;
        for i in 0..10 {
            volume_bar = volume_bar.child(div().w(px(11.0)).h(px(5.0)).rounded_full().bg(
                if i < filled && settings.audio_enabled && !settings.muted {
                    rgb(theme.accent)
                } else {
                    rgb(theme.border_strong)
                },
            ));
        }
        let volume_button = |id: &'static str, icon_path: &'static str| {
            div()
                .id(id)
                .flex()
                .items_center()
                .justify_center()
                .flex_none()
                .size(px(32.0))
                .rounded(px(9.0))
                .bg(rgb(theme.bg))
                .border_1()
                .border_color(rgb(theme.border))
                .text_color(rgb(theme.text_muted))
                .cursor_pointer()
                .hover(|style| {
                    style
                        .bg(rgb(theme.surface_hover))
                        .border_color(rgb(theme.border_strong))
                        .text_color(rgb(theme.text))
                })
                .child(icon_c(icon_path, 14.0, rgb(theme.text_muted)))
        };
        let volume_minus = volume_button("volume-minus", icons::MINUS)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.adjust_volume(-0.05, cx)));
        let volume_plus = volume_button("volume-plus", icons::PLUS)
            .on_click(cx.listener(|this, _: &ClickEvent, _, cx| this.adjust_volume(0.05, cx)));
        let volume_control = div()
            .flex()
            .items_center()
            .gap(px(8.0))
            .child(volume_minus)
            .child(volume_bar)
            .child(
                div()
                    .w(px(38.0))
                    .text_size(px(12.5))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(rgb(theme.text_muted))
                    .text_right()
                    .child(format!("{volume_percent}%")),
            )
            .child(volume_plus);

        let sample_rate = self.audio.sample_rate().to_string();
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
                &[&sample_rate],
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

        // ---- Controls -----------------------------------------------------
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
                .gap(px(12.0))
                .px(px(CARD_PAD_X))
                .pt(px(4.0))
                .pb(px(16.0))
                .w_full()
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .flex_wrap()
                        .gap(px(8.0))
                        .w_full()
                        .children(binding_rows(&theme, lang, &settings.keymap, rebind, bind_w, cx)),
                )
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_between()
                        .gap(px(14.0))
                        .mt(px(2.0))
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .text_size(px(12.5))
                                .line_height(relative(1.45))
                                .font_family(FONT_SANS)
                                .text_color(rgb(theme.text_muted))
                                .child(lang.t(
                                    "Bindings are stored in settings.json. Keys already in use are swapped automatically.",
                                )),
                        )
                        .child(
                            div()
                                .id("reset-keymap")
                                .flex()
                                .items_center()
                                .gap(px(7.0))
                                .flex_none()
                                .h(px(34.0))
                                .px(px(12.0))
                                .rounded(px(10.0))
                                .bg(rgb(theme.bg))
                                .border_1()
                                .border_color(rgb(theme.border))
                                .text_color(rgb(theme.text_muted))
                                .text_size(px(13.0))
                                .line_height(relative(1.0))
                                .font_family(FONT_SANS)
                                .font_weight(FontWeight::MEDIUM)
                                .cursor_pointer()
                                .hover(|style| {
                                    style
                                        .bg(rgb(theme.surface_hover))
                                        .border_color(rgb(theme.border_strong))
                                        .text_color(rgb(theme.text))
                                })
                                .on_click(
                                    cx.listener(|this, _: &ClickEvent, _, cx| this.reset_keymap(cx)),
                                )
                                .child(icon_c(icons::REFRESH, 14.0, rgb(theme.text_muted)))
                                .child(lang.t("Reset to defaults")),
                        ),
                ),
        );

        // ---- App shortcuts ------------------------------------------------
        let shortcut = |key: &'static str, label: &'static str| {
            div()
                .flex()
                .items_center()
                .gap(px(8.0))
                .flex_none()
                .child(keycap(&theme, key))
                .child(
                    div()
                        .text_size(px(13.0))
                        .line_height(relative(1.3))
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
                    .gap_x(px(24.0))
                    .gap_y(px(12.0))
                    .px(px(CARD_PAD_X))
                    .pb(px(16.0))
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

        // ---- Library folders ---------------------------------------------
        let mut folders_card = settings_card(&theme).child(card_header(
            &theme,
            icons::FOLDER,
            lang.t("Library folders"),
            lang.t("Scanned for .gb, .gbc and .gba files"),
        ));
        if library_dirs.is_empty() {
            folders_card = folders_card.child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(9.0))
                    .px(px(CARD_PAD_X))
                    .pb(px(16.0))
                    .pt(px(2.0))
                    .child(icon_c(icons::FOLDER, 16.0, rgb(theme.text_faint)))
                    .child(
                        div()
                            .text_size(px(13.0))
                            .line_height(relative(1.45))
                            .font_family(FONT_SANS)
                            .text_color(rgb(theme.text_muted))
                            .child(lang.t("No folders yet. Add one to build your library.")),
                    ),
            );
        } else {
            let mut list = div()
                .flex()
                .flex_col()
                .gap(px(2.0))
                .w_full()
                .px(px(CARD_PAD_X))
                .pb(px(10.0));
            for (index, dir) in library_dirs.iter().enumerate() {
                let label = crate::app::display_path(dir);
                let del_path = dir.clone();
                let del_btn = div()
                    .id(("remove-lib", index))
                    .flex()
                    .items_center()
                    .justify_center()
                    .flex_none()
                    .size(px(32.0))
                    .rounded(px(9.0))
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
                    .child(icon_c(icons::TRASH, 15.0, rgb(theme.text_faint)));
                list = list.child(
                    div()
                        .id(("lib-row", index))
                        .flex()
                        .items_center()
                        .gap(px(10.0))
                        .h(px(46.0))
                        .px(px(10.0))
                        .rounded(px(12.0))
                        .hover(|style| style.bg(rgb(theme.surface_hover)))
                        .child(icon_c(icons::FOLDER, 16.0, rgb(theme.text_muted)))
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .text_size(px(12.5))
                                .line_height(relative(1.3))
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
                .gap(px(10.0))
                .px(px(CARD_PAD_X))
                .pb(px(16.0))
                .pt(px(4.0))
                .child(
                    div()
                        .id("settings-add-folder")
                        .flex()
                        .items_center()
                        .gap(px(7.0))
                        .flex_none()
                        .h(px(36.0))
                        .px(px(14.0))
                        .rounded(px(10.0))
                        .bg(rgb(theme.primary))
                        .text_color(rgb(theme.primary_text))
                        .text_size(px(13.0))
                        .line_height(relative(1.0))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::SEMIBOLD)
                        .cursor_pointer()
                        .hover(|style| style.bg(rgb(theme.primary_hover)))
                        .on_click(cx.listener(|this, _: &ClickEvent, _, cx| {
                            this.open_browser(BrowserMode::AddFolder, cx)
                        }))
                        .child(icon_c(icons::PLUS, 14.0, rgb(theme.primary_text)))
                        .child(lang.t("Add folder")),
                )
                .child(
                    div()
                        .id("settings-rescan")
                        .flex()
                        .items_center()
                        .gap(px(7.0))
                        .flex_none()
                        .h(px(36.0))
                        .px(px(14.0))
                        .rounded(px(10.0))
                        .bg(rgb(theme.bg))
                        .border_1()
                        .border_color(rgb(theme.border))
                        .text_color(rgb(theme.text))
                        .text_size(px(13.0))
                        .line_height(relative(1.0))
                        .font_family(FONT_SANS)
                        .font_weight(FontWeight::MEDIUM)
                        .cursor_pointer()
                        .hover(|style| {
                            style
                                .bg(rgb(theme.surface_hover))
                                .border_color(rgb(theme.border_strong))
                        })
                        .on_click(
                            cx.listener(|this, _: &ClickEvent, _, cx| this.rescan_library(cx)),
                        )
                        .child(icon_c(icons::REFRESH, 14.0, rgb(theme.text)))
                        .child(lang.t("Rescan library")),
                ),
        );

        // ---- About --------------------------------------------------------
        let (core_label, core_color) = match &core_info {
            Ok(info) => (
                format!("Miyu {} · C ABI {}", info.version, info.abi),
                theme.text_muted,
            ),
            Err(err) => (i18n::tf(lang, "Unavailable · {0}", &[err]), theme.danger),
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
                    .flex_none()
                    .text_size(px(12.5))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(rgb(theme.text_muted))
                    .child("v0.1.0"),
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Emulation core"),
                lang.t("Loaded at runtime through the versioned C ABI."),
                div()
                    .flex_none()
                    .max_w(px(400.0))
                    .text_right()
                    .text_size(px(12.5))
                    .line_height(relative(1.35))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(rgb(core_color))
                    .child(core_label),
                false,
            ))
            .child(setting_row(
                &theme,
                lang.t("Core library"),
                lang.t("Override with the MIYU_DLL environment variable if needed."),
                div()
                    .flex_none()
                    .max_w(px(380.0))
                    .overflow_hidden()
                    .text_ellipsis()
                    .text_size(px(12.5))
                    .line_height(relative(1.3))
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
                    .flex_none()
                    .text_size(px(12.5))
                    .font_family(FONT_MONO)
                    .font_weight(FontWeight::MEDIUM)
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
            .gap(px(16.0))
            .w_full()
            .max_w(px(MAX_INNER))
            .child(header)
            .child(appearance)
            .child(audio)
            .child(controls_card)
            .child(shortcuts)
            .child(folders_card)
            .child(about);

        div()
            .id("settings-scroll")
            .relative()
            .flex()
            .flex_col()
            .items_center()
            .flex_1()
            .min_h(px(0.0))
            .w_full()
            .h_full()
            .overflow_y_scroll()
            .px(px(MAIN_PAD_X))
            .pt(px(26.0))
            .pb(px(36.0))
            // Wheel/trackpad scrolling while the popover is open dismisses it so
            // the floating panel can never drift away from the trigger. The event
            // keeps bubbling, so the scroll itself still happens.
            .on_scroll(cx.listener(|this, _: &ScrollEvent, _, cx| this.close_language_menu(cx)))
            .child(content)
            // Page-level overlay layer: a deferred, anchored, absolute sibling of
            // the scroll content. It paints above every card, is not clipped by
            // them or by the scroll viewport, and adds no flow height to the page.
            .when_some(popover_layer, |this, layer| this.child(layer))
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
        let hover_bg = if waiting {
            theme.accent_soft
        } else {
            theme.surface_hover
        };
        let hover_border = if waiting {
            theme.accent
        } else {
            theme.border_strong
        };
        let right: AnyElement = if waiting {
            div()
                .text_size(px(12.5))
                .line_height(relative(1.0))
                .font_family(FONT_MONO)
                .font_weight(FontWeight::MEDIUM)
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
                .gap(px(10.0))
                .flex_none()
                .w(px(width))
                .h(px(46.0))
                .px(px(12.0))
                .rounded(px(11.0))
                .bg(rgb(if waiting { theme.accent_soft } else { theme.bg }))
                .border_1()
                .border_color(rgb(border))
                .cursor_pointer()
                .hover(move |style| style.bg(rgb(hover_bg)).border_color(rgb(hover_border)))
                .on_click(
                    cx.listener(move |this, _: &ClickEvent, _, cx| this.begin_rebind(button, cx)),
                )
                .child(
                    div()
                        .text_size(px(14.0))
                        .line_height(relative(1.2))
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
