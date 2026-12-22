// SPDX-License-Identifier: MPL-2.0
//! Persistent user settings, key bindings and data-directory helpers.
//!
//! Settings live in a single pretty-printed JSON file (`settings.json`) inside
//! the per-user [`data_dir`]. Every field has a serde default, so older or
//! partial files keep loading as new fields are added.

use std::collections::HashSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::i18n::Language;
use crate::library::{GameInfo, Platform, state_key};

/// Application name used for the per-user data directory.
pub const APP_NAME: &str = "Miyu";
/// File name of the JSON settings file inside [`data_dir`].
pub const CONFIG_FILE_NAME: &str = "settings.json";
/// Environment variable that overrides [`data_dir`] (useful for tests and
/// portable installs). Checked before the platform-specific locations.
pub const DATA_DIR_ENV: &str = "MIYU_DESKTOP_DATA_DIR";
/// Default output volume (0.0 - 1.0).
pub const DEFAULT_VOLUME: f32 = 0.8;
/// Default fast-forward multiplier.
pub const DEFAULT_FAST_FORWARD_SPEED: u32 = 3;
/// Fast-forward multipliers accepted by the UI and persisted settings.
pub const MIN_FAST_FORWARD_SPEED: u32 = 2;
pub const MAX_FAST_FORWARD_SPEED: u32 = 10;
/// Maximum number of recent games kept by [`Settings::touch_recent`].
pub const MAX_RECENT: usize = 8;

/// Per-user directory for settings and save states. Battery `.sav` files live
/// beside their ROM instead.
///
/// Resolution order:
/// 1. `MIYU_DESKTOP_DATA_DIR` when set and non-empty.
/// 2. Windows: `%APPDATA%\\Miyu`, else `%USERPROFILE%\\AppData\\Roaming\\Miyu`,
///    else `$HOME/AppData/Roaming/Miyu`.
/// 3. macOS: `$HOME/Library/Application Support/Miyu`.
/// 4. Other Unix: `$XDG_DATA_HOME/Miyu`, else `$HOME/.local/share/Miyu`.
/// 5. Last resort: the OS temp directory (`<temp>/Miyu`).
///
/// The directory is not created here; [`Settings::save`] creates it on demand.
pub fn data_dir() -> PathBuf {
    if let Some(dir) = data_dir_override() {
        return dir;
    }
    let home = env_path("HOME");
    if cfg!(windows) {
        if let Some(appdata) = env_path("APPDATA") {
            return appdata.join(APP_NAME);
        }
        if let Some(profile) = env_path("USERPROFILE") {
            return profile.join("AppData").join("Roaming").join(APP_NAME);
        }
        if let Some(home) = &home {
            return home.join("AppData").join("Roaming").join(APP_NAME);
        }
    } else if cfg!(target_os = "macos") {
        if let Some(home) = &home {
            return home
                .join("Library")
                .join("Application Support")
                .join(APP_NAME);
        }
    } else {
        if let Some(xdg) = env_path("XDG_DATA_HOME") {
            return xdg.join(APP_NAME);
        }
        if let Some(home) = &home {
            return home.join(".local").join("share").join(APP_NAME);
        }
    }
    if let Some(xdg) = env_path("XDG_DATA_HOME") {
        return xdg.join(APP_NAME);
    }
    if let Some(home) = &home {
        return home.join(".local").join("share").join(APP_NAME);
    }
    if let Some(profile) = env_path("USERPROFILE") {
        return profile.join(".local").join("share").join(APP_NAME);
    }
    std::env::temp_dir().join(APP_NAME)
}

/// Path of the JSON settings file: [`data_dir`]`/settings.json`.
pub fn config_path() -> PathBuf {
    data_dir().join(CONFIG_FILE_NAME)
}

fn data_dir_override() -> Option<PathBuf> {
    let raw = std::env::var_os(DATA_DIR_ENV)?;
    if raw.is_empty() {
        return None;
    }
    let text = raw.to_string_lossy();
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(PathBuf::from(trimmed))
    }
}

fn env_path(name: &str) -> Option<PathBuf> {
    std::env::var_os(name)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

static PROBE_COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// True when `dir` exists (or can be created) and a file can actually be
/// created inside it. `create_dir_all` alone is not enough: a restricted
/// runner can leave an existing directory that denies file creation, which
/// would only surface later as failing settings/save-state writes.
fn prepare_data_dir(dir: &Path) -> bool {
    if fs::create_dir_all(dir).is_err() {
        return false;
    }
    let probe = dir.join(format!(
        ".miyu-write-probe-{}-{}",
        std::process::id(),
        PROBE_COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
    ));
    let ok = fs::write(&probe, b"ok").is_ok();
    let _ = fs::remove_file(&probe);
    ok
}

/// Resolve and prepare the data directory, falling back to a writable local
/// folder when the per-user location cannot be written (restricted runner,
/// read-only profile, ...).
///
/// An explicit `MIYU_DESKTOP_DATA_DIR` is always respected (and merely
/// created on demand by the first save). Otherwise the resolved [`data_dir`]
/// is probed for write access; on failure `<cwd>/.miyu-desktop` and then
/// `<temp>/Miyu` are tried, and `MIYU_DESKTOP_DATA_DIR` is pointed at the
/// first usable fallback. Returns the directory that will be used.
pub fn ensure_data_dir() -> PathBuf {
    let default = data_dir();
    if data_dir_override().is_some() {
        return default;
    }
    if prepare_data_dir(&default) {
        return default;
    }
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let local = cwd.join(".miyu-desktop");
    let temp = std::env::temp_dir().join(APP_NAME);
    for fallback in [local, temp] {
        if fallback == default || !prepare_data_dir(&fallback) {
            continue;
        }
        eprintln!(
            "Miyu: cannot write {}; using {} for settings and save states",
            default.display(),
            fallback.display()
        );
        // SAFETY: called once at startup before any other threads are spawned.
        unsafe {
            std::env::set_var(DATA_DIR_ENV, &fallback);
        }
        return fallback;
    }
    default
}

/// Colour theme. Serialized as `"dark"` or `"light"`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ThemeMode {
    #[default]
    Dark,
    Light,
}

impl ThemeMode {
    /// The other theme.
    pub const fn toggled(self) -> Self {
        match self {
            ThemeMode::Dark => ThemeMode::Light,
            ThemeMode::Light => ThemeMode::Dark,
        }
    }
}

/// How the game frame is mapped into the full-window player stage.
///
/// Serialized as `"fit"`, `"cover"` or `"stretch"`. Only used while
/// [`Settings::fill_window`] is on; the framed theater always fits the frame
/// inside its shaped stage.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FillMode {
    /// Keep the whole frame visible at the console's aspect ratio (letterbox).
    #[default]
    Fit,
    /// Cover the whole window at the console's aspect ratio, cropping overflow.
    Cover,
    /// Fill the whole window, distorting the picture to the window's aspect.
    Stretch,
}

impl FillMode {
    /// Every option, in the order shown by the Settings selector.
    pub const ALL: [FillMode; 3] = [FillMode::Fit, FillMode::Cover, FillMode::Stretch];

