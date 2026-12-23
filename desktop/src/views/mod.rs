// SPDX-License-Identifier: MPL-2.0
//! View rendering for the Miyu desktop app.

use std::path::Path;
use std::time::Duration;

mod file_browser;
mod home;
mod library;
mod player;
mod settings;
mod sidebar;
mod titlebar;

use gpui::{
    Animation, AnimationExt as _, AnyElement, Context, IntoElement, ParentElement, Styled, Window,
    div, ease_out_quint, px, rgb,
};

use crate::app::{AppView, Page, ToastKind};
use crate::i18n::{self, Lang};
use crate::icons::{self, icon_c};
use crate::library::Platform;
use crate::theme::{FONT_SANS, FONT_SERIF, FONT_SERIF_CJK, type_scale};

impl AppView {
    pub(crate) fn render_main(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let content = match self.page {
            Page::Play => {
                if self.session.is_some() {
                    self.render_player(window, cx).into_any_element()
                } else {
                    self.render_home(window, cx).into_any_element()
                }
            }
            Page::Library => self.render_library(window, cx).into_any_element(),
            Page::Settings => self.render_settings(window, cx).into_any_element(),
        };
        // A short fade/slide plays whenever the page, theme, language or session
        // presence changes, so navigation and theme switches never jump abruptly.
        let anim_key = (self.page as u64)
            | (u64::from(self.theme.dark) << 2)
            | (u64::from(self.session.is_some()) << 3)
            | ((self.lang as u64) << 4);
        // The full-window player owns every pixel of the client area: a fade is
        // welcome, but sliding the stage down 8 px would expose the root canvas at
        // the top edge for a few frames.
        let full_window_player =
            self.page == Page::Play && self.session.is_some() && self.settings.fill_window;
        div()
            .flex()
            .flex_col()
            .flex_1()
            .min_w(px(0.0))
            .min_h(px(0.0))
            .h_full()
            .relative()
            .child(content)
            .with_animation(
                ("page-content", anim_key),
                Animation::new(Duration::from_millis(220)).with_easing(ease_out_quint()),
                move |el, t| {
                    if full_window_player {
                        el.opacity(t)
                    } else {
                        el.opacity(t).top(px(8.0 * (1.0 - t)))
                    }
                },
            )
            .into_any_element()
    }

    pub(crate) fn render_overlay(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        if self.overlay.is_some() {
            let overlay = self.render_file_browser(window, cx).into_any_element();
            Some(
                div()
                    .absolute()
                    .inset_0()
                    .child(overlay)
                    .with_animation(
                        "browser-overlay",
                        Animation::new(Duration::from_millis(180)).with_easing(ease_out_quint()),
                        |el, t| el.opacity(t),
                    )
                    .into_any_element(),
            )
        } else {
            None
        }
    }

