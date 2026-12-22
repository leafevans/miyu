// SPDX-License-Identifier: MPL-2.0
//! ROM discovery and metadata helpers for the Miyu desktop frontend.
//!
//! This module is UI-independent: it inspects ROM headers on disk, builds the
//! library listing shown by the home view and derives stable per-game state
//! keys.

use std::collections::HashSet;
use std::fs::File;
use std::io::Read;
use std::ops::Range;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// Maximum directory nesting [`scan_library`] descends below each root.
///
/// Roots are at depth 0; a ROM up to four directories below a root is found.
pub const MAX_SCAN_DEPTH: usize = 4;

/// Upper bound on the number of ROMs returned by a single [`scan_library`] call.
pub const MAX_LIBRARY_ENTRIES: usize = 2000;

/// Bytes needed to read every GBA header field used here (title + game code).
const GBA_HEADER_LEN: usize = 0xB0;
/// Bytes needed to read every GB/GBC/SGB header field used here
/// (title, CGB flag at `0x143`, SGB flag at `0x146` and the old licensee
/// code at `0x14B` that qualifies an SGB title).
const GB_HEADER_LEN: usize = 0x14C;

const GBA_TITLE: Range<usize> = 0x0A0..0x0AC;
const GBA_CODE: Range<usize> = 0x0AC..0x0B0;
const GB_TITLE: Range<usize> = 0x134..0x143;
const CGB_FLAG_OFFSET: usize = 0x143;
const SGB_FLAG_OFFSET: usize = 0x146;
const SGB_LICENSEE_OFFSET: usize = 0x14B;
/// Old licensee code carried by real Super Game Boy titles (Pan Docs: an SGB
/// flag only selects SGB together with licensee code `0x33`; this matches the
/// core's `autoModelForRom`).
const SGB_LICENSEE_CODE: u8 = 0x33;

const FNV1A_64_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
const FNV1A_64_PRIME: u64 = 0x0000_0100_0000_01b3;

/// Console family of a ROM.
///
/// Serialized in lowercase (`"gb"`, `"gbc"`, `"gba"`, `"sgb"`) so saved
/// recent entries and settings stay readable.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Platform {
    #[default]
    Gb,
    Gbc,
    Gba,
    Sgb,
}

impl Platform {
    /// Every platform in display/grouping order.
    pub const ALL: [Platform; 4] = [Platform::Gb, Platform::Gbc, Platform::Gba, Platform::Sgb];

    /// Short badge label: `GB`, `GBC`, `GBA` or `SGB`.
    pub const fn short(self) -> &'static str {
        match self {
            Platform::Gb => "GB",
            Platform::Gbc => "GBC",
            Platform::Gba => "GBA",
            Platform::Sgb => "SGB",
        }
    }

    /// Human-readable platform name, e.g. `Game Boy Advance`.
    pub const fn long(self) -> &'static str {
        match self {
            Platform::Gb => "Game Boy",
            Platform::Gbc => "Game Boy Color",
            Platform::Gba => "Game Boy Advance",
            Platform::Sgb => "Super Game Boy",
        }
    }

    /// Best-effort platform from the file extension alone.
    ///
    /// `.gba` -> GBA, `.gbc` -> GBC, anything else -> GB (refined by header
    /// flags in [`inspect_rom`]).
    /// A `.gb` file carrying a CGB/SGB header flag is refined by
    /// [`inspect_rom`]; plain [`Platform::from_path`] cannot see the header.
    pub fn from_path(path: &Path) -> Self {
        match extension_lower(path).as_deref() {
            Some("gba") => Platform::Gba,
            Some("gbc") => Platform::Gbc,
            _ => Platform::Gb,
        }
    }

    /// `miyu_model` value from `include/miyu.h` for this platform:
    /// GB = 1, GBC = 2, SGB = 4, GBA = 6.
    pub const fn model(self) -> i32 {
        match self {
            Platform::Gb => 1,
            Platform::Gbc => 2,
            Platform::Sgb => 4,
            Platform::Gba => 6,
        }
    }
}

impl std::fmt::Display for Platform {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.short())
    }
}

/// Metadata for one ROM found in the library.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GameInfo {
    /// Path of the ROM file. Stored as provided to [`inspect_rom`].
    pub path: PathBuf,
    /// Display title. Derived from the cleaned file name, because hacks and
    /// translations often leave the cartridge header stale; when the cleaned
    /// name agrees with the header (or is generic) the header title is used.
    pub title: String,
    /// Raw title decoded from the ROM header (empty when the header has none).
    /// Kept so views can show which base ROM a renamed hack is built on.
    #[serde(default)]
    pub rom_title: String,
    /// Hardware family detected from the extension and header flags.
    pub platform: Platform,
    /// File size in bytes.
    pub size: u64,
    /// Four-character GBA game code (e.g. `BPEE`); always `None` for GB-family ROMs.
    pub game_code: Option<String>,
}