    /// Position of this mode in [`FillMode::ALL`], used by the segmented control.
    pub const fn index(self) -> usize {
        match self {
            FillMode::Fit => 0,
            FillMode::Cover => 1,
            FillMode::Stretch => 2,
        }
    }
}

/// One emulated console button.
///
/// [`GameButton::mask`] bits follow the libretro/ABI mapping: A = bit 0,
/// B = bit 1, Select = bit 2, Start = bit 3, Right = bit 4, Left = bit 5,
/// Up = bit 6, Down = bit 7, R = bit 8, L = bit 9.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GameButton {
    A,
    B,
    Select,
    Start,
    Right,
    Left,
    Up,
    Down,
    R,
    L,
}

impl GameButton {
    /// Every button, in the order shown by the key-binding editor.
    pub const ALL: [GameButton; 10] = [
        GameButton::A,
        GameButton::B,
        GameButton::Select,
        GameButton::Start,
        GameButton::Right,
        GameButton::Left,
        GameButton::Up,
        GameButton::Down,
        GameButton::R,
        GameButton::L,
    ];

    /// Human-readable name shown in the key-binding editor.
    pub const fn label(self) -> &'static str {
        match self {
            GameButton::A => "A",
            GameButton::B => "B",
            GameButton::Select => "Select",
            GameButton::Start => "Start",
            GameButton::Right => "Right",
            GameButton::Left => "Left",
            GameButton::Up => "Up",
            GameButton::Down => "Down",
            GameButton::R => "R",
            GameButton::L => "L",
        }
    }

    /// Input bit for this button as delivered to the runtime.
    pub const fn mask(self) -> u16 {
        match self {
            GameButton::A => 1 << 0,
            GameButton::B => 1 << 1,
            GameButton::Select => 1 << 2,
            GameButton::Start => 1 << 3,
            GameButton::Right => 1 << 4,
            GameButton::Left => 1 << 5,
            GameButton::Up => 1 << 6,
            GameButton::Down => 1 << 7,
            GameButton::R => 1 << 8,
            GameButton::L => 1 << 9,
        }
    }
}

/// Keyboard binding for each emulated button.
///
/// Keys are stored as keyboard key names (`"x"`, `"enter"`, `"space"`,
/// `"left"`, ...). Matching in [`KeyMap::mask_for`] is case-insensitive and
/// understands a few common aliases (`esc`/`escape`, `return`/`enter`,
/// arrow keys/symbols). Defaults follow the conventional handheld emulator layout.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct KeyMap {
    pub a: String,
    pub b: String,
    pub select: String,
    pub start: String,
    pub right: String,
    pub left: String,
    pub up: String,
    pub down: String,
    pub r: String,
    pub l: String,
}

impl Default for KeyMap {
    fn default() -> Self {
        Self {
            a: "x".to_string(),
            b: "z".to_string(),
            select: "backspace".to_string(),
            start: "enter".to_string(),
            right: "right".to_string(),
            left: "left".to_string(),
            up: "up".to_string(),
            down: "down".to_string(),
            r: "s".to_string(),
            l: "a".to_string(),
        }
    }
}

impl KeyMap {
    /// Bitmask of every button bound to `key`, or `None` when unbound.
    ///
    /// Matching ignores case and common key aliases. If several buttons share
    /// the same key their masks are OR-ed together. An empty key (or an empty
    /// binding) never matches.
    pub fn mask_for(&self, key: &str) -> Option<u16> {
        let wanted = canonical_key(key);
        if wanted.is_empty() {
            return None;
        }
        let mut mask = 0u16;
        for button in GameButton::ALL {
            let bound = canonical_key(self.get(button));
            if !bound.is_empty() && bound == wanted {
                mask |= button.mask();
            }
        }
        if mask == 0 { None } else { Some(mask) }
    }

    /// Current key bound to `button` (as stored).
    pub fn get(&self, button: GameButton) -> &str {
        match button {
            GameButton::A => &self.a,
            GameButton::B => &self.b,
            GameButton::Select => &self.select,
            GameButton::Start => &self.start,
            GameButton::Right => &self.right,
            GameButton::Left => &self.left,
            GameButton::Up => &self.up,
            GameButton::Down => &self.down,
            GameButton::R => &self.r,
            GameButton::L => &self.l,
        }
    }

    /// Bind `key` to `button`, replacing any previous binding of that button.
    ///
    /// The key is stored as given; [`KeyMap::mask_for`] and [`pretty_key`]
    /// normalize it for matching and display.
    pub fn set(&mut self, button: GameButton, key: String) {
        match button {
            GameButton::A => self.a = key,
            GameButton::B => self.b = key,
            GameButton::Select => self.select = key,
            GameButton::Start => self.start = key,
            GameButton::Right => self.right = key,
            GameButton::Left => self.left = key,
            GameButton::Up => self.up = key,
            GameButton::Down => self.down = key,
            GameButton::R => self.r = key,
            GameButton::L => self.l = key,
        }
    }

    /// Restore the default button bindings.
    pub fn reset(&mut self) {
        *self = Self::default();
    }
}

/// Normalize a key name for matching (lowercase plus common aliases).
fn canonical_key(raw: &str) -> String {
    let trimmed = raw.trim();
    let lower = if trimmed.is_empty() {
        if raw.is_empty() {
            // Explicitly unbound: never matches anything.
            return String::new();
        }
        if raw.contains('\t') {
            return "tab".to_string();
        }
        if raw.contains('\n') || raw.contains('\r') {
            return "enter".to_string();
        }
        // A literal space is the space bar.
        "space".to_string()
    } else {
        trimmed.to_lowercase()
    };
    match lower.as_str() {
        "esc" => "escape".to_string(),
        "return" => "enter".to_string(),
        "del" => "delete".to_string(),
        "spacebar" => "space".to_string(),
        "control" => "ctrl".to_string(),
        "option" => "alt".to_string(),
        "arrowup" | "↑" => "up".to_string(),
        "arrowdown" | "↓" => "down".to_string(),
        "arrowleft" | "←" => "left".to_string(),
        "arrowright" | "→" => "right".to_string(),
        "cmd" | "command" | "meta" | "super" | "windows" => "win".to_string(),
        _ => lower,
    }
}

/// Pretty label for a key name, for display in the UI.
///
/// `enter` -> `Enter`, `backspace` -> `Backspace`, arrow key names ->
/// `↑ ↓ ← →`, `space` -> `Space`, `tab` -> `Tab`, `escape`/`esc` -> `Esc`,
/// `shift` -> `Shift`, single letters uppercase, function keys `F1`..`F24`.
/// `+`-separated combinations are formatted part by part (`Shift+A`). An
/// empty binding renders as an em dash (`—`).
pub fn pretty_key(key: &str) -> String {
    if key.is_empty() {
        return "—".to_string();
    }
    if key != "+" && key.contains('+') {
        let parts: Vec<&str> = key.split('+').collect();
        if parts.iter().all(|part| !part.is_empty()) {
            return parts
                .into_iter()
                .map(pretty_key_single)
                .collect::<Vec<_>>()
                .join("+");
        }
    }
    pretty_key_single(key)
}

