// SPDX-License-Identifier: MPL-2.0
//! Lightweight, dependency-free UI localization.
//!
//! Ten UI languages are supported: English, Simplified Chinese, Traditional
//! Chinese, Japanese, Spanish, French, German, Italian, Portuguese and Russian.
//! The stored preference is `Language::System` by default and resolves from the
//! Windows display language (other platforms fall back to `LANG`/`LC_ALL`).
//! Strings are looked up by their English source text, so the code stays
//! readable and a missing translation falls back to English. The translated
//! tables live in `locales.rs`; tests below keep every table aligned with the
//! English keys and check that `{0}`-style placeholders survive translation.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::OnceLock;

use crate::locales::{DE, ES, FR, IT, JA, PT, RU, ZH_HANS, ZH_HANT};
use crate::settings::GameButton;

/// Persisted interface-language preference.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Language {
    /// Follow the operating-system display language.
    #[default]
    System,
    /// English.
    English,
    /// Simplified Chinese.
    SimplifiedChinese,
    /// Traditional Chinese.
    TraditionalChinese,
    /// Japanese.
    Japanese,
    /// Spanish.
    Spanish,
    /// French.
    French,
    /// German.
    German,
    /// Italian.
    Italian,
    /// Portuguese.
    Portuguese,
    /// Russian.
    Russian,
}

impl Language {
    /// Options in the order shown in Settings.
    pub const ALL: [Language; 11] = [
        Language::System,
        Language::English,
        Language::SimplifiedChinese,
        Language::TraditionalChinese,
        Language::Japanese,
        Language::Spanish,
        Language::French,
        Language::German,
        Language::Italian,
        Language::Portuguese,
        Language::Russian,
    ];

    /// Resolve the preference to a concrete UI language.
    pub fn resolve(self) -> Lang {
        match self {
            Language::System => system_language(),
            Language::English => Lang::En,
            Language::SimplifiedChinese => Lang::ZhHans,
            Language::TraditionalChinese => Lang::ZhHant,
            Language::Japanese => Lang::Ja,
            Language::Spanish => Lang::Es,
            Language::French => Lang::Fr,
            Language::German => Lang::De,
            Language::Italian => Lang::It,
            Language::Portuguese => Lang::Pt,
            Language::Russian => Lang::Ru,
        }
    }

    /// Label for the language selector, shown in the current UI language.
    /// Every language is written in its own script so it is recognizable
    /// regardless of the menu language; "System" follows the UI language.
    pub fn label(self, ui: Lang) -> &'static str {
        match self {
            Language::System => tr(ui, "System"),
            _ => self.resolve().native_name(),
        }
    }
}

/// Resolved UI language used for rendering.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Lang {
    En,
    ZhHans,
    ZhHant,
    Ja,
    Es,
    Fr,
    De,
    It,
    Pt,
    Ru,
}

impl Lang {
    /// Every concrete (non-System) UI language.
    pub const ALL: [Lang; 10] = [
        Lang::En,
        Lang::ZhHans,
        Lang::ZhHant,
        Lang::Ja,
        Lang::Es,
        Lang::Fr,
        Lang::De,
        Lang::It,
        Lang::Pt,
        Lang::Ru,
    ];

    /// Translate a static English UI string.
    pub fn t(self, en: &'static str) -> &'static str {
        tr(self, en)
    }

    /// The language's own name, independent of the current UI language.
    pub const fn native_name(self) -> &'static str {
        match self {
            Lang::En => "English",
            Lang::ZhHans => "简体中文",
            Lang::ZhHant => "繁體中文",
            Lang::Ja => "日本語",
            Lang::Es => "Español",
            Lang::Fr => "Français",
            Lang::De => "Deutsch",
            Lang::It => "Italiano",
            Lang::Pt => "Português",
            Lang::Ru => "Русский",
        }
    }
}