    pub(crate) fn render_toast(&mut self, _cx: &mut Context<Self>) -> Option<AnyElement> {
        let toast = self.toast.clone()?;
        let toast_seq = self.toast_seq;
        let theme = self.theme();
        // In the full-window player the floating dock occupies the bottom edge:
        // lift the toast above it while the chrome is revealed so it never covers
        // the transport buttons. Keep the familiar corner position otherwise.
        let base_bottom = if self.fill_window_active() && self.player_chrome_shown() {
            146.0
        } else {
            22.0
        };
        // Icon and copy colors are chosen so every toast stays >= 4.5:1 in both
        // themes: success copy uses `theme.text` on `accent_soft` (accent copy on
        // that peach is only 4.30:1 in light), error keeps danger on danger_soft.
        let (icon_path, icon_color, text_color, bg) = match toast.kind {
            ToastKind::Info => (icons::INFO, theme.text, theme.text, theme.surface_raised),
            ToastKind::Success => (icons::CHECK, theme.success, theme.text, theme.accent_soft),
            ToastKind::Error => (icons::ALERT, theme.danger, theme.danger, theme.danger_soft),
        };
        Some(
            div()
                .absolute()
                .bottom(px(base_bottom))
                .right(px(24.0))
                .flex()
                .justify_end()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(8.0))
                        .h(px(38.0))
                        .px(px(14.0))
                        .rounded_full()
                        .bg(rgb(bg))
                        .border_1()
                        .border_color(rgb(theme.border_strong))
                        .shadow(theme.popover_shadow())
                        .text_color(rgb(text_color))
                        .child(icon_c(icon_path, 14.0, rgb(icon_color)))
                        .child(
                            div()
                                // Error/path copy can be arbitrarily long; cap the
                                // pill so it never runs past the left window edge
                                // and ellipsize instead.
                                .min_w(px(0.0))
                                .max_w(px(560.0))
                                .overflow_hidden()
                                .whitespace_nowrap()
                                .text_ellipsis()
                                .text_size(px(type_scale::BODY))
                                .font_family(FONT_SANS)
                                .font_weight(gpui::FontWeight::MEDIUM)
                                .child(toast.message),
                        ),
                )
                .with_animation(
                    ("toast", toast_seq),
                    Animation::new(Duration::from_millis(200)).with_easing(ease_out_quint()),
                    move |el, t| el.opacity(t).bottom(px(base_bottom - 8.0 * (1.0 - t))),
                )
                .into_any_element(),
        )
    }
}

pub(crate) fn rel_time(lang: Lang, timestamp: u64) -> String {
    rel_time_at(lang, crate::app::now_unix(), timestamp)
}

/// Relative "time ago" label against an explicit clock.
///
/// Views read `now_unix()` once per render and pass it to every row, so all
/// labels in one frame agree (and a list of N cards does not issue N clock
/// reads). Future timestamps (clock skew) saturate to "Just now".
pub(crate) fn rel_time_at(lang: Lang, now: u64, timestamp: u64) -> String {
    let diff = now.saturating_sub(timestamp);
    i18n::relative_time(lang, diff)
}

/// ASCII case-insensitive substring test without allocating an uppercased copy
/// of `haystack`. Title heuristics run for every cover and poster on every
/// frame, so avoiding those temporary Strings matters on non-Latin titles too.
pub(crate) fn contains_ignore_ascii_case(haystack: &str, needle: &str) -> bool {
    let hay = haystack.as_bytes();
    let pat = needle.as_bytes();
    if pat.is_empty() {
        return true;
    }
    if pat.len() > hay.len() {
        return false;
    }
    hay.windows(pat.len())
        .any(|window| window.eq_ignore_ascii_case(pat))
}

/// Uppercase platform legend used by the home poster and shelf (the long
/// platform names are static, so no per-row `to_uppercase` allocation).
pub(crate) fn platform_upper(platform: Platform) -> &'static str {
    match platform {
        Platform::Gb => "GAME BOY",
        Platform::Gbc => "GAME BOY COLOR",
        Platform::Gba => "GAME BOY ADVANCE",
        Platform::Sgb => "SUPER GAME BOY",
    }
}

/// Lexical comparison key for a ROM path: forward slashes folded to '\', a
/// Windows verbatim prefix stripped and ASCII/Unicode lowercased. This mirrors
/// `library::state_key`'s normalization without touching the filesystem.
fn lexical_path_key(path: &Path) -> String {
    let mut text = path.to_string_lossy().replace('/', "\\");
    if let Some(rest) = text.strip_prefix(r"\\?\UNC\") {
        text = format!(r"\\{rest}");
    } else if let Some(rest) = text.strip_prefix(r"\\?\") {
        text = rest.to_string();
    }
    text.to_lowercase()
}

/// Split a Windows verbatim prefix off a path string. `\\?\UNC\server\share`
/// becomes `\\server\share`; `\\?\C:\...` becomes `C:\...`.
fn split_verbatim(s: &str) -> (&str, &str) {
    if let Some(rest) = s.strip_prefix(r"\\?\UNC\") {
        (r"\\", rest)
    } else if let Some(rest) = s.strip_prefix(r"\\?\") {
        ("", rest)
    } else {
        ("", s)
    }
}

