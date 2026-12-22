// SPDX-License-Identifier: MPL-2.0
//! In-app file and folder browser state (no native dialog dependency).

use std::fs;
use std::path::{Path, PathBuf};

use crate::library::{GameInfo, inspect_rom, is_rom_path};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum BrowserMode {
    OpenRom,
    AddFolder,
}

#[derive(Clone, Debug)]
pub struct BrowserEntry {
    pub name: String,
    pub path: PathBuf,
    pub is_dir: bool,
    pub info: Option<GameInfo>,
    pub size: u64,
}

#[derive(Clone, Debug)]
pub struct BrowserState {
    pub mode: BrowserMode,
    pub dir: PathBuf,
    pub entries: Vec<BrowserEntry>,
    pub error: Option<String>,
    /// Quick-access locations probed once when the sheet opens, not on every
    /// render/paint (drive-letter probes can block on removable/network drives).
    pub quick: Vec<(&'static str, PathBuf)>,
}

impl BrowserState {
    pub fn open(start: Option<PathBuf>, mode: BrowserMode) -> Self {
        let fallback = home_dir();
        let start = start.filter(|path| path.is_dir()).unwrap_or(fallback);
        // Keep `dir` absolute so `go_up` and the header path behave the same
        // whether the start came from settings, a CLI option or ".".
        let start = absolute_dir(start);
        let quick = quick_locations();
        let mut state = Self {
            mode,
            dir: start,
            entries: Vec::new(),
            error: None,
            quick,
        };
        state.reload();
        state
    }

    pub fn navigate(&mut self, dir: PathBuf) {
        if dir.is_dir() {
            self.dir = absolute_dir(dir);
            self.reload();
        } else {
            self.error = Some(format!("Not a folder: {}", dir.display()));
        }
    }

    pub fn reload(&mut self) {
        self.entries.clear();
        self.error = None;
        let read = match fs::read_dir(&self.dir) {
            Ok(read) => read,
            Err(err) => {
                self.error = Some(format!("Cannot open {}: {err}", self.dir.display()));
                return;
            }
        };
        let mut entries = Vec::new();
        for entry in read.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') {
                continue;
            }
            // `DirEntry::file_type` is free on Windows (it comes from the
            // directory entry), unlike `path.is_dir()`/`metadata()` which
            // each open the file. Only symlinks need a metadata follow-up.
            let Ok(file_type) = entry.file_type() else {
                continue;
            };
            let is_dir = if file_type.is_dir() {
                true
            } else if file_type.is_symlink() {
                entry.metadata().map(|meta| meta.is_dir()).unwrap_or(false)
            } else {
                false
            };
            let path = entry.path();
            if is_dir {
                entries.push(BrowserEntry {
                    name,
                    path,
                    is_dir: true,
                    info: None,
                    size: 0,
                });
                continue;
            }
            if self.mode == BrowserMode::AddFolder || !is_rom_path(&path) {
                continue;
            }
            // `inspect_rom` already stats the file; reuse its size instead of
            // issuing a second metadata call for every ROM.
            let info = inspect_rom(&path);
            let size = match &info {
                Some(info) => info.size,
                None => entry.metadata().map(|meta| meta.len()).unwrap_or(0),
            };
            entries.push(BrowserEntry {
                name,
                path,
                is_dir: false,
                info,
                size,
            });
        }
        // Precompute each sort key once; case-insensitive name, with the
        // original name as a deterministic tie-breaker.
        entries.sort_by_cached_key(|entry| {
            (!entry.is_dir, entry.name.to_lowercase(), entry.name.clone())
        });
        self.entries = entries;
    }

    pub fn go_up(&mut self) -> bool {
        match parent_dir(&self.dir) {
            Some(parent) => {
                self.navigate(parent);
                true
            }
            None => false,
        }
    }
}

/// Make a directory path absolute without resolving symlinks or adding the
/// Windows verbatim prefix, so the displayed path stays friendly.
fn absolute_dir(dir: PathBuf) -> PathBuf {
    if dir.is_absolute() {
        dir
    } else {
        std::path::absolute(&dir).unwrap_or(dir)
    }
}

/// Parent directory for navigation, or `None` at a filesystem root.
///
/// Unlike `Path::parent`, a bare relative component (`a`, `.`) resolves to
/// the current directory (or nothing for `.`) instead of the empty path,
/// which is never a valid folder to navigate to.
fn parent_dir(dir: &Path) -> Option<PathBuf> {
    let parent = dir.parent()?;
    if parent == dir {
        return None;
    }
    if parent.as_os_str().is_empty() {
        let name = dir.as_os_str();
        if name.is_empty() || name == "." {
            return None;
        }
        return Some(PathBuf::from("."));
    }
    Some(parent.to_path_buf())
}