/// Map a Windows LANGID to one of the supported UI languages.
///
/// Unknown languages fall back to English. For Chinese, the sublanguage chooses
/// Simplified (zh-CN/zh-SG) or Traditional (zh-TW/zh-HK/zh-MO).
pub fn language_from_langid(lang_id: u16) -> Lang {
    let primary = lang_id & 0x03ff;
    let sublanguage = lang_id >> 10;
    match primary {
        0x04 if matches!(sublanguage, 1 | 3 | 5) => Lang::ZhHant,
        0x04 => Lang::ZhHans,
        0x11 => Lang::Ja,
        0x0a => Lang::Es,
        0x0c => Lang::Fr,
        0x07 => Lang::De,
        0x10 => Lang::It,
        0x16 => Lang::Pt,
        0x19 => Lang::Ru,
        _ => Lang::En,
    }
}

/// Map a BCP-47-ish locale tag (as found in `LANG`/`LC_ALL`) to a UI language.
/// Used on non-Windows systems and exercised by tests on every platform.
#[cfg_attr(windows, allow(dead_code))]
fn language_from_locale(tag: &str) -> Lang {
    let tag = tag.trim().to_ascii_lowercase().replace('_', "-");
    if tag.starts_with("zh") {
        if tag.contains("hant") || tag.contains("-tw") || tag.contains("-hk") || tag.contains("-mo")
        {
            Lang::ZhHant
        } else {
            Lang::ZhHans
        }
    } else if tag.starts_with("ja") {
        Lang::Ja
    } else if tag.starts_with("es") {
        Lang::Es
    } else if tag.starts_with("fr") {
        Lang::Fr
    } else if tag.starts_with("de") {
        Lang::De
    } else if tag.starts_with("it") {
        Lang::It
    } else if tag.starts_with("pt") {
        Lang::Pt
    } else if tag.starts_with("ru") {
        Lang::Ru
    } else {
        Lang::En
    }
}

/// Detect the OS display language.
pub fn system_language() -> Lang {
    #[cfg(windows)]
    {
        #[link(name = "kernel32")]
        unsafe extern "system" {
            fn GetUserDefaultUILanguage() -> u16;
        }
        // SAFETY: plain Win32 query; no pointers or lifetime concerns.
        let lang_id = unsafe { GetUserDefaultUILanguage() };
        language_from_langid(lang_id)
    }
    #[cfg(not(windows))]
    {
        for key in ["LC_ALL", "LC_MESSAGES", "LANG"] {
            if let Ok(value) = std::env::var(key) {
                if value.is_empty() {
                    continue;
                }
                return language_from_locale(&value);
            }
        }
        Lang::En
    }
}

/// Per-language lookup index over the aligned translation tables.
///
/// The tables stay the single source of truth (they are also checked for
/// alignment/placeholder parity by tests and for compile-time consistency),
/// but `tr` is called many times per rendered frame. Scanning ~150 entries
/// linearly on every `lang.t(...)` made non-English paints measurably more
/// expensive, so each table is indexed once into a `HashMap` on first use.
type TranslationIndex = OnceLock<HashMap<&'static str, &'static str>>;

fn indexed_lookup(
    index: &'static TranslationIndex,
    table: &'static [(&'static str, &'static str)],
    en: &'static str,
) -> &'static str {
    let map = index.get_or_init(|| table.iter().copied().collect());
    map.get(en).copied().unwrap_or(en)
}

static ZH_HANS_INDEX: TranslationIndex = OnceLock::new();
static ZH_HANT_INDEX: TranslationIndex = OnceLock::new();
static JA_INDEX: TranslationIndex = OnceLock::new();
static ES_INDEX: TranslationIndex = OnceLock::new();
static FR_INDEX: TranslationIndex = OnceLock::new();
static DE_INDEX: TranslationIndex = OnceLock::new();
static IT_INDEX: TranslationIndex = OnceLock::new();
static PT_INDEX: TranslationIndex = OnceLock::new();
static RU_INDEX: TranslationIndex = OnceLock::new();