fn path_bytes_eq(a: &str, b: &str) -> bool {
    let (ap, ar) = split_verbatim(a);
    let (bp, br) = split_verbatim(b);
    let mut ai = ap.bytes().chain(ar.bytes()).map(|byte| {
        if byte == b'/' {
            b'\\'
        } else {
            byte.to_ascii_lowercase()
        }
    });
    let mut bi = bp.bytes().chain(br.bytes()).map(|byte| {
        if byte == b'/' {
            b'\\'
        } else {
            byte.to_ascii_lowercase()
        }
    });
    loop {
        match (ai.next(), bi.next()) {
            (Some(x), Some(y)) if x == y => continue,
            (Some(_), Some(_)) | (None, Some(_)) | (Some(_), None) => return false,
            (None, None) => return true,
        }
    }
}

fn path_unicode_eq(a: &str, b: &str) -> bool {
    let (ap, ar) = split_verbatim(a);
    let (bp, br) = split_verbatim(b);
    let fold = |ch: char| {
        let ch = if ch == '/' { '\\' } else { ch };
        ch.to_lowercase()
    };
    let mut ai = ap.chars().chain(ar.chars()).flat_map(fold);
    let mut bi = bp.chars().chain(br.chars()).flat_map(fold);
    loop {
        match (ai.next(), bi.next()) {
            (Some(x), Some(y)) if x == y => continue,
            (Some(_), Some(_)) | (None, Some(_)) | (Some(_), None) => return false,
            (None, None) => return true,
        }
    }
}

/// Whether two paths refer to the same ROM, tolerating the case, separator and
/// verbatim-prefix differences `state_key` already treats as identical.
///
/// The comparison is allocation-free for valid-UTF-8 paths (an ASCII byte fast
/// path covers almost every path; non-ASCII names fold case per char), so it
/// is safe to use in per-tile render loops.
pub(crate) fn same_rom(a: &Path, b: &Path) -> bool {
    if a == b {
        return true;
    }
    if let (Some(a), Some(b)) = (a.to_str(), b.to_str()) {
        return if a.is_ascii() && b.is_ascii() {
            path_bytes_eq(a, b)
        } else {
            path_unicode_eq(a, b)
        };
    }
    lexical_path_key(a) == lexical_path_key(b)
}

/// CJK ideographs, kana and CJK/full-width punctuation covered by the paired
/// Noto Serif SC display face.
fn is_cjk_display(ch: char) -> bool {
    matches!(ch as u32,
        0x3000..=0x30FF | 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF | 0xFF00..=0xFFEF | 0x20000..=0x2FA1F
    )
}

/// Whether display copy is Latin-only and therefore uses Fraunces (and its
/// italic/metrics); CJK copy uses Noto Serif SC instead.
pub(crate) fn uses_latin_serif(text: &str) -> bool {
    !text.is_empty()
        && text.chars().all(|ch| {
            ch.is_ascii()
                || ('\u{00A0}'..='\u{024F}').contains(&ch)
                || ('\u{2000}'..='\u{206F}').contains(&ch)
        })
}

/// Font family for editorial display copy: Fraunces for Latin/extended Latin,
/// Noto Serif SC for Chinese/Japanese, and `None` (UI sans) for Cyrillic and
/// other scripts outside the bundled display pair.
pub(crate) fn serif_family(text: &str) -> Option<&'static str> {
    if text.is_empty() {
        return None;
    }
    let mut cjk = false;
    for ch in text.chars() {
        if is_cjk_display(ch) {
            cjk = true;
        } else if ch.is_ascii()
            || ('\u{00A0}'..='\u{024F}').contains(&ch)
            || ('\u{2000}'..='\u{206F}').contains(&ch)
        {
        } else {
            return None;
        }
    }
    Some(if cjk { FONT_SERIF_CJK } else { FONT_SERIF })
}