fn pretty_key_single(key: &str) -> String {
    match key {
        " " => return "Space".to_string(),
        "\t" => return "Tab".to_string(),
        "\n" | "\r" => return "Enter".to_string(),
        _ => {}
    }
    let trimmed = key.trim();
    let lower = trimmed.to_lowercase();
    let named = match lower.as_str() {
        "enter" | "return" => Some("Enter"),
        "backspace" => Some("Backspace"),
        "up" | "arrowup" | "↑" => Some("↑"),
        "down" | "arrowdown" | "↓" => Some("↓"),
        "left" | "arrowleft" | "←" => Some("←"),
        "right" | "arrowright" | "→" => Some("→"),
        "space" | "spacebar" => Some("Space"),
        "tab" => Some("Tab"),
        "escape" | "esc" => Some("Esc"),
        "shift" => Some("Shift"),
        "ctrl" | "control" => Some("Ctrl"),
        "alt" | "option" => Some("Alt"),
        "win" | "meta" | "super" | "cmd" | "command" | "windows" => Some("Win"),
        "delete" | "del" => Some("Delete"),
        "insert" | "ins" => Some("Insert"),
        "home" => Some("Home"),
        "end" => Some("End"),
        "pageup" | "page_up" | "prior" => Some("Page Up"),
        "pagedown" | "page_down" | "next" => Some("Page Down"),
        "capslock" | "caps_lock" => Some("Caps Lock"),
        "numlock" | "num_lock" => Some("Num Lock"),
        "scrolllock" | "scroll_lock" => Some("Scroll Lock"),
        "printscreen" | "print_screen" => Some("Print Screen"),
        "pause" => Some("Pause"),
        "menu" | "contextmenu" => Some("Menu"),
        _ => None,
    };
    if let Some(label) = named {
        return label.to_string();
    }
    // Function keys F1..F24.
    if let Some(rest) = lower.strip_prefix('f')
        && !rest.is_empty()
        && rest.len() <= 2
        && rest.chars().all(|c| c.is_ascii_digit())
        && let Ok(number) = rest.parse::<u8>()
        && (1..=24).contains(&number)
    {
        return format!("F{number}");
    }
    let mut chars = trimmed.chars();
    match (chars.next(), chars.next()) {
        (Some(single), None) => {
            if single.is_alphabetic() {
                single.to_uppercase().collect()
            } else {
                single.to_string()
            }
        }
        (Some(_), Some(_)) => {
            // Unknown multi-character key name: capitalize the first letter of
            // the lowercase form and keep the rest lowercase.
            let mut label: String = lower
                .chars()
                .next()
                .map(|first| first.to_uppercase().collect::<String>())
                .unwrap_or_default();
            label.extend(lower.chars().skip(1));
            label
        }
        (None, _) => key.to_string(),
    }
}

/// One entry of the recently played list.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecentEntry {
    pub path: PathBuf,
    pub title: String,
    pub platform: Platform,
    /// Unix timestamp in seconds of the most recent play.
    pub last_played: u64,
}

impl RecentEntry {
    /// Snapshot `info` as a recent entry played at `now` (Unix seconds).
    pub fn from_info(info: &GameInfo, now: u64) -> Self {
        Self {
            path: info.path.clone(),
            title: info.title.clone(),
            platform: info.platform,
            last_played: now,
        }
    }
}

/// All user preferences, persisted as pretty JSON.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    /// Colour theme.
    pub theme: ThemeMode,
    /// Interface language preference; `System` follows the display language.
    pub language: Language,
    /// Output volume in `0.0..=1.0`.
    pub volume: f32,
    /// Output muted (volume is kept).
    pub muted: bool,
    /// Master switch for the audio backend.
    pub audio_enabled: bool,
    /// Prefer integer window scaling (pixel-perfect output).
    pub integer_scale: bool,
    /// Let the player stage fill the whole window edge to edge, with the title
    /// bar and transport dock floating over the game and auto-hiding.
    pub fill_window: bool,
    /// How the game frame maps into the full-window stage (Fit / Cover / Stretch).
    pub fill_mode: FillMode,
    /// Fast-forward multiplier (e.g. 3 = 3x speed).
    pub fast_forward_speed: u32,
    /// Keyboard bindings.
    pub keymap: KeyMap,
    /// Most recently played games, newest first ([`MAX_RECENT`] entries max).
    pub recent: Vec<RecentEntry>,
    /// Folders scanned for ROMs.
    pub library_dirs: Vec<PathBuf>,
    /// Last directory used in the file browser.
    pub last_dir: Option<PathBuf>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            theme: ThemeMode::Dark,
            language: Language::System,
            volume: DEFAULT_VOLUME,
            muted: false,
            audio_enabled: true,
            integer_scale: false,
            fill_window: true,
            fill_mode: FillMode::Fit,
            fast_forward_speed: DEFAULT_FAST_FORWARD_SPEED,
            keymap: KeyMap::default(),
            recent: Vec::new(),
            library_dirs: Vec::new(),
            last_dir: None,
        }
    }
}

impl Settings {
    /// Load settings from [`config_path`].
    ///
    /// Never fails: a missing, unreadable or malformed file yields
    /// [`Settings::default`]. Missing fields fall back to their defaults and
    /// the volume is clamped to `0.0..=1.0` (NaN becomes the default volume).
    pub fn load() -> Self {
        Self::load_from(&config_path())
    }

    /// Write settings as pretty-printed JSON to [`config_path`], creating the
    /// data directory when needed.
    pub fn save(&self) -> io::Result<()> {
        self.save_to(&config_path())
    }

    /// Record that `info` was played at `now` (Unix seconds).
    ///
    /// The entry is moved to the front (deduplicated by [`state_key`], so case
    /// or separator differences do not duplicate it), its title/platform/time
    /// are refreshed, and the list is trimmed to [`MAX_RECENT`] entries.
    pub fn touch_recent(&mut self, info: &GameInfo, now: u64) {
        let key = state_key(&info.path);
        self.recent.retain(|entry| state_key(&entry.path) != key);
        self.recent.insert(0, RecentEntry::from_info(info, now));
        self.recent.truncate(MAX_RECENT);
    }

    /// Drop recent entries whose ROM file no longer exists on disk.
    ///
    /// Returns the number of removed entries. The surviving order is kept.
    pub fn prune_recent(&mut self) -> usize {
        let before = self.recent.len();
        self.recent.retain(|entry| entry.path.is_file());
        before - self.recent.len()
    }

