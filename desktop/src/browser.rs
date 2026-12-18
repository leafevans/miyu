// SPDX-License-Identifier: MPL-2.0
//! In-app file and folder browser state (no native dialog dependency).

use std::fs;
use std::path::{Path, PathBuf};

use crate::library::{GameInfo, format_size, inspect_rom, is_rom_path};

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
}

impl BrowserState {
    pub fn open(start: Option<PathBuf>, mode: BrowserMode) -> Self {
        let fallback = home_dir();
        let start = start.filter(|path| path.is_dir()).unwrap_or(fallback);
        let mut state = Self {
            mode,
            dir: start,
            entries: Vec::new(),
            error: None,
        };
        state.reload();
        state
    }

    pub fn navigate(&mut self, dir: PathBuf) {
        if dir.is_dir() {
            self.dir = dir;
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
        for entry in read.flatten() {
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') {
                continue;
            }
            let is_dir = path.is_dir();
            if !is_dir && (self.mode == BrowserMode::AddFolder || !is_rom_path(&path)) {
                continue;
            }
            let info = if is_dir { None } else { inspect_rom(&path) };
            let size = if is_dir {
                0
            } else {
                entry.metadata().map(|meta| meta.len()).unwrap_or(0)
            };
            self.entries.push(BrowserEntry {
                name,
                path,
                is_dir,
                info,
                size,
            });
        }
        self.entries.sort_by(|a, b| {
            b.is_dir
                .cmp(&a.is_dir)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
    }

    pub fn go_up(&mut self) -> bool {
        match self.dir.parent() {
            Some(parent) if parent != self.dir => {
                let parent = parent.to_path_buf();
                self.navigate(parent);
                true
            }
            _ => false,
        }
    }

    pub fn breadcrumb(&self) -> String {
        self.dir.display().to_string()
    }

    pub fn size_label(entry: &BrowserEntry) -> String {
        if entry.is_dir {
            "Folder".to_string()
        } else {
            format_size(entry.size)
        }
    }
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
        for letter in b'A'..=b'Z' {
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
    if let Some(dir) = last_dir {
        if dir.is_dir() {
            return dir.to_path_buf();
        }
    }
    home_dir()
}