/// True when `path` has a `.gb`, `.gbc` or `.gba` extension (case-insensitive).
///
/// The path does not need to exist; only the extension is inspected. `.sgb` is
/// not a ROM extension: Super Game Boy support is detected from the header
/// flag inside `.gb` files.
pub fn is_rom_path(path: &Path) -> bool {
    has_extension(path, "gb") || has_extension(path, "gbc") || has_extension(path, "gba")
}

fn has_extension(path: &Path, wanted: &str) -> bool {
    path.extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case(wanted))
}

/// Read the header of a ROM file and return its metadata.
///
/// Returns `None` when the path is not a ROM path, is not a readable regular
/// file, or is too short to contain the header fields that are read.
///
/// * GBA (`.gba`): title at `0x0A0..0x0AC`, game code at `0x0AC..0x0B0`.
/// * GB family: title at `0x134..0x143`; the CGB flag at `0x143` (`0x80` or
///   `0xC0`) selects GBC and the SGB flag at `0x146` (`0x03`) together with
///   the old licensee code `0x33` at `0x14B` selects SGB.
///   `.gbc` files are always GBC; `.gba` files are always GBA.
///
/// Header titles are trimmed of NULs, surrounding whitespace and non-printable
/// bytes. The display title prefers the cleaned file name so modified editions
/// (whose cartridge header still carries the retail title) are named as their
/// authors distributed them; matching or generic names fall back to the header.
pub fn inspect_rom(path: &Path) -> Option<GameInfo> {
    if !is_rom_path(path) {
        return None;
    }
    let is_gba = has_extension(path, "gba");
    let header_len = if is_gba {
        GBA_HEADER_LEN
    } else {
        GB_HEADER_LEN
    };
    // Open once and read the header + size from the same handle instead of
    // stat-by-path followed by a second open. The header buffer lives on the
    // stack: scanning thousands of ROMs no longer allocates per file.
    let mut file = File::open(path).ok()?;
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() {
        return None;
    }
    // GB_HEADER_LEN (0x14C) is the larger of the two header windows.
    let mut header = [0u8; GB_HEADER_LEN];
    file.read_exact(&mut header[..header_len]).ok()?;

    let platform = if is_gba {
        Platform::Gba
    } else if has_extension(path, "gbc") {
        Platform::Gbc
    } else {
        let cgb_flag = header[CGB_FLAG_OFFSET];
        if cgb_flag == 0x80 || cgb_flag == 0xC0 {
            Platform::Gbc
        } else if header[SGB_FLAG_OFFSET] == 0x03
            && header[SGB_LICENSEE_OFFSET] == SGB_LICENSEE_CODE
        {
            Platform::Sgb
        } else {
            Platform::Gb
        }
    };

    let (title_range, code_range) = if is_gba {
        (GBA_TITLE, Some(GBA_CODE))
    } else {
        (GB_TITLE, None)
    };
    let rom_title = decode_header(&header[title_range]);
    let title = resolve_title(path, &rom_title);
    let game_code = code_range.and_then(|range| {
        let code = decode_header(&header[range]);
        if code.is_empty() { None } else { Some(code) }
    });

    Some(GameInfo {
        path: path.to_path_buf(),
        title,
        rom_title,
        platform,
        size: metadata.len(),
        game_code,
    })
}

/// Recursively scan `dirs` for ROMs and return them sorted by title.
///
/// * Roots are at depth 0 and up to [`MAX_SCAN_DEPTH`] levels of
///   subdirectories are visited. Directory symlinks are not followed.
/// * Child directories whose name starts with `.` are skipped, as are the
///   Windows system directories `$RECYCLE.BIN` and `System Volume Information`.
/// * At most [`MAX_LIBRARY_ENTRIES`] ROMs are collected; unreadable
///   directories and files are skipped silently.
/// * A directory already visited through an earlier root is not read again
///   (overlapping or repeated roots cost one scan).
/// * ROMs are deduplicated by [`state_key`] (case-insensitive absolute path),
///   so overlapping or repeated roots do not produce duplicates.
/// * The result is sorted by title (case-insensitive) with the path as a
///   tie-breaker.
pub fn scan_library(dirs: &[PathBuf]) -> Vec<GameInfo> {
    let mut games = Vec::new();
    let mut seen = HashSet::new();
    // Directories already read, keyed by normalized absolute path. Repeated
    // or overlapping roots (parent + child, trailing separator, case
    // variants) no longer re-read the same directory or re-stat every file.
    let mut visited_dirs = HashSet::new();
    for dir in dirs {
        if games.len() >= MAX_LIBRARY_ENTRIES {
            break;
        }
        scan_dir(dir, 0, &mut games, &mut seen, &mut visited_dirs);
    }
    games.sort_by_cached_key(|game| (game.title.to_lowercase(), game.path.clone()));
    games
}