    fn normalize(&mut self) {
        self.volume = sanitize_volume(self.volume);
        // Corrupt/old values must not leave the Settings highlight out of sync
        // with the speed the player actually runs at (`effective_speed`).
        self.fast_forward_speed = self
            .fast_forward_speed
            .clamp(MIN_FAST_FORWARD_SPEED, MAX_FAST_FORWARD_SPEED);
        // The docs promise newest-first, unique entries, capped at MAX_RECENT.
        self.recent.truncate(MAX_RECENT);
        let mut seen = HashSet::new();
        self.recent
            .retain(|entry| seen.insert(state_key(&entry.path)));
        // Repeated or spelling-variant library roots (case, trailing
        // separator, `..`) would otherwise be scanned more than once.
        let mut seen_dirs = HashSet::new();
        self.library_dirs
            .retain(|dir| !dir.as_os_str().is_empty() && seen_dirs.insert(state_key(dir)));
    }

    fn load_from(path: &Path) -> Self {
        let Ok(text) = fs::read_to_string(path) else {
            return Self::default();
        };
        let value: serde_json::Value = match serde_json::from_str(&text) {
            Ok(value) => value,
            Err(_) => {
                // Keep the unreadable file instead of letting the next save
                // overwrite the user's only copy with defaults. The app starts
                // with defaults and writes a fresh settings.json on next save.
                backup_corrupt(path);
                return Self::default();
            }
        };
        let Some(object) = value.as_object() else {
            backup_corrupt(path);
            return Self::default();
        };

        // Merge field by field: one corrupt value (for example
        // `"volume": "loud"`) used to discard every other valid preference in
        // the file. Each known key is decoded independently and falls back to
        // its default when it is missing or has the wrong type; unknown keys
        // are ignored for forward compatibility.
        let mut settings = Self::default();
        let mut rejected = false;
        macro_rules! merge_field {
            ($name:literal, $field:ident) => {
                if let Some(raw) = object.get($name) {
                    match serde_json::from_value(raw.clone()) {
                        Ok(parsed) => settings.$field = parsed,
                        Err(_) => rejected = true,
                    }
                }
            };
        }
        merge_field!("theme", theme);
        merge_field!("language", language);
        merge_field!("volume", volume);
        merge_field!("muted", muted);
        merge_field!("audio_enabled", audio_enabled);
        merge_field!("integer_scale", integer_scale);
        merge_field!("fill_window", fill_window);
        merge_field!("fill_mode", fill_mode);
        merge_field!("fast_forward_speed", fast_forward_speed);
        merge_field!("keymap", keymap);
        merge_field!("recent", recent);
        merge_field!("library_dirs", library_dirs);
        merge_field!("last_dir", last_dir);
        settings.normalize();
        if rejected {
            // Preserve the original bytes (including the bad field) for
            // inspection before the next save replaces them with the
            // recovered values.
            let backup = path.with_extension("json.bak");
            let _ = fs::copy(path, &backup);
        }
        settings
    }