#[cfg(target_os = "windows")]
fn logical_drives() -> u32 {
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetLogicalDrives() -> u32;
    }
    // SAFETY: plain Win32 query with no pointers.
    unsafe { GetLogicalDrives() }
}

pub fn home_dir() -> PathBuf {
    if let Ok(profile) = std::env::var("USERPROFILE") {
        let path = PathBuf::from(profile);
        if path.is_dir() {
            return path;
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        let path = PathBuf::from(home);
        if path.is_dir() {
            return path;
        }
    }
    PathBuf::from(".")
}

/// Common starting points shown in the file browser sidebar.
pub fn quick_locations() -> Vec<(&'static str, PathBuf)> {
    let home = home_dir();
    let mut spots: Vec<(&'static str, PathBuf)> = vec![("Home", home.clone())];
    for (label, name) in [
        ("Desktop", "Desktop"),
        ("Documents", "Documents"),
        ("Downloads", "Downloads"),
    ] {
        let path = home.join(name);
        if path.is_dir() {
            spots.push((label, path));
        }
    }
    #[cfg(target_os = "windows")]
    {
        // Ask Windows which drive letters exist instead of probing all 26
        // roots with is_dir(); a missing floppy/removable/network letter can
        // block for seconds, while this is a single cheap call.
        let mask = match logical_drives() {
            0 => u32::MAX,
            mask => mask,
        };
        for letter in b'A'..=b'Z' {
            if mask & (1 << (letter - b'A')) == 0 {
                continue;
            }
            let root = PathBuf::from(format!("{}:\\", letter as char));
            if root.is_dir() {
                let label: &'static str = match letter {
                    b'C' => "Local Disk (C:)",
                    b'D' => "Data (D:)",
                    _ => "Drive",
                };
                spots.push((label, root));
            }
        }
    }
    #[cfg(not(target_os = "windows"))]
    {
        spots.push(("Root", Path::new("/").to_path_buf()));
    }
    spots
}

pub fn default_open_dir(last_dir: Option<&Path>) -> PathBuf {
    if let Some(dir) = last_dir
        && dir.is_dir()
    {
        return dir.to_path_buf();
    }
    home_dir()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_TEMP_ID: AtomicU64 = AtomicU64::new(0);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(tag: &str) -> Self {
            let unique = format!(
                "miyu-desktop-browser-{tag}-{}-{}",
                std::process::id(),
                NEXT_TEMP_ID.fetch_add(1, Ordering::Relaxed)
            );
            let primary = std::env::temp_dir().join(&unique);
            let path = if std::fs::create_dir_all(&primary).is_ok() {
                primary
            } else {
                let fallback = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                    .join("target")
                    .join("miyu-test-tmp")
                    .join(&unique);
                std::fs::create_dir_all(&fallback).expect("create temp dir");
                fallback
            };
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }

        fn write(&self, relative: &str, bytes: &[u8]) -> PathBuf {
            let path = self.0.join(relative);
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent).expect("create parent");
            }
            std::fs::write(&path, bytes).expect("write fixture");
            path
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// 0x200-byte GBA fixture with the given header title.
    fn gba(title: &[u8]) -> Vec<u8> {
        let mut rom = vec![0u8; 0x200];
        rom[0x0A0..0x0A0 + title.len()].copy_from_slice(title);
        rom
    }

    /// 0x200-byte GB fixture with the given header title.
    fn gb(title: &[u8]) -> Vec<u8> {
        let mut rom = vec![0u8; 0x200];
        rom[0x134..0x134 + title.len()].copy_from_slice(title);
        rom
    }

    #[test]
    fn parent_dir_handles_roots_and_relative_components() {
        assert_eq!(
            parent_dir(Path::new("a/b")).as_deref(),
            Some(Path::new("a"))
        );
        assert_eq!(
            parent_dir(Path::new("a")).as_deref(),
            Some(Path::new(".")),
            "a bare relative component resolves to the current directory"
        );
        assert_eq!(parent_dir(Path::new(".")), None);
        assert_eq!(parent_dir(Path::new("")), None);
        assert_eq!(parent_dir(Path::new("/")), None);
        #[cfg(windows)]
        {
            assert_eq!(
                parent_dir(Path::new(r"C:\games\miyu")).as_deref(),
                Some(Path::new(r"C:\games"))
            );
            assert_eq!(parent_dir(Path::new(r"C:\")), None);
            assert_eq!(
                parent_dir(Path::new(r"C:\games")).as_deref(),
                Some(Path::new(r"C:\"))
            );
        }
    }

    #[test]
    fn reload_filters_sorts_and_reads_rom_headers() {
        let dir = TempDir::new("reload");
        let root = dir.path();
        std::fs::create_dir_all(root.join("Zdir")).unwrap();
        std::fs::create_dir_all(root.join("sub")).unwrap();
        let alpha = dir.write("A.gb", &gb(b"ALPHA"));
        let zed = dir.write("b.gba", &gba(b"ZED"));
        let broken = dir.write("broken.gba", &[0u8; 8]);
        let _notes = dir.write("notes.txt", b"not a rom");
        let _hidden_file = dir.write(".hidden.gba", &gba(b"HIDDEN"));
        let _hidden_dir = dir.write(".cache/inner.gba", &gba(b"CACHE"));
        let _nested = dir.write("sub/inner.gba", &gba(b"INNER"));

        let state = BrowserState::open(Some(root.to_path_buf()), BrowserMode::OpenRom);
        assert!(state.error.is_none(), "{:?}", state.error);
        assert!(state.dir.is_absolute());
        let names: Vec<&str> = state.entries.iter().map(|e| e.name.as_str()).collect();
        // Folders first (case-insensitive), then ROMs by name; hidden entries,
        // non-ROM files and nested files are not listed in the current folder.
        assert_eq!(names, vec!["sub", "Zdir", "A.gb", "b.gba", "broken.gba"]);
        let a = state.entries.iter().find(|e| e.name == "A.gb").unwrap();
        assert!(!a.is_dir);
        assert_eq!(a.path, alpha);
        let info = a.info.as_ref().expect("header read");
        assert_eq!(info.title, "ALPHA");
        assert_eq!(a.size, 0x200);
        let z = state.entries.iter().find(|e| e.name == "b.gba").unwrap();
        assert_eq!(z.path, zed);
        assert_eq!(z.info.as_ref().unwrap().title, "ZED");
        let bad = state
            .entries
            .iter()
            .find(|e| e.name == "broken.gba")
            .unwrap();
        assert_eq!(bad.path, broken);
        assert!(bad.info.is_none(), "too-short ROM keeps no metadata");
        assert_eq!(bad.size, 8, "invalid ROM still shows its file size");
        let sub = state.entries.iter().find(|e| e.name == "sub").unwrap();
        assert!(sub.is_dir && sub.info.is_none() && sub.size == 0);

        // Add-folder mode lists directories only.
        let state = BrowserState::open(Some(root.to_path_buf()), BrowserMode::AddFolder);
        let names: Vec<&str> = state.entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, vec!["sub", "Zdir"]);
    }

    #[test]
    fn navigate_and_go_up_behave_for_missing_relative_and_root_dirs() {
        let dir = TempDir::new("navigate");
        let sub = dir.path().join("one").join("two");
        std::fs::create_dir_all(&sub).unwrap();
        let absolute_sub = std::path::absolute(&sub).unwrap();
        let mut state = BrowserState::open(Some(sub.clone()), BrowserMode::AddFolder);
        assert_eq!(state.dir, absolute_sub);

        // Missing target: error is reported and the current directory stays.
        let missing = dir.path().join("does-not-exist");
        state.navigate(missing.clone());
        assert_eq!(state.dir, absolute_sub);
        let err = state.error.as_deref().expect("error for missing folder");
        assert!(err.contains("Not a folder"), "{err}");
        assert!(err.contains("does-not-exist"), "{err}");

        // A successful navigation clears the previous error.
        let one = std::path::absolute(dir.path().join("one")).unwrap();
        state.navigate(one.clone());
        assert_eq!(state.dir, one);
        assert!(state.error.is_none());
        assert!(state.go_up());
        assert_eq!(
            state.dir,
            std::path::absolute(dir.path()).unwrap(),
            "going up from one lands back in the temp root"
        );

        // "." has nowhere to go up, and must not produce an error.
        let mut dot = BrowserState {
            mode: BrowserMode::AddFolder,
            dir: PathBuf::from("."),
            entries: Vec::new(),
            error: None,
            quick: Vec::new(),
        };
        assert!(!dot.go_up());
        assert!(dot.error.is_none());
    }

    #[test]
    fn quick_locations_start_with_home_and_use_existing_paths() {
        let spots = quick_locations();
        assert_eq!(spots[0].0, "Home");
        assert_eq!(spots[0].1, home_dir());
        assert!(spots.iter().all(|(_, path)| path.is_dir()), "{spots:?}");
        #[cfg(target_os = "windows")]
        assert!(
            spots
                .iter()
                .skip(1)
                .any(|(_, path)| path.parent().is_none_or(|parent| parent == path)),
            "expected at least the system drive in {spots:?}"
        );
    }
}