fn scan_dir(
    dir: &Path,
    depth: usize,
    games: &mut Vec<GameInfo>,
    seen: &mut HashSet<String>,
    visited_dirs: &mut HashSet<String>,
) {
    if games.len() >= MAX_LIBRARY_ENTRIES {
        return;
    }
    if !visited_dirs.insert(normalize_path_key(dir)) {
        return;
    }
    let Ok(read_dir) = std::fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<_> = read_dir.filter_map(|entry| entry.ok()).collect();
    // read_dir order is filesystem-dependent; sort so the cap is deterministic.
    entries.sort_by_key(|entry| entry.file_name());
    for entry in entries {
        if games.len() >= MAX_LIBRARY_ENTRIES {
            return;
        }
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        let path = entry.path();
        if file_type.is_dir() {
            if depth >= MAX_SCAN_DEPTH || is_skipped_dir(&entry.file_name().to_string_lossy()) {
                continue;
            }
            scan_dir(&path, depth + 1, games, seen, visited_dirs);
        } else if file_type.is_file() {
            if !is_rom_path(&path) {
                continue;
            }
            // Check the key first so a duplicate never needs a second header read.
            if !seen.insert(state_key(&path)) {
                continue;
            }
            if let Some(info) = inspect_rom(&path) {
                games.push(info);
            }
        }
    }
}

fn is_skipped_dir(name: &str) -> bool {
    if name.starts_with('.') {
        return true;
    }
    let lower = name.to_ascii_lowercase();
    lower == "$recycle.bin" || lower == "system volume information"
}

/// Format a byte count for display, e.g. `512 B`, `512 KB`, `32 MB`.
///
/// Binary units (1 KB = 1024 B) are used. Values are rounded to one decimal
/// place and whole values are printed without a decimal part.
pub fn format_size(bytes: u64) -> String {
    const KB: u64 = 1024;
    const MB: u64 = 1024 * KB;
    const GB: u64 = 1024 * MB;
    const TB: u64 = 1024 * GB;
    let (unit, suffix): (u64, &str) = if bytes >= TB {
        (TB, "TB")
    } else if bytes >= GB {
        (GB, "GB")
    } else if bytes >= MB {
        (MB, "MB")
    } else if bytes >= KB {
        (KB, "KB")
    } else {
        (1, "B")
    };
    // Round to tenths in u128 so large values cannot overflow.
    let tenths = (u128::from(bytes) * 10 + u128::from(unit) / 2) / u128::from(unit);
    // Values just below a unit boundary round up to 1024.0 of the smaller
    // unit; promote them instead of printing e.g. "1024 KB".
    if tenths >= 10_240 {
        let next_suffix = match suffix {
            "KB" => Some("MB"),
            "MB" => Some("GB"),
            "GB" => Some("TB"),
            _ => None,
        };
        if let Some(next_suffix) = next_suffix {
            return format!("1 {next_suffix}");
        }
    }
    if tenths % 10 == 0 {
        format!("{} {}", tenths / 10, suffix)
    } else {
        format!("{}.{} {}", tenths / 10, tenths % 10, suffix)
    }
}

/// Stable per-ROM key used to name save states and other sidecar files.
///
/// The key is the 16-character lowercase hex FNV-1a 64 hash of the ROM's
/// absolute path, lowercased so Windows paths differing only in case alias to
/// the same key. Existing paths are canonicalized first; if that fails the
/// lexical absolute path is used. A leading Windows verbatim prefix (`\\?\`)
/// is stripped so keys stay stable whether or not the ROM currently exists.
pub fn state_key(path: &Path) -> String {
    format!("{:016x}", fnv1a64(normalize_path_key(path).as_bytes()))
}

/// File name component of `path`, for labels in the UI.
///
/// Falls back to the full path when there is no file name (for example `..`).
pub fn display_filename(path: &Path) -> String {
    match path.file_name() {
        Some(name) => name.to_string_lossy().into_owned(),
        None => path.to_string_lossy().into_owned(),
    }
}

fn extension_lower(path: &Path) -> Option<String> {
    path.extension()
        .and_then(|ext| ext.to_str())
        .map(str::to_ascii_lowercase)
}

/// Decode a fixed-width header text field.
///
/// Reading stops at the first NUL; printable ASCII is kept, other bytes become
/// spaces, and surrounding whitespace is trimmed.
fn decode_header(bytes: &[u8]) -> String {
    let end = bytes
        .iter()
        .position(|&byte| byte == 0)
        .unwrap_or(bytes.len());
    let text: String = bytes[..end]
        .iter()
        .map(|&byte| {
            if (0x20..=0x7E).contains(&byte) {
                byte as char
            } else {
                ' '
            }
        })
        .collect();
    text.trim().to_string()
}

fn fallback_title(path: &Path) -> String {
    path.file_stem()
        .map(|stem| stem.to_string_lossy().trim().to_string())
        .filter(|stem| !stem.is_empty())
        .unwrap_or_else(|| display_filename(path))
}

fn title_key(text: &str) -> String {
    text.chars()
        .filter(|ch| ch.is_alphanumeric())
        .flat_map(|ch| ch.to_lowercase())
        .collect()
}