/// Look up the translation of an English UI string in the given language.
/// Unknown strings and languages without a table fall back to English.
pub fn tr(lang: Lang, en: &'static str) -> &'static str {
    match lang {
        Lang::En => en,
        Lang::ZhHans => indexed_lookup(&ZH_HANS_INDEX, ZH_HANS, en),
        Lang::ZhHant => indexed_lookup(&ZH_HANT_INDEX, ZH_HANT, en),
        Lang::Ja => indexed_lookup(&JA_INDEX, JA, en),
        Lang::Es => indexed_lookup(&ES_INDEX, ES, en),
        Lang::Fr => indexed_lookup(&FR_INDEX, FR, en),
        Lang::De => indexed_lookup(&DE_INDEX, DE, en),
        Lang::It => indexed_lookup(&IT_INDEX, IT, en),
        Lang::Pt => indexed_lookup(&PT_INDEX, PT, en),
        Lang::Ru => indexed_lookup(&RU_INDEX, RU, en),
    }
}

/// Display copy uses the bundled serif pair: Fraunces for Latin languages and
/// Noto Serif SC for Chinese/Japanese. Russian keeps the UI sans. Shared by the
/// library, home, settings and file-browser views.
pub fn lang_uses_serif(lang: Lang) -> bool {
    !matches!(lang, Lang::Ru)
}

/// Font family for editorial display copy in `lang`: the Latin display face,
/// the paired CJK serif, or the UI sans for languages outside the pair.
pub fn serif_font(lang: Lang) -> &'static str {
    match lang {
        Lang::ZhHans | Lang::ZhHant | Lang::Ja => crate::theme::FONT_SERIF_CJK,
        Lang::Ru => crate::theme::FONT_SANS,
        _ => crate::theme::FONT_SERIF,
    }
}

/// Translate a template and substitute `{0}`, `{1}`, … in order.
///
/// Substitution is a single pass over the template only; inserted argument text
/// is never rescanned. Otherwise a path containing `{1}` would be corrupted by
/// the following argument (for example in `Cannot open {0}: {1}`). Unknown or
/// out-of-range placeholders are copied through unchanged.
pub fn tf(lang: Lang, template: &'static str, args: &[&str]) -> String {
    let translated = tr(lang, template);
    if args.is_empty() || !translated.contains('{') {
        return translated.to_string();
    }
    let mut out =
        String::with_capacity(translated.len() + args.iter().map(|a| a.len()).sum::<usize>());
    let mut rest = translated;
    while let Some(open) = rest.find('{') {
        out.push_str(&rest[..open]);
        let after = &rest[open + 1..];
        if let Some(close) = after.find('}')
            && !after[..close].is_empty()
            && after[..close].bytes().all(|byte| byte.is_ascii_digit())
            && let Ok(index) = after[..close].parse::<usize>()
            && let Some(arg) = args.get(index)
        {
            out.push_str(arg);
            rest = &after[close + 1..];
            continue;
        }
        out.push('{');
        rest = after;
    }
    out.push_str(rest);
    out
}

/// Localized label for a game button. Face buttons keep their printed letters;
/// directions and Start/Select are translated.
pub fn button_label(lang: Lang, button: GameButton) -> &'static str {
    match button {
        GameButton::Up => tr(lang, "Up"),
        GameButton::Down => tr(lang, "Down"),
        GameButton::Left => tr(lang, "Left"),
        GameButton::Right => tr(lang, "Right"),
        GameButton::Start => tr(lang, "Start"),
        GameButton::Select => tr(lang, "Select"),
        _ => button.label(),
    }
}

fn one_or_many(n: usize, one: &'static str, many: &'static str) -> &'static str {
    if n == 1 { one } else { many }
}