    fn save_to(&self, path: &Path) -> io::Result<()> {
        use std::io::Write;

        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
        {
            fs::create_dir_all(parent)?;
        }
        let mut json = serde_json::to_string_pretty(self).map_err(io::Error::other)?;
        json.push('\n');
        // Write a sibling temp file, flush it to disk, then atomically rename
        // over the config: a crash mid-write can no longer truncate settings.
        let mut temp_name = path.as_os_str().to_os_string();
        let nonce = SAVE_NONCE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        temp_name.push(format!(".tmp.{}.{nonce}", std::process::id()));
        let temp_path = PathBuf::from(temp_name);
        let result = (|| -> io::Result<()> {
            let mut file = fs::File::create(&temp_path)?;
            file.write_all(json.as_bytes())?;
            file.sync_all()?;
            drop(file);
            replace_file(&temp_path, path)?;
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(&temp_path);
        }
        result
    }
}

static SAVE_NONCE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Move `from` over `to`, retrying briefly on Windows when the destination is
/// transiently held open (indexer, antivirus, another instance saving). On
/// Windows renaming over a file whose handle lacks `FILE_SHARE_DELETE` fails
/// with a sharing violation even though the replace is valid.
pub(crate) fn replace_file(from: &Path, to: &Path) -> io::Result<()> {
    #[cfg(windows)]
    {
        let mut last = None;
        for attempt in 0..5u64 {
            match fs::rename(from, to) {
                Ok(()) => return Ok(()),
                Err(err) => {
                    let retryable = matches!(
                        err.kind(),
                        io::ErrorKind::PermissionDenied
                            | io::ErrorKind::AlreadyExists
                            | io::ErrorKind::WouldBlock
                    );
                    last = Some(err);
                    if !retryable || attempt == 4 {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(10 * (attempt + 1)));
                }
            }
        }
        Err(last.unwrap_or_else(|| io::Error::other("rename failed")))
    }
    #[cfg(not(windows))]
    {
        fs::rename(from, to)
    }
}

/// Preserve an unparseable settings file as `<name>.json.bak` and let the next
/// save start fresh.
fn backup_corrupt(path: &Path) {
    let backup = path.with_extension("json.bak");
    let _ = fs::remove_file(&backup);
    let _ = fs::rename(path, backup);
}

fn sanitize_volume(volume: f32) -> f32 {
    if volume.is_nan() {
        DEFAULT_VOLUME
    } else {
        volume.clamp(0.0, 1.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_TEMP_ID: AtomicU64 = AtomicU64::new(0);

    struct TempDir {
        path: PathBuf,
    }

    impl TempDir {
        fn new(tag: &str) -> Self {
            let unique = format!(
                "miyu-desktop-settings-{tag}-{}-{}",
                std::process::id(),
                NEXT_TEMP_ID.fetch_add(1, Ordering::Relaxed)
            );
            let path = create_temp_dir(&unique);
            Self { path }
        }

        fn path(&self) -> &Path {
            &self.path
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.path);
        }
    }

    /// Create a scratch directory under the OS temp dir, falling back to
    /// `target/tmp` when the temp dir is not writable for this process (some
    /// sandboxed Windows test runners deny writes outside the workspace).
    fn create_temp_dir(unique: &str) -> PathBuf {
        let primary = std::env::temp_dir().join(unique);
        if std::fs::create_dir_all(&primary).is_ok() {
            return primary;
        }
        let fallback = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("miyu-test-tmp")
            .join(unique);
        std::fs::create_dir_all(&fallback).expect("create temp dir");
        fallback
    }

    fn info(path: &str, title: &str, platform: Platform) -> GameInfo {
        GameInfo {
            path: PathBuf::from(path),
            title: title.to_string(),
            rom_title: title.to_string(),
            platform,
            size: 4096,
            game_code: None,
        }
    }

    #[test]
    fn constants_and_defaults() {
        assert_eq!(APP_NAME, "Miyu");
        assert_eq!(CONFIG_FILE_NAME, "settings.json");
        let settings = Settings::default();
        assert_eq!(settings.theme, ThemeMode::Dark);
        assert_eq!(settings.language, Language::System);
        assert_eq!(settings.volume, 0.8);
        assert!(!settings.muted);
        assert!(settings.audio_enabled);
        assert!(!settings.integer_scale);
        assert!(settings.fill_window, "full-window player is the default");
        assert_eq!(settings.fill_mode, FillMode::Fit);
        assert_eq!(settings.fast_forward_speed, 3);
        assert_eq!(settings.keymap, KeyMap::default());
        assert!(settings.recent.is_empty());
        assert!(settings.library_dirs.is_empty());
        assert_eq!(settings.last_dir, None);
        // config_path always ends in the settings file name.
        assert_eq!(config_path().file_name().unwrap(), CONFIG_FILE_NAME);
        // data_dir is absolute or at least rooted; MIYU_DESKTOP_DATA_DIR is the
        // only override, so this stays valid under any environment.
        assert!(!data_dir().as_os_str().is_empty());
    }

    #[test]
    fn theme_mode_uses_snake_case() {
        assert_eq!(serde_json::to_string(&ThemeMode::Dark).unwrap(), "\"dark\"");
        assert_eq!(
            serde_json::to_string(&ThemeMode::Light).unwrap(),
            "\"light\""
        );
        assert_eq!(
            serde_json::from_str::<ThemeMode>("\"dark\"").unwrap(),
            ThemeMode::Dark
        );
        assert_eq!(
            serde_json::from_str::<ThemeMode>("\"light\"").unwrap(),
            ThemeMode::Light
        );
        assert!(serde_json::from_str::<ThemeMode>("\"Dark\"").is_err());
        assert_eq!(ThemeMode::default(), ThemeMode::Dark);
        assert_eq!(ThemeMode::Dark.toggled(), ThemeMode::Light);
        assert_eq!(ThemeMode::Light.toggled(), ThemeMode::Dark);
    }

    #[test]
    fn fill_mode_uses_snake_case_and_lists_every_option() {
        assert_eq!(FillMode::default(), FillMode::Fit);
        assert_eq!(
            FillMode::ALL,
            [FillMode::Fit, FillMode::Cover, FillMode::Stretch]
        );
        for (index, mode) in FillMode::ALL.into_iter().enumerate() {
            assert_eq!(mode.index(), index);
        }
        assert_eq!(serde_json::to_string(&FillMode::Fit).unwrap(), "\"fit\"");
        assert_eq!(
            serde_json::to_string(&FillMode::Cover).unwrap(),
            "\"cover\""
        );
        assert_eq!(
            serde_json::to_string(&FillMode::Stretch).unwrap(),
            "\"stretch\""
        );
        assert_eq!(
            serde_json::from_str::<FillMode>("\"cover\"").unwrap(),
            FillMode::Cover
        );
        assert_eq!(
            serde_json::from_str::<FillMode>("\"stretch\"").unwrap(),
            FillMode::Stretch
        );
        assert!(serde_json::from_str::<FillMode>("\"Fill\"").is_err());
    }

    #[test]
    fn game_button_masks_and_labels() {
        let expected = [
            (GameButton::A, 1 << 0, "A"),
            (GameButton::B, 1 << 1, "B"),
            (GameButton::Select, 1 << 2, "Select"),
            (GameButton::Start, 1 << 3, "Start"),
            (GameButton::Right, 1 << 4, "Right"),
            (GameButton::Left, 1 << 5, "Left"),
            (GameButton::Up, 1 << 6, "Up"),
            (GameButton::Down, 1 << 7, "Down"),
            (GameButton::R, 1 << 8, "R"),
            (GameButton::L, 1 << 9, "L"),
        ];
        assert_eq!(GameButton::ALL.len(), expected.len());
        let mut all = 0u16;
        for (index, (button, mask, label)) in expected.into_iter().enumerate() {
            assert_eq!(GameButton::ALL[index], button);
            assert_eq!(button.mask(), mask);
            assert_eq!(button.label(), label);
            all |= mask;
        }
        assert_eq!(all, 0x3FF);
    }

    #[test]
    fn keymap_defaults_match_standard_layout() {
        let map = KeyMap::default();
        assert_eq!(map.get(GameButton::A), "x");
        assert_eq!(map.get(GameButton::B), "z");
        assert_eq!(map.get(GameButton::Select), "backspace");
        assert_eq!(map.get(GameButton::Start), "enter");
        assert_eq!(map.get(GameButton::Right), "right");
        assert_eq!(map.get(GameButton::Left), "left");
        assert_eq!(map.get(GameButton::Up), "up");
        assert_eq!(map.get(GameButton::Down), "down");
        assert_eq!(map.get(GameButton::R), "s");
        assert_eq!(map.get(GameButton::L), "a");
        assert_eq!(map.a, "x");
        assert_eq!(map.b, "z");
        assert_eq!(map.select, "backspace");
        assert_eq!(map.start, "enter");
        assert_eq!(map.r, "s");
        assert_eq!(map.l, "a");
    }

    #[test]
    fn keymap_mask_for_default_bindings() {
        let map = KeyMap::default();
        assert_eq!(map.mask_for("x"), Some(1 << 0));
        assert_eq!(map.mask_for("z"), Some(1 << 1));
        assert_eq!(map.mask_for("backspace"), Some(1 << 2));
        assert_eq!(map.mask_for("enter"), Some(1 << 3));
        assert_eq!(map.mask_for("right"), Some(1 << 4));
        assert_eq!(map.mask_for("left"), Some(1 << 5));
        assert_eq!(map.mask_for("up"), Some(1 << 6));
        assert_eq!(map.mask_for("down"), Some(1 << 7));
        assert_eq!(map.mask_for("s"), Some(1 << 8));
        assert_eq!(map.mask_for("a"), Some(1 << 9));
        // Matching is case-insensitive and understands aliases.
        assert_eq!(map.mask_for("X"), Some(1 << 0));
        assert_eq!(map.mask_for("A"), Some(1 << 9));
        assert_eq!(map.mask_for("ESC"), None);
        assert_eq!(map.mask_for("q"), None);
        assert_eq!(map.mask_for(""), None);
        assert_eq!(map.mask_for(" "), None);
        assert_eq!(map.mask_for("space"), None);
    }

    #[test]
    fn keymap_set_mask_for_aliases_and_reset() {
        let mut map = KeyMap::default();
        map.set(GameButton::A, "space".to_string());
        assert_eq!(map.get(GameButton::A), "space");
        assert_eq!(map.mask_for("space"), Some(1 << 0));
        assert_eq!(map.mask_for(" "), Some(1 << 0));
        assert_eq!(map.mask_for("x"), None);

        map.set(GameButton::B, "x".to_string());
        // A and B now share the same key: both bits come back.
        map.set(GameButton::A, "x".to_string());
        assert_eq!(map.mask_for("x"), Some((1 << 0) | (1 << 1)));
        assert_eq!(map.mask_for("X"), Some(3));

        map.set(GameButton::Start, "escape".to_string());
        assert_eq!(map.mask_for("esc"), Some(1 << 3));
        assert_eq!(map.mask_for("Escape"), Some(1 << 3));
        map.set(GameButton::Start, "return".to_string());
        assert_eq!(map.mask_for("enter"), Some(1 << 3));
        map.set(GameButton::R, "f1".to_string());
        assert_eq!(map.mask_for("F1"), Some(1 << 8));
        // Move Up off the arrow name so L can take the arrow alias alone.
        map.set(GameButton::Up, "w".to_string());
        map.set(GameButton::L, "↑".to_string());
        assert_eq!(map.mask_for("up"), Some(1 << 9));
        assert_eq!(map.mask_for("Up"), Some(1 << 9));
        assert_eq!(map.mask_for("w"), Some(1 << 6));
        // Two bindings on the same arrow alias are OR-ed together.
        map.set(GameButton::Up, "up".to_string());
        assert_eq!(map.mask_for("↑"), Some((1 << 6) | (1 << 9)));

        // Unbinding with an empty string never matches.
        map.set(GameButton::A, String::new());
        assert_eq!(map.mask_for("x"), Some(1 << 1));
        assert_eq!(map.mask_for(""), None);

        map.reset();
        assert_eq!(map, KeyMap::default());
        assert_eq!(map.mask_for("x"), Some(1 << 0));
    }

    #[test]
    fn keymap_missing_fields_use_defaults() {
        let map: KeyMap = serde_json::from_str(r#"{"a":"q"}"#).unwrap();
        assert_eq!(map.a, "q");
        assert_eq!(map.b, "z");
        assert_eq!(map.select, "backspace");
        assert_eq!(map.start, "enter");
        assert_eq!(map.r, "s");
        assert_eq!(map.l, "a");
        // Old files may lack the r/l fields entirely.
        let old: KeyMap = serde_json::from_str(
            r#"{"a":"x","b":"z","select":"backspace","start":"enter","right":"right","left":"left","up":"up","down":"down"}"#,
        )
        .unwrap();
        assert_eq!(old.r, "s");
        assert_eq!(old.l, "a");
    }

    #[test]
    fn pretty_key_labels() {
        assert_eq!(pretty_key("enter"), "Enter");
        assert_eq!(pretty_key("return"), "Enter");
        assert_eq!(pretty_key("backspace"), "Backspace");
        assert_eq!(pretty_key("up"), "↑");
        assert_eq!(pretty_key("down"), "↓");
        assert_eq!(pretty_key("left"), "←");
        assert_eq!(pretty_key("right"), "→");
        assert_eq!(pretty_key("↑"), "↑");
        assert_eq!(pretty_key("space"), "Space");
        assert_eq!(pretty_key(" "), "Space");
        assert_eq!(pretty_key("tab"), "Tab");
        assert_eq!(pretty_key("escape"), "Esc");
        assert_eq!(pretty_key("esc"), "Esc");
        assert_eq!(pretty_key("shift"), "Shift");
        assert_eq!(pretty_key("ctrl"), "Ctrl");
        assert_eq!(pretty_key("alt"), "Alt");
        assert_eq!(pretty_key("x"), "X");
        assert_eq!(pretty_key("X"), "X");
        assert_eq!(pretty_key("a"), "A");
        assert_eq!(pretty_key("z"), "Z");
        assert_eq!(pretty_key("1"), "1");
        assert_eq!(pretty_key("-"), "-");
        assert_eq!(pretty_key("f1"), "F1");
        assert_eq!(pretty_key("F12"), "F12");
        assert_eq!(pretty_key("delete"), "Delete");
        assert_eq!(pretty_key("pageup"), "Page Up");
        assert_eq!(pretty_key("shift+a"), "Shift+A");
        assert_eq!(pretty_key("ctrl+shift+z"), "Ctrl+Shift+Z");
        assert_eq!(pretty_key("+"), "+");
        assert_eq!(pretty_key(""), "—");
    }

    #[test]
    fn recent_entry_from_info() {
        let game = info("C:/Games/Pokemon.gba", "Pokemon", Platform::Gba);
        let entry = RecentEntry::from_info(&game, 1_700_000_123);
        assert_eq!(entry.path, game.path);
        assert_eq!(entry.title, "Pokemon");
        assert_eq!(entry.platform, Platform::Gba);
        assert_eq!(entry.last_played, 1_700_000_123);
        let roundtrip: RecentEntry =
            serde_json::from_str(&serde_json::to_string(&entry).unwrap()).unwrap();
        assert_eq!(roundtrip, entry);
    }

    #[test]
    fn touch_recent_moves_to_front_dedupes_and_trims() {
        let mut settings = Settings::default();
        let a = info("C:/Games/A.gba", "Alpha", Platform::Gba);
        let b = info("C:/Games/B.gb", "Beta", Platform::Gb);
        let c = info("C:/Games/C.gbc", "Gamma", Platform::Gbc);

        settings.touch_recent(&a, 10);
        settings.touch_recent(&b, 20);
        settings.touch_recent(&c, 30);
        let order: Vec<&str> = settings.recent.iter().map(|e| e.title.as_str()).collect();
        assert_eq!(order, vec!["Gamma", "Beta", "Alpha"]);

        // Touching A again moves it to the front and refreshes its timestamp.
        let a_again = info("C:/Games/A.gba", "Alpha DX", Platform::Gba);
        settings.touch_recent(&a_again, 40);
        let order: Vec<&str> = settings.recent.iter().map(|e| e.title.as_str()).collect();
        assert_eq!(order, vec!["Alpha DX", "Gamma", "Beta"]);
        assert_eq!(settings.recent.len(), 3);
        assert_eq!(settings.recent[0].last_played, 40);
        assert_eq!(settings.recent[0].title, "Alpha DX");

        // Case/separator variants of the same path dedupe as well.
        let a_variant = info("c:/games/a.GBA", "Alpha", Platform::Gba);
        settings.touch_recent(&a_variant, 50);
        assert_eq!(settings.recent.len(), 3);
        assert_eq!(settings.recent[0].last_played, 50);
        assert_eq!(settings.recent[0].title, "Alpha");

        // A ninth distinct game evicts the oldest entry.
        for index in 0..10 {
            let game = info(
                &format!("C:/Games/G{index}.gb"),
                &format!("Game {index}"),
                Platform::Gb,
            );
            settings.touch_recent(&game, 100 + index);
        }
        assert_eq!(settings.recent.len(), MAX_RECENT);
        assert_eq!(settings.recent[0].title, "Game 9");
        assert_eq!(settings.recent[0].last_played, 109);
        assert_eq!(settings.recent[MAX_RECENT - 1].title, "Game 2");
        // The evicted games are gone; no duplicates remain.
        let unique: std::collections::HashSet<&PathBuf> =
            settings.recent.iter().map(|e| &e.path).collect();
        assert_eq!(unique.len(), MAX_RECENT);
    }

    #[test]
    fn prune_recent_removes_missing_files_only() {
        let dir = TempDir::new("prune");
        let existing = dir.path().join("keep.gba");
        std::fs::write(&existing, b"rom").unwrap();
        let subdir = dir.path().join("folder.gb");
        std::fs::create_dir_all(&subdir).unwrap();

        let mut settings = Settings {
            recent: vec![
                RecentEntry {
                    path: existing.clone(),
                    title: "Keep".into(),
                    platform: Platform::Gba,
                    last_played: 3,
                },
                RecentEntry {
                    path: dir.path().join("missing.gba"),
                    title: "Missing".into(),
                    platform: Platform::Gba,
                    last_played: 2,
                },
                RecentEntry {
                    path: subdir.clone(),
                    title: "Directory".into(),
                    platform: Platform::Gb,
                    last_played: 1,
                },
            ],
            ..Settings::default()
        };
        assert_eq!(settings.prune_recent(), 2);
        assert_eq!(settings.recent.len(), 1);
        assert_eq!(settings.recent[0].path, existing);
        assert_eq!(settings.prune_recent(), 0);
        assert_eq!(settings.recent.len(), 1);
    }

    #[test]
    fn settings_serde_roundtrip() {
        let mut settings = Settings {
            theme: ThemeMode::Light,
            volume: 0.35,
            muted: true,
            audio_enabled: false,
            integer_scale: true,
            fill_window: false,
            fill_mode: FillMode::Cover,
            fast_forward_speed: 8,
            ..Settings::default()
        };
        settings.keymap.set(GameButton::A, "q".to_string());
        settings.keymap.set(GameButton::R, "f2".to_string());
        settings.recent = vec![
            RecentEntry {
                path: PathBuf::from("C:/Games/Pokemon.gba"),
                title: "Pokemon".into(),
                platform: Platform::Gba,
                last_played: 1_700_000_000,
            },
            RecentEntry {
                path: PathBuf::from("C:/Games/Tetris.gb"),
                title: "Tetris".into(),
                platform: Platform::Gb,
                last_played: 1_699_000_000,
            },
        ];
        settings.library_dirs = vec![PathBuf::from("C:/Games"), PathBuf::from("D:/More Romz")];
        settings.last_dir = Some(PathBuf::from("C:/Games"));

        let json = serde_json::to_string(&settings).unwrap();
        let back: Settings = serde_json::from_str(&json).unwrap();
        assert_eq!(back, settings);

        // The wire format uses the documented snake_case names and values.
        let value: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(value["theme"], "light");
        assert_eq!(value["audio_enabled"], false);
        assert_eq!(value["integer_scale"], true);
        assert_eq!(value["fill_window"], false);
        assert_eq!(value["fill_mode"], "cover");
        assert_eq!(value["fast_forward_speed"], 8);
        assert_eq!(value["keymap"]["a"], "q");
        assert_eq!(value["keymap"]["r"], "f2");
        assert_eq!(value["keymap"]["select"], "backspace");
        assert_eq!(value["recent"][0]["platform"], "gba");
        assert_eq!(value["recent"][0]["last_played"], 1_700_000_000u64);
        assert_eq!(value["recent"][1]["platform"], "gb");
        assert_eq!(value["library_dirs"][1], "D:/More Romz");
        assert_eq!(value["last_dir"], "C:/Games");

        // Defaults roundtrip as well.
        let defaults = Settings::default();
        let back: Settings =
            serde_json::from_str(&serde_json::to_string(&defaults).unwrap()).unwrap();
        assert_eq!(back, defaults);
    }

    #[test]
    fn partial_settings_json_falls_back_to_defaults() {
        let settings: Settings =
            serde_json::from_str(r#"{"theme":"light","volume":0.5,"keymap":{"a":"q"}}"#).unwrap();
        assert_eq!(settings.theme, ThemeMode::Light);
        assert_eq!(settings.volume, 0.5);
        assert_eq!(settings.keymap.a, "q");
        assert_eq!(settings.keymap.b, "z");
        assert_eq!(settings.keymap.r, "s");
        assert!(settings.audio_enabled);
        assert!(!settings.muted);
        assert!(
            settings.fill_window,
            "older files enable the full-window player"
        );
        assert_eq!(settings.fill_mode, FillMode::Fit);
        assert_eq!(settings.fast_forward_speed, 3);
        assert!(settings.recent.is_empty());
        assert!(settings.library_dirs.is_empty());

        // The new fill preferences deserialize explicitly as well.
        let filled: Settings =
            serde_json::from_str(r#"{"fill_window":false,"fill_mode":"stretch"}"#).unwrap();
        assert!(!filled.fill_window);
        assert_eq!(filled.fill_mode, FillMode::Stretch);

        // Unknown fields are ignored for forward compatibility.
        let future: Settings =
            serde_json::from_str(r#"{"volume":0.25,"some_future_option":true}"#).unwrap();
        assert_eq!(future.volume, 0.25);
    }

    #[test]
    fn save_to_and_load_from_roundtrip_in_pretty_json() {
        let dir = TempDir::new("file-roundtrip");
        let path = dir
            .path()
            .join("nested")
            .join("deeper")
            .join("settings.json");
        let mut keymap = KeyMap::default();
        keymap.set(GameButton::B, "k".to_string());
        let settings = Settings {
            theme: ThemeMode::Light,
            volume: 0.6,
            fill_window: false,
            fill_mode: FillMode::Stretch,
            keymap,
            library_dirs: vec![PathBuf::from("C:/Games")],
            ..Settings::default()
        };

        settings
            .save_to(&path)
            .expect("save creates parent directories");
        assert!(path.is_file());
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(text.ends_with('\n'));
        assert!(text.contains("\n  \"theme\": \"light\""));
        assert!(text.contains("\n  \"fill_window\": false"));
        assert!(text.contains("\n  \"fill_mode\": \"stretch\""));
        assert!(text.lines().count() > 10, "expected pretty-printed JSON");
        // The file is valid JSON on its own.
        let _: serde_json::Value = serde_json::from_str(&text).unwrap();

        let loaded = Settings::load_from(&path);
        assert_eq!(loaded, settings);
        assert!(!loaded.fill_window);
        assert_eq!(loaded.fill_mode, FillMode::Stretch);
    }

    #[test]
    fn load_from_tolerates_missing_and_malformed_files() {
        let dir = TempDir::new("load-errors");
        let missing = dir.path().join("does-not-exist.json");
        assert_eq!(Settings::load_from(&missing), Settings::default());

        let broken = dir.path().join("broken.json");
        std::fs::write(&broken, b"{ this is not json").unwrap();
        assert_eq!(Settings::load_from(&broken), Settings::default());
        // The unreadable file is preserved as a backup rather than silently
        // replaced by the defaults the next save writes.
        assert!(!broken.exists());
        let backup = broken.with_extension("json.bak");
        assert_eq!(std::fs::read(&backup).unwrap(), b"{ this is not json");

        let empty = dir.path().join("empty.json");
        std::fs::write(&empty, b"").unwrap();
        assert_eq!(Settings::load_from(&empty), Settings::default());

        let wrong_type = dir.path().join("wrong-type.json");
        std::fs::write(&wrong_type, br#"{"volume":"loud"}"#).unwrap();
        assert_eq!(Settings::load_from(&wrong_type), Settings::default());
    }

    #[test]
    fn load_from_clamps_volume() {
        let dir = TempDir::new("volume");
        let path = dir.path().join("settings.json");

        std::fs::write(&path, br#"{"volume":2.5}"#).unwrap();
        let loaded = Settings::load_from(&path);
        assert_eq!(loaded.volume, 1.0);
        assert_eq!(loaded.theme, ThemeMode::Dark);

        std::fs::write(&path, br#"{"volume":-3.0}"#).unwrap();
        assert_eq!(Settings::load_from(&path).volume, 0.0);

        std::fs::write(&path, br#"{"volume":0.25}"#).unwrap();
        assert_eq!(Settings::load_from(&path).volume, 0.25);

        // NaN cannot appear in JSON, but a NaN in memory is repaired too.
        let mut settings = Settings {
            volume: f32::NAN,
            ..Settings::default()
        };
        settings.normalize();
        assert_eq!(settings.volume, DEFAULT_VOLUME);
        assert!(settings.volume.is_finite());
        let mut settings = Settings {
            volume: f32::INFINITY,
            ..Settings::default()
        };
        settings.normalize();
        assert_eq!(settings.volume, 1.0);
    }

    #[test]
    fn load_from_normalizes_fast_forward_and_recent_entries() {
        let dir = TempDir::new("normalize");
        let path = dir.path().join("settings.json");
        let duplicate = RecentEntry {
            path: PathBuf::from("C:/Games/Test.gba"),
            title: "Test".into(),
            platform: Platform::Gba,
            last_played: 1,
        };
        let mut raw = Settings {
            fast_forward_speed: 99,
            ..Settings::default()
        };
        raw.recent = vec![duplicate.clone(), duplicate.clone()];
        for i in 0..12u64 {
            raw.recent.push(RecentEntry {
                path: PathBuf::from(format!("C:/Games/Game{i}.gba")),
                title: format!("Game {i}"),
                platform: Platform::Gba,
                last_played: i,
            });
        }
        std::fs::write(&path, serde_json::to_string(&raw).unwrap()).unwrap();
        let loaded = Settings::load_from(&path);
        assert_eq!(loaded.fast_forward_speed, MAX_FAST_FORWARD_SPEED);
        // The first eight raw entries are Test, Test + six unique games; the
        // duplicate collapses to seven, still in newest-first order.
        assert_eq!(loaded.recent.len(), MAX_RECENT - 1);
        assert_eq!(loaded.recent[0].path, duplicate.path);
        assert_eq!(
            loaded
                .recent
                .iter()
                .filter(|entry| entry.path == duplicate.path)
                .count(),
            1,
            "duplicates are removed during normalization"
        );

        raw.fast_forward_speed = 0;
        raw.recent.clear();
        std::fs::write(&path, serde_json::to_string(&raw).unwrap()).unwrap();
        assert_eq!(
            Settings::load_from(&path).fast_forward_speed,
            MIN_FAST_FORWARD_SPEED
        );
    }

    #[test]
    fn load_from_salvages_valid_fields_and_backs_up_the_original() {
        let dir = TempDir::new("salvage");
        let path = dir.path().join("settings.json");
        let original = br#"{
            "theme": "light",
            "volume": "loud",
            "muted": true,
            "fill_mode": "bogus",
            "fast_forward_speed": 99,
            "keymap": {"a": "q"},
            "last_dir": "C:/Games",
            "library_dirs": "not-a-list",
            "some_future_option": 7
        }"#;
        std::fs::write(&path, original).unwrap();
        let loaded = Settings::load_from(&path);
        // Valid fields survive even though three other values were corrupt.
        assert_eq!(loaded.theme, ThemeMode::Light);
        assert!(loaded.muted);
        assert_eq!(loaded.last_dir, Some(PathBuf::from("C:/Games")));
        assert_eq!(loaded.keymap.a, "q");
        assert_eq!(loaded.keymap.b, "z", "missing keymap fields keep defaults");
        // Corrupt fields fall back to their defaults and are then normalized.
        assert_eq!(loaded.volume, DEFAULT_VOLUME);
        assert_eq!(loaded.fill_mode, FillMode::Fit);
        assert_eq!(loaded.fast_forward_speed, MAX_FAST_FORWARD_SPEED);
        assert!(loaded.library_dirs.is_empty());
        // The original file is still there and a copy with the bad values is
        // kept alongside it.
        assert_eq!(std::fs::read(&path).unwrap(), original);
        let backup = path.with_extension("json.bak");
        assert_eq!(std::fs::read(&backup).unwrap(), original);

        // A non-object document is treated like unparseable JSON.
        let array = dir.path().join("array.json");
        std::fs::write(&array, b"[]").unwrap();
        assert_eq!(Settings::load_from(&array), Settings::default());
        assert!(!array.exists());
        assert_eq!(
            std::fs::read(array.with_extension("json.bak")).unwrap(),
            b"[]"
        );
    }

    #[test]
    fn load_from_dedupes_library_dirs_and_drops_empty_roots() {
        let dir = TempDir::new("dirs-dedupe");
        let root = dir.path().join("roms");
        std::fs::create_dir_all(&root).unwrap();
        let mut with_separator = root.clone().into_os_string();
        with_separator.push(std::path::MAIN_SEPARATOR_STR);
        let mut variants = vec![root.clone(), PathBuf::from(with_separator), PathBuf::new()];
        #[cfg(windows)]
        variants.push(PathBuf::from(root.to_string_lossy().to_uppercase()));
        let raw = Settings {
            library_dirs: variants,
            ..Settings::default()
        };
        let path = dir.path().join("settings.json");
        std::fs::write(&path, serde_json::to_string(&raw).unwrap()).unwrap();
        let loaded = Settings::load_from(&path);
        assert_eq!(
            loaded.library_dirs,
            vec![root],
            "spelling variants of one folder must collapse to a single root"
        );
    }

    #[test]
    fn prepare_data_dir_probes_write_access() {
        let dir = TempDir::new("prepare");
        let nested = dir.path().join("a").join("b");
        assert!(prepare_data_dir(&nested));
        assert!(nested.is_dir());
        // A regular file occupying the path is not a usable data directory.
        let blocker = dir.path().join("blocker");
        std::fs::write(&blocker, b"keep").unwrap();
        assert!(!prepare_data_dir(&blocker));
        assert_eq!(std::fs::read(&blocker).unwrap(), b"keep");
        // The writable probe file is cleaned up again.
        let leftovers: Vec<_> = std::fs::read_dir(&nested)
            .unwrap()
            .filter_map(|entry| entry.ok())
            .filter(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with(".miyu-write-probe")
            })
            .collect();
        assert!(leftovers.is_empty(), "probe file should be removed");
    }

    #[test]
    fn save_to_uses_unique_temp_names_and_leaves_no_temp_files() {
        let dir = TempDir::new("tmp-clean");
        let path = dir.path().join("settings.json");
        let first = Settings {
            volume: 0.25,
            ..Settings::default()
        };
        first.save_to(&path).unwrap();
        let second = Settings {
            volume: 0.75,
            theme: ThemeMode::Light,
            ..Settings::default()
        };
        second.save_to(&path).unwrap();
        let names: Vec<String> = std::fs::read_dir(dir.path())
            .unwrap()
            .filter_map(|entry| entry.ok())
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            names,
            vec!["settings.json".to_string()],
            "unexpected files: {names:?}"
        );
        assert_eq!(Settings::load_from(&path), second);
    }
}