fn is_platform_token(token: &str) -> bool {
    matches!(
        token,
        "gb" | "gbc"
            | "gba"
            | "sgb"
            | "sgb2"
            | "gbcolor"
            | "gameboy"
            | "gameboycolor"
            | "gameboyadvance"
    )
}

fn is_region_token(token: &str) -> bool {
    matches!(
        token,
        "usa"
            | "us"
            | "eu"
            | "eur"
            | "europe"
            | "jp"
            | "japan"
            | "world"
            | "cn"
            | "china"
            | "chs"
            | "cht"
            | "hk"
            | "tw"
            | "kr"
            | "korea"
            | "aus"
            | "de"
            | "fr"
            | "es"
            | "it"
    )
}

fn is_version_token(token: &str) -> bool {
    let bytes = token.as_bytes();
    (bytes.first().is_some_and(|b| *b == b'v' || *b == b'V')
        && bytes.get(1).is_some_and(u8::is_ascii_digit))
        || token.starts_with("rev")
        || token.starts_with("ver")
        || token == "version"
}

/// Clean a file stem into a shelf title: strip bracketed dump/region/version
/// tags, split slug separators, drop trailing platform/region/version tokens and
/// upper-case Latin names. CJK names are preserved verbatim.
fn filename_title(path: &Path) -> String {
    let stem = path
        .file_stem()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_default();
    let mut cleaned = String::with_capacity(stem.len());
    let mut depth = 0i32;
    for ch in stem.chars() {
        match ch {
            '(' | '[' | '{' => {
                depth += 1;
                cleaned.push(' ');
            }
            ')' | ']' | '}' => {
                if depth > 0 {
                    depth -= 1;
                }
                cleaned.push(' ');
            }
            _ if depth == 0 => cleaned.push(if ch == '-' || ch == '_' { ' ' } else { ch }),
            _ => {}
        }
    }
    let mut tokens: Vec<&str> = cleaned.split_whitespace().collect();
    while let Some(last) = tokens.last().copied() {
        let key = last.to_ascii_lowercase();
        if is_platform_token(&key) || is_region_token(&key) || is_version_token(&key) {
            tokens.pop();
        } else {
            break;
        }
    }
    let joined = tokens.join(" ");
    let joined = joined.trim();
    if joined.is_empty() {
        return stem.trim().to_string();
    }
    if joined.is_ascii() {
        joined.to_ascii_uppercase()
    } else {
        joined.to_string()
    }
}

/// Pick the displayed name for a ROM: filename first (hacks/translations often
/// leave the header untouched), header only when the cleaned name agrees or is
/// a generic placeholder.
fn resolve_title(path: &Path, rom_title: &str) -> String {
    let from_file = filename_title(path);
    let file_key = title_key(&from_file);
    if rom_title.is_empty() {
        return if from_file.is_empty() {
            fallback_title(path)
        } else {
            from_file
        };
    }
    let header_key = title_key(rom_title);
    let generic = matches!(
        file_key.as_str(),
        "" | "game"
            | "rom"
            | "file"
            | "unknown"
            | "untitled"
            | "test"
            | "output"
            | "download"
            | "miyu"
    );
    if file_key == header_key || generic || file_key.chars().count() < 3 || from_file.is_empty() {
        rom_title.to_string()
    } else {
        from_file
    }
}

/// Absolute path, lowercased, with any Windows verbatim prefix removed.
fn normalize_path_key(path: &Path) -> String {
    let resolved = std::fs::canonicalize(path)
        .or_else(|_| std::path::absolute(path))
        .unwrap_or_else(|_| path.to_path_buf());
    let mut text = resolved.to_string_lossy().into_owned();
    if cfg!(windows) {
        if let Some(rest) = text.strip_prefix(r"\\?\UNC\") {
            text = format!(r"\\{rest}");
        } else if let Some(rest) = text.strip_prefix(r"\\?\") {
            text = rest.to_string();
        }
    }
    text.to_lowercase()
}

fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash = FNV1A_64_OFFSET;
    for &byte in bytes {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(FNV1A_64_PRIME);
    }
    hash
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_TEMP_ID: AtomicU64 = AtomicU64::new(0);

    /// Minimal self-cleaning temp directory (no external dev-dependency).
    struct TempDir {
        path: PathBuf,
    }

    impl TempDir {
        fn new(tag: &str) -> Self {
            let unique = format!(
                "miyu-desktop-lib-{tag}-{}-{}",
                std::process::id(),
                NEXT_TEMP_ID.fetch_add(1, Ordering::Relaxed)
            );
            let path = create_temp_dir(&unique);
            Self { path }
        }

        fn path(&self) -> &Path {
            &self.path
        }

        fn write(&self, relative: &str, bytes: &[u8]) -> PathBuf {
            let path = self.path.join(relative);
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent).expect("create parent dir");
            }
            std::fs::write(&path, bytes).expect("write fixture");
            path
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

    fn gba_fixture(title: &[u8], code: &[u8]) -> Vec<u8> {
        assert!(title.len() <= 12);
        assert!(code.len() <= 4);
        let mut rom = vec![0u8; 0x200];
        rom[GBA_TITLE.start..GBA_TITLE.start + title.len()].copy_from_slice(title);
        rom[GBA_CODE.start..GBA_CODE.start + code.len()].copy_from_slice(code);
        rom
    }

    fn gb_fixture(title: &[u8], cgb_flag: u8, sgb_flag: u8) -> Vec<u8> {
        assert!(title.len() <= 15);
        let mut rom = vec![0u8; 0x200];
        rom[GB_TITLE.start..GB_TITLE.start + title.len()].copy_from_slice(title);
        rom[CGB_FLAG_OFFSET] = cgb_flag;
        rom[SGB_FLAG_OFFSET] = sgb_flag;
        if sgb_flag == 0x03 {
            rom[SGB_LICENSEE_OFFSET] = SGB_LICENSEE_CODE;
        }
        rom
    }

    #[test]
    fn platform_names_and_models() {
        assert_eq!(Platform::Gb.short(), "GB");
        assert_eq!(Platform::Gbc.short(), "GBC");
        assert_eq!(Platform::Gba.short(), "GBA");
        assert_eq!(Platform::Sgb.short(), "SGB");
        assert_eq!(Platform::Gb.long(), "Game Boy");
        assert_eq!(Platform::Gbc.long(), "Game Boy Color");
        assert_eq!(Platform::Gba.long(), "Game Boy Advance");
        assert_eq!(Platform::Sgb.long(), "Super Game Boy");
        // ABI-stable miyu_model values from include/miyu.h.
        assert_eq!(Platform::Gb.model(), 1);
        assert_eq!(Platform::Gbc.model(), 2);
        assert_eq!(Platform::Sgb.model(), 4);
        assert_eq!(Platform::Gba.model(), 6);
        assert_eq!(Platform::ALL.len(), 4);
        assert_eq!(Platform::Gba.to_string(), "GBA");
    }

    #[test]
    fn platform_serialization_is_lowercase() {
        for (platform, text) in [
            (Platform::Gb, "\"gb\""),
            (Platform::Gbc, "\"gbc\""),
            (Platform::Gba, "\"gba\""),
            (Platform::Sgb, "\"sgb\""),
        ] {
            assert_eq!(serde_json::to_string(&platform).unwrap(), text);
            let back: Platform = serde_json::from_str(text).unwrap();
            assert_eq!(back, platform);
        }
    }

    #[test]
    fn platform_from_path() {
        assert_eq!(Platform::from_path(Path::new("game.gba")), Platform::Gba);
        assert_eq!(Platform::from_path(Path::new("GAME.GBA")), Platform::Gba);
        assert_eq!(Platform::from_path(Path::new("game.gbc")), Platform::Gbc);
        assert_eq!(Platform::from_path(Path::new("game.GbC")), Platform::Gbc);
        assert_eq!(Platform::from_path(Path::new("game.gb")), Platform::Gb);
        assert_eq!(Platform::from_path(Path::new("game.")), Platform::Gb);
        assert_eq!(Platform::from_path(Path::new("game")), Platform::Gb);
    }

    #[test]
    fn rom_path_detection_is_case_insensitive() {
        for name in ["a.gb", "a.GB", "a.gbc", "a.GbC", "a.gba", "a.GBA"] {
            assert!(is_rom_path(Path::new(name)), "{name} should be a ROM path");
        }
        for name in ["a.txt", "a.gb.bak", "a.gba.txt", "a.sgb", "gb", "a.zip"] {
            assert!(
                !is_rom_path(Path::new(name)),
                "{name} should not be a ROM path"
            );
        }
        assert!(
            !is_rom_path(Path::new("")),
            "empty path should not be a ROM path"
        );
    }

    #[test]
    fn format_size_bytes_and_units() {
        assert_eq!(format_size(0), "0 B");
        assert_eq!(format_size(512), "512 B");
        assert_eq!(format_size(1023), "1023 B");
        assert_eq!(format_size(1024), "1 KB");
        assert_eq!(format_size(1536), "1.5 KB");
        assert_eq!(format_size(512 * 1024), "512 KB");
        assert_eq!(format_size(1024 * 1024), "1 MB");
        assert_eq!(format_size(32 * 1024 * 1024), "32 MB");
        assert_eq!(format_size(2 * 1024 * 1024 + 512 * 1024), "2.5 MB");
        assert_eq!(format_size(1024 * 1024 * 1024), "1 GB");
        // Rounds up across a unit boundary instead of printing 1024 KB.
        assert_eq!(format_size(1024 * 1024 - 1), "1 MB");
        assert_eq!(format_size(10 * 1024 * 1024 * 1024), "10 GB");
    }

    #[test]
    fn fnv1a_known_vectors() {
        assert_eq!(fnv1a64(b""), 0xcbf2_9ce4_8422_2325);
        assert_eq!(fnv1a64(b"a"), 0xaf63_dc4c_8601_ec8c);
        assert_eq!(fnv1a64(b"hello"), 0xa430_d846_80aa_bd0b);
    }

    #[test]
    fn state_key_is_stable_hex_and_path_sensitive() {
        let dir = TempDir::new("state-key");
        let a = dir.write("Pokemon.gba", &gba_fixture(b"POKEMON", b"BPEE"));
        let b = dir.write("Other.gba", &gba_fixture(b"OTHER", b"BXXX"));
        let key_a = state_key(&a);
        assert_eq!(key_a.len(), 16);
        assert!(
            key_a
                .chars()
                .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
        );
        assert_eq!(key_a, state_key(&a));
        assert_ne!(key_a, state_key(&b));
        // Canonical and verbatim forms of the same file map to the same key.
        let canonical = std::fs::canonicalize(&a).unwrap();
        assert_eq!(key_a, state_key(&canonical));
        // A missing path still has a deterministic key.
        let missing = dir.path().join("missing.gba");
        assert_eq!(state_key(&missing), state_key(&missing));
        assert_ne!(state_key(&missing), key_a);
    }

    #[cfg(windows)]
    #[test]
    fn state_key_ignores_windows_case_and_separators() {
        let upper = state_key(Path::new("C:/Games/Miyu/Pokemon.GBA"));
        let lower = state_key(Path::new("c:\\games\\miyu\\pokemon.gba"));
        assert_eq!(upper, lower);
        let dir = TempDir::new("state-key-case");
        let file = dir.write("Case.gba", &gba_fixture(b"CASE", b"BCAE"));
        let upper_file = dir.path().join("CASE.GBA");
        assert_eq!(state_key(&file), state_key(&upper_file));
    }

    #[test]
    fn display_filename_returns_file_name() {
        assert_eq!(
            display_filename(Path::new("C:/Games/Pokemon.gba")),
            "Pokemon.gba"
        );
        assert_eq!(display_filename(Path::new("rom.gb")), "rom.gb");
        assert_eq!(display_filename(Path::new("/")), "/");
    }

    #[test]
    fn inspect_gba_reads_title_code_platform_and_size() {
        let dir = TempDir::new("inspect-gba");
        let mut rom = gba_fixture(b"POKEMON EMER", b"BPEE");
        rom[0x0A0 + 4] = 0; // "POKE\0..." stops at the first NUL
        let path = dir.write("poke.GBA", &rom);
        let info = inspect_rom(&path).expect("GBA fixture should be recognized");
        assert_eq!(info.path, path);
        assert_eq!(info.title, "POKE");
        assert_eq!(info.game_code.as_deref(), Some("BPEE"));
        assert_eq!(info.platform, Platform::Gba);
        assert_eq!(info.size, rom.len() as u64);
    }

    #[test]
    fn inspect_gba_trims_spaces_and_handles_empty_fields() {
        let dir = TempDir::new("inspect-gba-trim");
        let spaced = dir.write("spaced.gba", &gba_fixture(b"  ZELDA  \0\0\0", b"AZLE"));
        let info = inspect_rom(&spaced).unwrap();
        // The file name wins when it disagrees with a stale cartridge header;
        // the decoded header is still available as `rom_title`.
        assert_eq!(info.title, "SPACED");
        assert_eq!(info.rom_title, "ZELDA");
        assert_eq!(info.game_code.as_deref(), Some("AZLE"));

        let blank = dir.write("My Homebrew.gba", &gba_fixture(b"\0\0\0\0", b"    "));
        let info = inspect_rom(&blank).unwrap();
        assert_eq!(info.title, "MY HOMEBREW");
        assert_eq!(info.rom_title, "");
        assert_eq!(info.game_code, None);
        assert_eq!(info.platform, Platform::Gba);
    }

    #[test]
    fn inspect_gb_family_uses_header_flags() {
        let dir = TempDir::new("inspect-gb");
        let dmg = dir.write("Tetris.gb", &gb_fixture(b"TETRIS", 0x00, 0x00));
        let info = inspect_rom(&dmg).unwrap();
        assert_eq!(info.title, "TETRIS");
        assert_eq!(info.platform, Platform::Gb);
        assert_eq!(info.game_code, None);
        assert_eq!(info.size, 0x200);

        let mut cgb_rom = gb_fixture(b"LINK\0\0\0\0\0\0\0\0\0\0\0", 0x80, 0x00);
        cgb_rom[CGB_FLAG_OFFSET] = 0x80;
        let cgb = dir.write("Link.gb", &cgb_rom);
        let info = inspect_rom(&cgb).unwrap();
        assert_eq!(info.title, "LINK");
        assert_eq!(info.platform, Platform::Gbc);

        let cgb_only = dir.write("Color.gb", &gb_fixture(b"COLOR", 0xC0, 0x00));
        assert_eq!(inspect_rom(&cgb_only).unwrap().platform, Platform::Gbc);

        let sgb = dir.write("Super.gb", &gb_fixture(b"SUPER", 0x00, 0x03));
        let info = inspect_rom(&sgb).unwrap();
        assert_eq!(info.title, "SUPER");
        assert_eq!(info.platform, Platform::Sgb);

        // An SGB flag alone (old licensee not 0x33) is not a Super Game Boy
        // title; the core's AUTO detection boots it as plain GB, so the badge
        // must agree.
        let mut flag_only = gb_fixture(b"FLAGONLY", 0x00, 0x03);
        flag_only[SGB_LICENSEE_OFFSET] = 0x01;
        let flag_only = dir.write("FlagOnly.gb", &flag_only);
        assert_eq!(inspect_rom(&flag_only).unwrap().platform, Platform::Gb);

        // CGB wins over SGB when a cartridge advertises both.
        let both = dir.write("Both.gb", &gb_fixture(b"BOTH", 0x80, 0x03));
        assert_eq!(inspect_rom(&both).unwrap().platform, Platform::Gbc);

        // A .gbc extension always selects GBC, even with an SGB flag set.
        let gbc_ext = dir.write("Ext.gbc", &gb_fixture(b"EXT", 0x00, 0x03));
        assert_eq!(inspect_rom(&gbc_ext).unwrap().platform, Platform::Gbc);

        // A non-CGB, non-SGB flag value does not change the platform.
        let other = dir.write("Other.gb", &gb_fixture(b"OTHER", 0x7F, 0x02));
        assert_eq!(inspect_rom(&other).unwrap().platform, Platform::Gb);
    }

    #[test]
    fn file_name_names_hacks_while_header_stays_available() {
        let dir = TempDir::new("title-resolution");
        let hack = dir.write("宝可梦水银.gba", &gba_fixture(b"POKEMON FIRE", b"BPRE"));
        let info = inspect_rom(&hack).unwrap();
        assert_eq!(info.title, "宝可梦水银");
        assert_eq!(info.rom_title, "POKEMON FIRE");

        // A slug that agrees with the header keeps the cartridge's own casing.
        let retail = dir.write("pokemon-fire.gba", &gba_fixture(b"POKEMON FIRE", b"BPRE"));
        let info = inspect_rom(&retail).unwrap();
        assert_eq!(info.title, "POKEMON FIRE");
        assert_eq!(info.rom_title, "POKEMON FIRE");

        // Release/platform/version suffixes are cleaned before display.
        let slug = dir.write("balatro-gba-v0.3.1.gba", &gba_fixture(b"BALATRO", b"BALA"));
        assert_eq!(inspect_rom(&slug).unwrap().title, "BALATRO");
        let dump = dir.write(
            "Pokemon FireRed (USA) (Rev 1).gba",
            &gba_fixture(b"POKEMON FIRE", b"BPRE"),
        );
        let info = inspect_rom(&dump).unwrap();
        assert_eq!(info.title, "POKEMON FIRERED");
        assert_eq!(info.rom_title, "POKEMON FIRE");

        // Generic or one/two-letter stems reveal nothing, so the header wins.
        let generic = dir.write("game.gba", &gba_fixture(b"ZELDA", b"AZLE"));
        assert_eq!(inspect_rom(&generic).unwrap().title, "ZELDA");
        let short = dir.write("A.gb", &gb_fixture(b"ALPHA", 0x00, 0x00));
        assert_eq!(inspect_rom(&short).unwrap().title, "ALPHA");
    }

    #[test]
    fn inspect_gb_title_falls_back_to_file_stem() {
        let dir = TempDir::new("inspect-gb-fallback");
        let blank = dir.write("Mystery Quest.gb", &gb_fixture(b"", 0x00, 0x00));
        let info = inspect_rom(&blank).unwrap();
        assert_eq!(info.title, "MYSTERY QUEST");
        assert_eq!(info.rom_title, "");
        let zeroed = dir.write("Zeros.gbc", &gb_fixture(b"\0\0\0", 0x00, 0x00));
        assert_eq!(inspect_rom(&zeroed).unwrap().title, "ZEROS");
    }

    #[test]
    fn inspect_rom_rejects_invalid_inputs() {
        let dir = TempDir::new("inspect-invalid");
        // Missing file.
        assert!(inspect_rom(&dir.path().join("missing.gba")).is_none());
        // Not a ROM extension.
        let txt = dir.write("notes.txt", &gba_fixture(b"NOTAROM", b"NOPE"));
        assert!(inspect_rom(&txt).is_none());
        // Too short for the header fields.
        let short_gba = dir.write("short.gba", &[0u8; 16]);
        assert!(inspect_rom(&short_gba).is_none());
        let short_gb = dir.write("short.gb", &[0u8; 0x100]);
        assert!(inspect_rom(&short_gb).is_none());
        // The GB header now extends through the old licensee byte at 0x14B,
        // so a file one byte short of that is rejected while the exact
        // minimum length still works (title + platform from the header).
        let one_short = dir.write("one-short.gb", &vec![0u8; GB_HEADER_LEN - 1]);
        assert!(inspect_rom(&one_short).is_none());
        let mut exact_bytes = vec![0u8; GB_HEADER_LEN];
        exact_bytes[GB_TITLE.start..GB_TITLE.start + 5].copy_from_slice(b"EXACT");
        let exact = dir.write("exact.gb", &exact_bytes);
        let info = inspect_rom(&exact).unwrap();
        assert_eq!(info.title, "EXACT");
        assert_eq!(info.platform, Platform::Gb);
        assert_eq!(info.size, GB_HEADER_LEN as u64);
        // A directory with a ROM extension is not a ROM file.
        let dir_named_gba = dir.path().join("folder.gba");
        std::fs::create_dir_all(&dir_named_gba).unwrap();
        assert!(inspect_rom(&dir_named_gba).is_none());
    }

    #[test]
    fn scan_library_recurses_filters_dedupes_and_sorts() {
        let dir = TempDir::new("scan");
        let root = dir.path().join("roms");
        let write = |relative: &str, bytes: &[u8]| -> PathBuf {
            let path = root.join(relative);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, bytes).unwrap();
            path
        };
        let zelda = write("zelda.gba", &gba_fixture(b"ZELDA", b"AZLE"));
        let beta = write("sub/beta.gb", &gb_fixture(b"beta", 0x00, 0x00));
        let alpha = write("sub/deep/alpha.gbc", &gb_fixture(b"Alpha", 0x80, 0x00));
        // Depth 4 below the root is included, depth 5 is not.
        let depth4 = write(
            "d1/d2/d3/d4/ExactlyFour.gba",
            &gba_fixture(b"FOUR", b"FOUR"),
        );
        let _depth5 = write("d1/d2/d3/d4/d5/TooDeep.gba", &gba_fixture(b"DEEP", b"DEEP"));
        // Hidden directories and non-ROM files are ignored.
        let _hidden = write(".hidden/secret.gba", &gba_fixture(b"HIDDEN", b"HIDE"));
        let _hidden_nested = write("sub/.cache/cached.gba", &gba_fixture(b"CACHE", b"CACH"));
        let _text = write("sub/readme.txt", b"not a rom");
        // Invalid short ROM is skipped, not fatal.
        let _short = write("sub/broken.gba", &[0u8; 8]);

        // Repeated + overlapping-looking root (trailing separator) dedupes.
        let mut root_slash = root.clone().into_os_string();
        root_slash.push(std::path::MAIN_SEPARATOR_STR);
        let scanned = scan_library(&[root.clone(), PathBuf::from(root_slash), root.clone()]);
        let titles: Vec<&str> = scanned.iter().map(|game| game.title.as_str()).collect();
        assert_eq!(titles, vec!["Alpha", "beta", "EXACTLYFOUR", "ZELDA"]);
        let paths: Vec<&Path> = scanned.iter().map(|game| game.path.as_path()).collect();
        assert!(paths.contains(&beta.as_path()));
        assert!(paths.contains(&alpha.as_path()));
        assert!(paths.contains(&zelda.as_path()));
        assert!(paths.contains(&depth4.as_path()));
        // Sorted case-insensitively by title.
        assert_eq!(scanned.len(), 4);
        // Starting from an overlapping child root does not duplicate or drop
        // entries; the directory already visited is skipped.
        let nested_first = scan_library(&[root.join("sub"), root.clone()]);
        assert_eq!(nested_first, scanned);
        let alpha_info = scanned.iter().find(|g| g.title == "Alpha").unwrap();
        assert_eq!(alpha_info.platform, Platform::Gbc);
        let beta_info = scanned.iter().find(|g| g.title == "beta").unwrap();
        assert_eq!(beta_info.platform, Platform::Gb);
    }

    #[test]
    fn scan_library_handles_missing_and_empty_roots() {
        let dir = TempDir::new("scan-empty");
        assert!(scan_library(&[]).is_empty());
        assert!(scan_library(&[dir.path().join("does-not-exist")]).is_empty());
        assert!(scan_library(&[dir.path().to_path_buf()]).is_empty());
    }

    #[test]
    fn scan_library_caps_entries() {
        let dir = TempDir::new("scan-cap");
        let root = dir.path().join("many");
        std::fs::create_dir_all(&root).unwrap();
        let rom = gba_fixture(b"MANY", b"MANY");
        for index in 0..(MAX_LIBRARY_ENTRIES + 5) {
            let path = root.join(format!("game-{index:04}.gba"));
            std::fs::write(&path, &rom).unwrap();
        }
        let scanned = scan_library(&[root]);
        assert_eq!(scanned.len(), MAX_LIBRARY_ENTRIES);
    }
}