fn ru_plural(n: usize, one: &'static str, few: &'static str, many: &'static str) -> &'static str {
    let last_two = n % 100;
    let last = n % 10;
    if (11..=14).contains(&last_two) {
        many
    } else if last == 1 {
        one
    } else if (2..=4).contains(&last) {
        few
    } else {
        many
    }
}

/// "N games across M folders" summary under the Library heading.
pub fn library_summary(lang: Lang, games: usize, folders: usize) -> String {
    match lang {
        Lang::En => format!(
            "{games} {} across {folders} {}",
            one_or_many(games, "game", "games"),
            one_or_many(folders, "folder", "folders")
        ),
        Lang::ZhHans => format!("{games} 款游戏 · {folders} 个文件夹"),
        Lang::ZhHant => format!("{games} 款遊戲 · {folders} 個資料夾"),
        Lang::Ja => format!("{games} タイトル · {folders} フォルダー"),
        Lang::Es => format!(
            "{games} {} en {folders} {}",
            one_or_many(games, "juego", "juegos"),
            one_or_many(folders, "carpeta", "carpetas")
        ),
        Lang::Fr => format!(
            "{games} {} dans {folders} {}",
            one_or_many(games, "jeu", "jeux"),
            one_or_many(folders, "dossier", "dossiers")
        ),
        Lang::De => format!(
            "{games} {} · {folders} {}",
            one_or_many(games, "Spiel", "Spiele"),
            one_or_many(folders, "Ordner", "Ordner")
        ),
        Lang::It => format!(
            "{games} {} · {folders} {}",
            one_or_many(games, "gioco", "giochi"),
            one_or_many(folders, "cartella", "cartelle")
        ),
        Lang::Pt => format!(
            "{games} {} · {folders} {}",
            one_or_many(games, "jogo", "jogos"),
            one_or_many(folders, "pasta", "pastas")
        ),
        Lang::Ru => format!(
            "{games} {} · {folders} {}",
            ru_plural(games, "игра", "игры", "игр"),
            ru_plural(folders, "папка", "папки", "папок")
        ),
    }
}

/// Toast after rescanning library folders.
pub fn library_refreshed(lang: Lang, count: usize) -> String {
    match lang {
        Lang::En => format!(
            "Library refreshed · {count} {}",
            one_or_many(count, "game", "games")
        ),
        Lang::ZhHans => format!("游戏库已刷新 · {count} 款游戏"),
        Lang::ZhHant => format!("遊戲庫已重新整理 · {count} 款遊戲"),
        Lang::Ja => format!("ライブラリを更新しました · {count} タイトル"),
        Lang::Es => format!(
            "Biblioteca actualizada · {count} {}",
            one_or_many(count, "juego", "juegos")
        ),
        Lang::Fr => format!(
            "Bibliothèque actualisée · {count} {}",
            one_or_many(count, "jeu", "jeux")
        ),
        Lang::De => format!(
            "Bibliothek aktualisiert · {count} {}",
            one_or_many(count, "Spiel", "Spiele")
        ),
        Lang::It => format!(
            "Libreria aggiornata · {count} {}",
            one_or_many(count, "gioco", "giochi")
        ),
        Lang::Pt => format!(
            "Biblioteca atualizada · {count} {}",
            one_or_many(count, "jogo", "jogos")
        ),
        Lang::Ru => format!(
            "Библиотека обновлена · {count} {}",
            ru_plural(count, "игра", "игры", "игр")
        ),
    }
}

/// Toast after adding a folder to the library.
pub fn library_folder_added(lang: Lang, count: usize) -> String {
    match lang {
        Lang::En => format!(
            "Added folder to library · {count} {}",
            one_or_many(count, "game", "games")
        ),
        Lang::ZhHans => format!("已添加文件夹到游戏库 · {count} 款游戏"),
        Lang::ZhHant => format!("已將資料夾加入遊戲庫 · {count} 款遊戲"),
        Lang::Ja => format!("ライブラリにフォルダーを追加しました · {count} タイトル"),
        Lang::Es => format!(
            "Carpeta añadida a la biblioteca · {count} {}",
            one_or_many(count, "juego", "juegos")
        ),
        Lang::Fr => format!(
            "Dossier ajouté à la bibliothèque · {count} {}",
            one_or_many(count, "jeu", "jeux")
        ),
        Lang::De => format!(
            "Ordner zur Bibliothek hinzugefügt · {count} {}",
            one_or_many(count, "Spiel", "Spiele")
        ),
        Lang::It => format!(
            "Cartella aggiunta alla libreria · {count} {}",
            one_or_many(count, "gioco", "giochi")
        ),
        Lang::Pt => format!(
            "Pasta adicionada à biblioteca · {count} {}",
            one_or_many(count, "jogo", "jogos")
        ),
        Lang::Ru => format!(
            "Папка добавлена в библиотеку · {count} {}",
            ru_plural(count, "игра", "игры", "игр")
        ),
    }
}

/// Relative "time ago" label for recent games and save slots.
pub fn relative_time(lang: Lang, diff_secs: u64) -> String {
    if diff_secs < 60 {
        tr(lang, "Just now").to_string()
    } else if diff_secs < 3600 {
        tf(lang, "{0}m ago", &[&(diff_secs / 60).to_string()])
    } else if diff_secs < 86_400 {
        tf(lang, "{0}h ago", &[&(diff_secs / 3600).to_string()])
    } else if diff_secs < 86_400 * 7 {
        tf(lang, "{0}d ago", &[&(diff_secs / 86_400).to_string()])
    } else {
        tf(lang, "{0}w ago", &[&((diff_secs / 86_400) / 7).to_string()])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TABLES: &[(&str, &[(&str, &str)])] = &[
        ("zh-Hans", ZH_HANS),
        ("zh-Hant", ZH_HANT),
        ("ja", JA),
        ("es", ES),
        ("fr", FR),
        ("de", DE),
        ("it", IT),
        ("pt", PT),
        ("ru", RU),
    ];

    fn placeholders(text: &str) -> Vec<&str> {
        let bytes = text.as_bytes();
        let mut found = Vec::new();
        let mut i = 0;
        while i + 2 < bytes.len() {
            if bytes[i] == b'{' && bytes[i + 1].is_ascii_digit() && bytes[i + 2] == b'}' {
                found.push(&text[i..i + 3]);
                i += 3;
            } else {
                i += 1;
            }
        }
        found
    }

    #[test]
    fn translation_tables_are_complete_and_keep_placeholders() {
        let reference: std::collections::HashSet<&str> = ZH_HANS.iter().map(|(k, _)| *k).collect();
        assert_eq!(reference.len(), ZH_HANS.len(), "duplicate key in zh-Hans");
        for (name, table) in TABLES {
            assert_eq!(
                table.len(),
                ZH_HANS.len(),
                "{name}: table length differs from English keys"
            );
            let keys: std::collections::HashSet<&str> = table.iter().map(|(k, _)| *k).collect();
            assert_eq!(keys, reference, "{name}: key set differs from zh-Hans");
            for ((english, chinese), (key, value)) in ZH_HANS.iter().zip(table.iter()) {
                assert_eq!(english, key, "{name}: key order drifted");
                assert!(!value.trim().is_empty(), "{name}: empty value for {key}");
                let mut en_placeholders = placeholders(english);
                let mut tr_placeholders = placeholders(value);
                en_placeholders.sort_unstable();
                tr_placeholders.sort_unstable();
                assert_eq!(
                    en_placeholders, tr_placeholders,
                    "{name}: placeholder mismatch for: {english}"
                );
                let _ = chinese;
            }
        }
    }

    #[test]
    fn every_language_translates_the_interface_and_english_is_the_source() {
        assert_eq!(tr(Lang::En, "Open ROM"), "Open ROM");
        assert_eq!(tr(Lang::ZhHans, "Open ROM"), "打开 ROM");
        assert_eq!(tr(Lang::ZhHant, "Open ROM"), "開啟 ROM");
        assert_eq!(tr(Lang::Ja, "Open ROM"), "ROM を開く");
        assert_eq!(tr(Lang::Es, "Open ROM"), "Abrir ROM");
        assert_eq!(tr(Lang::Fr, "Open ROM"), "Ouvrir une ROM");
        assert_eq!(tr(Lang::De, "Open ROM"), "ROM öffnen");
        assert_eq!(tr(Lang::It, "Open ROM"), "Apri ROM");
        assert_eq!(tr(Lang::Pt, "Open ROM"), "Abrir ROM");
        assert_eq!(tr(Lang::Ru, "Open ROM"), "Открыть ROM");
        for lang in Lang::ALL {
            if lang == Lang::En {
                continue;
            }
            for key in ["Open ROM", "Settings", "Library", "Cancel", "About"] {
                assert_ne!(tr(lang, key), key, "{lang:?} did not translate {key}");
            }
        }
        assert_eq!(tr(Lang::ZhHans, "not a real UI key"), "not a real UI key");
        assert_eq!(tf(Lang::ZhHans, "Slot {0}", &["2"]), "槽位 2");
        assert_eq!(tf(Lang::De, "Slot {0}", &["2"]), "Slot 2");
        assert_eq!(tf(Lang::Ru, "Slot {0}", &["3"]), "Слот 3");
    }

    #[test]
    fn tf_does_not_expand_placeholders_inside_argument_text() {
        // A folder literally named `{1}` is valid on Windows and used to be
        // rewritten by the second replacement pass.
        assert_eq!(
            tf(
                Lang::En,
                "Cannot open {0}: {1}",
                &["C:\\dir\\{1}\\game.gba", "denied"]
            ),
            "Cannot open C:\\dir\\{1}\\game.gba: denied"
        );
        let zh = tf(
            Lang::ZhHans,
            "Cannot open {0}: {1}",
            &["C:\\{1}\\game.gba", "denied"],
        );
        assert!(zh.contains("C:\\{1}\\game.gba"), "{zh}");
        assert!(zh.ends_with("denied"), "{zh}");
        // Unknown / out-of-range placeholders and extra args are left alone.
        assert_eq!(tf(Lang::En, "{0} and {2}", &["a", "b"]), "a and {2}");
        assert_eq!(tf(Lang::En, "no placeholders", &["a"]), "no placeholders");
    }

    #[test]
    fn language_preference_serializes_and_defaults_to_system() {
        assert_eq!(Language::default(), Language::System);
        let cases = [
            (Language::System, "\"system\""),
            (Language::English, "\"english\""),
            (Language::SimplifiedChinese, "\"simplified_chinese\""),
            (Language::TraditionalChinese, "\"traditional_chinese\""),
            (Language::Japanese, "\"japanese\""),
            (Language::Spanish, "\"spanish\""),
            (Language::French, "\"french\""),
            (Language::German, "\"german\""),
            (Language::Italian, "\"italian\""),
            (Language::Portuguese, "\"portuguese\""),
            (Language::Russian, "\"russian\""),
        ];
        assert_eq!(Language::ALL.len(), cases.len());
        for (value, json) in cases {
            assert_eq!(serde_json::to_string(&value).unwrap(), json);
            assert_eq!(serde_json::from_str::<Language>(json).unwrap(), value);
        }
    }

    #[test]
    fn explicit_language_choices_resolve_without_system_lookup() {
        let cases = [
            (Language::English, Lang::En),
            (Language::SimplifiedChinese, Lang::ZhHans),
            (Language::TraditionalChinese, Lang::ZhHant),
            (Language::Japanese, Lang::Ja),
            (Language::Spanish, Lang::Es),
            (Language::French, Lang::Fr),
            (Language::German, Lang::De),
            (Language::Italian, Lang::It),
            (Language::Portuguese, Lang::Pt),
            (Language::Russian, Lang::Ru),
        ];
        for (preference, expected) in cases {
            assert_eq!(preference.resolve(), expected);
            assert_eq!(
                preference.label(expected),
                match preference {
                    Language::English => "English",
                    Language::SimplifiedChinese => "简体中文",
                    Language::TraditionalChinese => "繁體中文",
                    Language::Japanese => "日本語",
                    Language::Spanish => "Español",
                    Language::French => "Français",
                    Language::German => "Deutsch",
                    Language::Italian => "Italiano",
                    Language::Portuguese => "Português",
                    Language::Russian => "Русский",
                    Language::System => unreachable!(),
                }
            );
        }
    }

    #[test]
    fn language_from_langid_maps_supported_and_falls_back_to_english() {
        let cases = [
            (0x0804u16, Lang::ZhHans), // zh-CN
            (0x1004, Lang::ZhHans),    // zh-SG
            (0x0404, Lang::ZhHant),    // zh-TW
            (0x0C04, Lang::ZhHant),    // zh-HK
            (0x1404, Lang::ZhHant),    // zh-MO
            (0x0411, Lang::Ja),        // ja-JP
            (0x0C0A, Lang::Es),        // es-ES
            (0x040C, Lang::Fr),        // fr-FR
            (0x0407, Lang::De),        // de-DE
            (0x0410, Lang::It),        // it-IT
            (0x0416, Lang::Pt),        // pt-BR
            (0x0419, Lang::Ru),        // ru-RU
            (0x0409, Lang::En),        // en-US
            (0x0413, Lang::En),        // nl-NL: unsupported -> English
            (0x0412, Lang::En),        // ko-KR: unsupported -> English
        ];
        for (lang_id, expected) in cases {
            assert_eq!(
                language_from_langid(lang_id),
                expected,
                "LANGID {lang_id:#06x}"
            );
        }
    }

    #[test]
    fn locale_tags_map_to_languages() {
        let cases = [
            ("zh_CN.UTF-8", Lang::ZhHans),
            ("zh_CN", Lang::ZhHans),
            ("zh_Hans", Lang::ZhHans),
            ("zh_TW.UTF-8", Lang::ZhHant),
            ("zh_Hant", Lang::ZhHant),
            ("zh-HK", Lang::ZhHant),
            ("ja_JP.UTF-8", Lang::Ja),
            ("es_ES.UTF-8", Lang::Es),
            ("fr_FR.UTF-8", Lang::Fr),
            ("de_DE.UTF-8", Lang::De),
            ("it_IT.UTF-8", Lang::It),
            ("pt_BR.UTF-8", Lang::Pt),
            ("ru_RU.UTF-8", Lang::Ru),
            ("en_US.UTF-8", Lang::En),
            ("ko_KR.UTF-8", Lang::En),
        ];
        for (tag, expected) in cases {
            assert_eq!(language_from_locale(tag), expected, "locale {tag}");
        }
    }

    #[test]
    fn relative_time_and_plural_helpers_across_languages() {
        assert_eq!(relative_time(Lang::En, 10), "Just now");
        assert_eq!(relative_time(Lang::ZhHans, 10), "刚刚");
        assert_eq!(relative_time(Lang::ZhHant, 10), "剛剛");
        assert_eq!(relative_time(Lang::Ja, 10), "たった今");
        assert_eq!(relative_time(Lang::Es, 10), "Ahora mismo");
        assert_eq!(relative_time(Lang::Fr, 10), "À l'instant");
        assert_eq!(relative_time(Lang::De, 10), "Gerade eben");
        assert_eq!(relative_time(Lang::It, 10), "Proprio ora");
        assert_eq!(relative_time(Lang::Pt, 10), "Agora mesmo");
        assert_eq!(relative_time(Lang::Ru, 10), "Только что");
        assert_eq!(relative_time(Lang::En, 125), "2m ago");
        assert_eq!(relative_time(Lang::Ja, 125), "2 分前");
        assert_eq!(relative_time(Lang::De, 125), "vor 2 Min.");
        assert_eq!(relative_time(Lang::Ru, 125), "2 мин назад");

        assert_eq!(library_summary(Lang::En, 1, 1), "1 game across 1 folder");
        assert_eq!(library_summary(Lang::En, 3, 2), "3 games across 2 folders");
        assert_eq!(library_summary(Lang::ZhHans, 3, 2), "3 款游戏 · 2 个文件夹");
        assert_eq!(library_summary(Lang::ZhHant, 3, 2), "3 款遊戲 · 2 個資料夾");
        assert_eq!(library_summary(Lang::Ja, 3, 2), "3 タイトル · 2 フォルダー");
        assert_eq!(library_summary(Lang::Es, 1, 1), "1 juego en 1 carpeta");
        assert_eq!(library_summary(Lang::Es, 3, 2), "3 juegos en 2 carpetas");
        assert_eq!(library_summary(Lang::Fr, 1, 1), "1 jeu dans 1 dossier");
        assert_eq!(library_summary(Lang::Fr, 3, 2), "3 jeux dans 2 dossiers");
        assert_eq!(library_summary(Lang::De, 1, 1), "1 Spiel · 1 Ordner");
        assert_eq!(library_summary(Lang::De, 3, 2), "3 Spiele · 2 Ordner");
        assert_eq!(library_summary(Lang::It, 1, 1), "1 gioco · 1 cartella");
        assert_eq!(library_summary(Lang::It, 3, 2), "3 giochi · 2 cartelle");
        assert_eq!(library_summary(Lang::Pt, 1, 1), "1 jogo · 1 pasta");
        assert_eq!(library_summary(Lang::Pt, 3, 2), "3 jogos · 2 pastas");
        assert_eq!(library_summary(Lang::Ru, 1, 1), "1 игра · 1 папка");
        assert_eq!(library_summary(Lang::Ru, 2, 2), "2 игры · 2 папки");
        assert_eq!(library_summary(Lang::Ru, 5, 5), "5 игр · 5 папок");
        assert_eq!(library_summary(Lang::Ru, 21, 11), "21 игра · 11 папок");

        assert_eq!(library_refreshed(Lang::En, 1), "Library refreshed · 1 game");
        assert_eq!(
            library_refreshed(Lang::ZhHans, 3),
            "游戏库已刷新 · 3 款游戏"
        );
        assert_eq!(
            library_refreshed(Lang::Fr, 3),
            "Bibliothèque actualisée · 3 jeux"
        );
        assert_eq!(
            library_folder_added(Lang::En, 2),
            "Added folder to library · 2 games"
        );
        assert_eq!(
            library_folder_added(Lang::De, 1),
            "Ordner zur Bibliothek hinzugefügt · 1 Spiel"
        );
    }

    #[test]
    fn button_labels_localize_directions_and_start_select() {
        assert_eq!(button_label(Lang::En, GameButton::Up), "Up");
        assert_eq!(button_label(Lang::ZhHans, GameButton::Start), "开始");
        assert_eq!(button_label(Lang::ZhHans, GameButton::Select), "选择");
        assert_eq!(button_label(Lang::ZhHant, GameButton::Select), "選擇");
        assert_eq!(button_label(Lang::Ja, GameButton::Up), "上");
        assert_eq!(button_label(Lang::Es, GameButton::Left), "Izquierda");
        assert_eq!(button_label(Lang::Fr, GameButton::Select), "Sél.");
        assert_eq!(button_label(Lang::De, GameButton::Down), "Runter");
        assert_eq!(button_label(Lang::It, GameButton::Right), "Destra");
        assert_eq!(button_label(Lang::Pt, GameButton::Up), "Cima");
        assert_eq!(button_label(Lang::Ru, GameButton::Left), "Влево");
        assert_eq!(button_label(Lang::ZhHans, GameButton::A), "A");
    }
}