/// Whether display copy is eligible for one of the bundled serif faces.
pub(crate) fn uses_serif(text: &str) -> bool {
    serif_family(text).is_some()
}

/// ROM headers and file stems sometimes arrive as lowercase slugs. Present them
/// as shelf titles rather than raw filenames (shared by Home and Library).
pub(crate) fn display_title(title: &str) -> String {
    let trimmed = title.trim();
    if trimmed.is_ascii() {
        let head = trimmed.split('-').next().unwrap_or(trimmed).trim();
        if trimmed.chars().any(|c| c.is_ascii_lowercase()) || trimmed.contains('-') {
            return head.to_uppercase();
        }
    }
    trimmed.to_string()
}

/// The big word on a cover. Short titles show in full; long ones are edited
/// down to the most distinctive word so the display line stays large instead
/// of shrinking to fit.
pub(crate) fn cover_display(title: &str) -> String {
    let title = title.trim();
    if title.is_empty() {
        return "?".to_string();
    }
    if !uses_serif(title) {
        let mut out: String = title.chars().take(6).collect();
        if title.chars().count() > 6 {
            out.push('…');
        }
        return out;
    }
    if title.chars().count() <= 9 {
        return title.to_string();
    }
    const STOPWORDS: [&str; 16] = [
        "THE", "OF", "AND", "A", "AN", "DE", "LA", "LE", "EL", "EN", "DER", "DIE", "DAS", "IL",
        "I", "E",
    ];
    let words: Vec<&str> = title.split_whitespace().collect();
    if words.len() > 1 {
        for word in words.iter().rev() {
            let clean: String = word
                .trim_matches(|ch: char| !ch.is_alphanumeric())
                .to_string();
            let count = clean.chars().count();
            if count >= 4
                && !STOPWORDS
                    .iter()
                    .any(|stop| clean.eq_ignore_ascii_case(stop))
            {
                return clean.chars().take(11).collect();
            }
        }
    }
    title.chars().take(11).collect()
}

/// Short, title-cased label printed on a cover plate. Known shelf names keep
/// their cover form ("Balatro", "Fire"); other titles are edited down to a
/// distinctive word so a plate never truncates mid-word. Shared by the Home
/// shelf and the Library grid so one game reads the same in both places; the
/// "Fire" shorthand only applies to Pokémon Fire titles, not e.g. Fire Emblem.
pub(crate) fn cover_label(title: &str) -> String {
    let base = display_title(title);
    if contains_ignore_ascii_case(&base, "KORO") {
        return "KORO".to_string();
    }
    if contains_ignore_ascii_case(&base, "BALATRO") {
        return "Balatro".to_string();
    }
    if contains_ignore_ascii_case(&base, "POK") && contains_ignore_ascii_case(&base, "FIRE") {
        return "Fire".to_string();
    }
    let short = cover_display(&base);
    if uses_serif(&short) {
        let mut chars = short.chars();
        match chars.next() {
            Some(first) => {
                let mut out = first.to_uppercase().collect::<String>();
                out.push_str(&chars.as_str().to_lowercase());
                out
            }
            None => short,
        }
    } else {
        short
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn relative_time_uses_the_supplied_clock_and_saturates_future_stamps() {
        let now = 1_800_000_000u64;
        assert_eq!(rel_time_at(Lang::En, now, now), "Just now");
        assert_eq!(rel_time_at(Lang::En, now, now - 59), "Just now");
        assert_eq!(rel_time_at(Lang::En, now, now - 60), "1m ago");
        assert_eq!(rel_time_at(Lang::En, now, now - 125), "2m ago");
        assert_eq!(rel_time_at(Lang::En, now, now - 7_200), "2h ago");
        assert_eq!(rel_time_at(Lang::En, now, now - 3 * 86_400), "3d ago");
        assert_eq!(rel_time_at(Lang::En, now, now - 14 * 86_400), "2w ago");
        // Clock skew must never render a negative age.
        assert_eq!(rel_time_at(Lang::En, now, now + 500), "Just now");
        assert_eq!(rel_time_at(Lang::ZhHans, now, now - 125), "2 分钟前");
        // The one-argument convenience wrapper agrees with a fresh clock.
        let fresh = crate::app::now_unix();
        assert_eq!(rel_time(Lang::En, fresh), "Just now");
    }

    #[test]
    fn ascii_case_insensitive_search_matches_without_uppercasing() {
        assert!(contains_ignore_ascii_case("Pokemon FireRed", "FIRE"));
        assert!(contains_ignore_ascii_case("pokemon firered", "POK"));
        assert!(contains_ignore_ascii_case("The Legend of ZELDA", "zelda"));
        assert!(contains_ignore_ascii_case("Balatro", "BALATRO"));
        assert!(contains_ignore_ascii_case("anything", ""));
        assert!(!contains_ignore_ascii_case("Fire Emblem", "POK"));
        assert!(!contains_ignore_ascii_case("KORO", "KORO2"));
        assert!(!contains_ignore_ascii_case("", "K"));
    }

    #[test]
    fn cover_labels_edit_long_titles_down_and_only_pokemon_fire_reads_fire() {
        assert_eq!(cover_label("koro"), "KORO");
        assert_eq!(cover_label("Koro's Adventure"), "KORO");
        assert_eq!(cover_label("balatro-gba-v0.3.1"), "Balatro");
        assert_eq!(cover_label("POKEMON FIRE"), "Fire");
        assert_eq!(cover_label("Pokemon FireRed"), "Fire");
        // Fire Emblem is not Pokémon Fire: the old Home heuristic mislabelled it.
        assert_eq!(cover_label("Fire Emblem"), "Emblem");
        assert_ne!(cover_label("Fire Emblem"), "Fire");
        assert_eq!(cover_label("The Legend of Zelda"), "Zelda");
        assert_eq!(cover_label("Super Mario World"), "World");
        assert_eq!(cover_label("Tetris"), "Tetris");
        assert_eq!(cover_label("   "), "?");
        // CJK titles are never title-cased and stay in the paired Noto Serif
        // display face instead of being clipped to six glyphs.
        assert_eq!(cover_label("宝可梦水银"), "宝可梦水银");
        assert_eq!(cover_label("星之卡比梦之泉"), "星之卡比梦之泉");
    }

    #[test]
    fn display_title_presents_slugs_and_keeps_cjk_titles() {
        assert_eq!(display_title("  koro  "), "KORO");
        assert_eq!(display_title("pokemon-fire"), "POKEMON");
        assert_eq!(display_title("POKEMON FIRE"), "POKEMON FIRE");
        assert_eq!(display_title("宝可梦水银"), "宝可梦水银");
    }

    #[test]
    fn serif_pair_picks_fraunces_for_latin_and_noto_for_cjk() {
        assert_eq!(serif_family("Pokémon Fire"), Some(FONT_SERIF));
        assert_eq!(serif_family("Café"), Some(FONT_SERIF));
        assert_eq!(serif_family("宝可梦水银"), Some(FONT_SERIF_CJK));
        assert_eq!(serif_family("星之卡比 梦之泉"), Some(FONT_SERIF_CJK));
        // Mixed Latin + CJK copy falls into the CJK face (which covers Latin).
        assert_eq!(serif_family("POKEMON 水银"), Some(FONT_SERIF_CJK));
        assert_eq!(serif_family("Покемон"), None);
        assert_eq!(serif_family(""), None);
        assert!(uses_serif("宝可梦"));
        assert!(uses_latin_serif("Pokémon Fire"));
        assert!(!uses_latin_serif("宝可梦"));
        assert!(!uses_serif("Покемон"));
    }

    #[test]
    fn serif_language_pair_uses_noto_for_chinese_and_japanese_only() {
        assert_eq!(i18n::serif_font(Lang::En), FONT_SERIF);
        assert_eq!(i18n::serif_font(Lang::ZhHans), FONT_SERIF_CJK);
        assert_eq!(i18n::serif_font(Lang::ZhHant), FONT_SERIF_CJK);
        assert_eq!(i18n::serif_font(Lang::Ja), FONT_SERIF_CJK);
        assert_eq!(i18n::serif_font(Lang::Ru), FONT_SANS);
        assert!(i18n::lang_uses_serif(Lang::ZhHans));
        assert!(!i18n::lang_uses_serif(Lang::Ru));
    }

    #[test]
    fn platform_legend_is_uppercase_for_every_platform() {
        for platform in Platform::ALL {
            let label = platform_upper(platform);
            assert_eq!(label, platform.long().to_uppercase());
            assert_eq!(label, label.to_ascii_uppercase());
        }
    }

    #[test]
    fn same_rom_tolerates_case_separators_and_verbatim_prefix() {
        let canonical = Path::new(r"C:\ROMs\Koro.gbc");
        assert!(same_rom(canonical, Path::new(r"C:\ROMs\Koro.gbc")));
        assert!(same_rom(canonical, Path::new(r"c:\roms\koro.gbc")));
        assert!(same_rom(canonical, Path::new(r"C:/ROMs/Koro.gbc")));
        assert!(same_rom(canonical, Path::new(r"\\?\C:\ROMs\Koro.gbc")));
        assert!(!same_rom(canonical, Path::new(r"C:\ROMs\Koro.gba")));
        assert!(!same_rom(canonical, Path::new(r"D:\ROMs\Koro.gbc")));
        assert!(same_rom(
            Path::new(r"\\?\UNC\nas\roms\Koro.gbc"),
            Path::new(r"\\nas\roms\koro.gbc")
        ));
    }

    #[test]
    fn functional_copy_uses_the_shared_type_scale() {
        // Only display sizes may stay as raw literals: the shelf heading (20),
        // rail brand mark (19), player-bar title (28/22/19) and the app-root
        // base size (14). Everything else reads from theme::type_scale, so the
        // readability pass is one ordered scale rather than scattered numbers.
        let sources: [(&str, &str, &[&str]); 10] = [
            ("app.rs", include_str!("../app.rs"), &["14.0"]),
            ("components.rs", include_str!("../components.rs"), &[]),
            ("views/mod.rs", include_str!("mod.rs"), &[]),
            ("views/settings.rs", include_str!("settings.rs"), &[]),
            ("views/home.rs", include_str!("home.rs"), &["20.0"]),
            ("views/library.rs", include_str!("library.rs"), &[]),
            (
                "views/file_browser.rs",
                include_str!("file_browser.rs"),
                &[],
            ),
            ("views/player.rs", include_str!("player.rs"), &[]),
            ("views/sidebar.rs", include_str!("sidebar.rs"), &["19.0"]),
            (
                "views/titlebar.rs",
                include_str!("titlebar.rs"),
                &["28.0", "22.0", "19.0"],
            ),
        ];
        let mut unexpected = Vec::new();
        for (name, source, allowed) in sources {
            for (index, line) in source.lines().enumerate() {
                let Some(rest) = line.trim().strip_prefix(".text_size(px(") else {
                    continue;
                };
                let literal: String = rest
                    .chars()
                    .take_while(|ch| ch.is_ascii_digit() || *ch == '.')
                    .collect();
                if literal.is_empty() {
                    continue;
                }
                if !allowed.contains(&literal.as_str()) {
                    unexpected.push(format!("{name}:{}: raw size {literal}", index + 1));
                }
            }
            if !matches!(name, "app.rs") {
                assert!(
                    source.contains("type_scale::"),
                    "{name} must use the shared functional type scale"
                );
            }
        }
        assert!(
            unexpected.is_empty(),
            "functional sizes must use theme::type_scale: {unexpected:?}"
        );
    }
}
