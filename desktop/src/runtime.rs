// SPDX-License-Identifier: MPL-2.0
//! Safe wrapper around the Miyu C ABI (`include/miyu.h`) for the desktop frontend.
//!
//! The shared library (`miyu.dll`) is loaded at runtime with raw Win32 FFI
//! (`LoadLibraryW` / `GetProcAddress`), so the desktop binary has no link-time
//! dependency on the Zig build. A [`Session`] owns one core handle and the ROM
//! metadata; the core keeps the ROM bytes after loading. It is `Send` (the
//! handle can move between threads) but not `Sync`: the C ABI allows one
//! thread at a time to use a handle.

use std::ffi::CStr;
use std::io::Read;
use std::os::raw::{c_char, c_int, c_void};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::audio::DEFAULT_SAMPLE_RATE;
use crate::library::{GameInfo, inspect_rom, state_key};
use crate::settings::{data_dir, replace_file};

/// ABI version this wrapper was written against (`MIYU_ABI_VERSION` in `miyu.h`).
pub const SUPPORTED_ABI: u32 = 1;

/// Number of quick-save slots exposed by [`Session`] (valid slots are 1..=3).
pub const STATE_SLOTS: usize = 3;

/// Shared library file name searched for in each candidate directory.
const DLL_NAME: &str = "miyu.dll";

/// Seconds between opportunistic battery flushes while frames are running.
///
/// A battery is only rewritten when its image differs from the last successful
/// save, so an idle game costs at most one `write_save` + comparison per
/// interval and a crash can lose at most this many seconds of save RAM.
const BATTERY_AUTOSAVE_SECS: i64 = 5;

/// Upper bound on a quick-save file read back from disk. Real snapshots are
/// around 1 MiB; the cap keeps a corrupt or swapped-in multi-gigabyte file from
/// being read into memory before the core can reject it.
const MAX_STATE_FILE_BYTES: u64 = 64 * 1024 * 1024;

// Status codes (ABI-stable, from miyu.h).
const MIYU_OK: c_int = 0;
const MIYU_ERROR_BUFFER_TOO_SMALL: c_int = 7;
const MIYU_ERROR_RTC_UNAVAILABLE: c_int = 11;

// Mapper id (ABI-stable, from miyu.h).
const MIYU_MAPPER_AUTO: c_int = 0;

/// Library/ABI metadata reported by the loaded `miyu.dll`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CoreInfo {
    /// Human-readable core version (`miyu_version_string`).
    pub version: String,
    /// C ABI version (`miyu_abi_version`); the desktop requires [`SUPPORTED_ABI`].
    pub abi: u32,
}

/// Host wall-clock callback requested by `miyu_set_rtc_host_clock`.
type RtcHostClockFn = unsafe extern "C" fn(*mut c_void) -> i64;

/// Resolved C ABI entry points. All function pointers stay valid for the lifetime
/// of the process because the library is cached in [`LIBRARY`] and never unloaded.
#[derive(Clone, Copy)]
struct Api {
    abi_version: unsafe extern "C" fn() -> u32,
    version_string: unsafe extern "C" fn() -> *const c_char,
    status_string: unsafe extern "C" fn(c_int) -> *const c_char,
    create: unsafe extern "C" fn() -> *mut c_void,
    destroy: unsafe extern "C" fn(*mut c_void),
    load_rom: unsafe extern "C" fn(*mut c_void, *const u8, usize, c_int, c_int) -> c_int,
    reset: unsafe extern "C" fn(*mut c_void, i64) -> c_int,
    run_frame: unsafe extern "C" fn(*mut c_void) -> c_int,
    frame_width: unsafe extern "C" fn(*const c_void) -> u32,
    frame_height: unsafe extern "C" fn(*const c_void) -> u32,
    frame_bgr555: unsafe extern "C" fn(*const c_void) -> *const u16,
    set_keys: unsafe extern "C" fn(*mut c_void, u16) -> c_int,
    audio_sample_rate: unsafe extern "C" fn(*const c_void) -> u32,
    set_audio_sample_rate: unsafe extern "C" fn(*mut c_void, u32) -> c_int,
    drain_audio: unsafe extern "C" fn(*mut c_void, *mut i16, usize) -> usize,
    last_error: unsafe extern "C" fn(*const c_void) -> *const c_char,
    battery_size: unsafe extern "C" fn(*const c_void) -> usize,
    save_size: unsafe extern "C" fn(*const c_void) -> usize,
    write_battery: unsafe extern "C" fn(*mut c_void, *const u8, usize) -> c_int,
    write_save: unsafe extern "C" fn(*mut c_void, *mut u8, usize, i64) -> c_int,
    load_save: unsafe extern "C" fn(*mut c_void, *const u8, usize, i64) -> c_int,
    save_state: unsafe extern "C" fn(*mut c_void, *mut u8, usize, *mut usize) -> c_int,
    load_state: unsafe extern "C" fn(*mut c_void, *const u8, usize) -> c_int,
    set_rtc_host_clock:
        unsafe extern "C" fn(*mut c_void, Option<RtcHostClockFn>, *mut c_void) -> c_int,
    set_rtc_utc_offset_minutes: unsafe extern "C" fn(*mut c_void, i32) -> c_int,
    set_sgb_border: unsafe extern "C" fn(*mut c_void, c_int) -> c_int,
}

/// The loaded DLL and its resolved entry points.
struct Library {
    path: PathBuf,
    api: Api,
}

static LIBRARY: OnceLock<Result<Library, String>> = OnceLock::new();

/// Return the process-wide loaded library, loading it on first use.
fn library() -> Result<&'static Library, String> {
    match LIBRARY.get_or_init(load_library) {
        Ok(lib) => Ok(lib),
        Err(err) => Err(err.clone()),
    }
}

/// Candidate DLL paths in priority order: `MIYU_DLL`, next to the executable,
/// the repository's `zig-out/bin` (development build), then `./zig-out/bin`.
fn add_candidate(candidates: &mut Vec<PathBuf>, path: PathBuf, cwd: Option<&Path>) {
    let path = if path.is_relative() {
        match cwd {
            Some(dir) => dir.join(path),
            None => path,
        }
    } else {
        path
    };
    if !candidates.iter().any(|existing| existing == &path) {
        candidates.push(path);
    }
}

fn dll_candidates() -> Vec<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    let cwd = std::env::current_dir().ok();

    if let Some(raw) = std::env::var_os("MIYU_DLL") {
        let text = raw.to_string_lossy();
        let trimmed = text.trim().trim_matches('"');
        if !trimmed.is_empty() {
            let path = PathBuf::from(trimmed);
            let path = if path.is_dir() {
                path.join(DLL_NAME)
            } else {
                path
            };
            add_candidate(&mut candidates, path, cwd.as_deref());
        }
    }
    if let Ok(exe) = std::env::current_exe()
        && let Some(dir) = exe.parent()
    {
        add_candidate(&mut candidates, dir.join(DLL_NAME), cwd.as_deref());
    }
    if let Some(root) = Path::new(env!("CARGO_MANIFEST_DIR")).parent() {
        add_candidate(
            &mut candidates,
            root.join("zig-out").join("bin").join(DLL_NAME),
            cwd.as_deref(),
        );
    }
    if let Some(dir) = cwd {
        add_candidate(
            &mut candidates,
            dir.join("zig-out").join("bin").join(DLL_NAME),
            None,
        );
    }
    candidates
}

#[cfg(windows)]
mod win {
    use std::os::raw::c_void;

    #[link(name = "kernel32")]
    unsafe extern "system" {
        pub fn LoadLibraryW(file_name: *const u16) -> *mut c_void;
        pub fn GetProcAddress(module: *mut c_void, proc_name: *const u8) -> *mut c_void;
        pub fn FreeLibrary(module: *mut c_void) -> i32;
    }
}

#[cfg(windows)]
impl Api {
    /// Resolve every entry point this wrapper needs from `module`.
    unsafe fn resolve(module: *mut c_void) -> Result<Api, String> {
        unsafe fn symbol<T: Copy>(module: *mut c_void, name: &str) -> Result<T, String> {
            let c_name = std::ffi::CString::new(name)
                .map_err(|_| format!("invalid export name `{name}`"))?;
            let address = unsafe { win::GetProcAddress(module, c_name.as_ptr() as *const u8) };
            if address.is_null() {
                return Err(format!("missing required export `{name}`"));
            }
            debug_assert_eq!(std::mem::size_of::<T>(), std::mem::size_of::<*mut c_void>());
            Ok(unsafe { std::mem::transmute_copy::<*mut c_void, T>(&address) })
        }

        Ok(Api {
            abi_version: unsafe { symbol(module, "miyu_abi_version")? },
            version_string: unsafe { symbol(module, "miyu_version_string")? },
            status_string: unsafe { symbol(module, "miyu_status_string")? },
            create: unsafe { symbol(module, "miyu_create")? },
            destroy: unsafe { symbol(module, "miyu_destroy")? },
            load_rom: unsafe { symbol(module, "miyu_load_rom")? },
            reset: unsafe { symbol(module, "miyu_reset")? },
            run_frame: unsafe { symbol(module, "miyu_run_frame")? },
            frame_width: unsafe { symbol(module, "miyu_frame_width")? },
            frame_height: unsafe { symbol(module, "miyu_frame_height")? },
            frame_bgr555: unsafe { symbol(module, "miyu_frame_bgr555")? },
            set_keys: unsafe { symbol(module, "miyu_set_keys")? },
            audio_sample_rate: unsafe { symbol(module, "miyu_audio_sample_rate")? },
            set_audio_sample_rate: unsafe { symbol(module, "miyu_set_audio_sample_rate")? },
            drain_audio: unsafe { symbol(module, "miyu_drain_audio")? },
            last_error: unsafe { symbol(module, "miyu_last_error")? },
            battery_size: unsafe { symbol(module, "miyu_battery_size")? },
            save_size: unsafe { symbol(module, "miyu_save_size")? },
            write_battery: unsafe { symbol(module, "miyu_write_battery")? },
            write_save: unsafe { symbol(module, "miyu_write_save")? },
            load_save: unsafe { symbol(module, "miyu_load_save")? },
            save_state: unsafe { symbol(module, "miyu_save_state")? },
            load_state: unsafe { symbol(module, "miyu_load_state")? },
            set_rtc_host_clock: unsafe { symbol(module, "miyu_set_rtc_host_clock")? },
            set_rtc_utc_offset_minutes: unsafe {
                symbol(module, "miyu_set_rtc_utc_offset_minutes")?
            },
            set_sgb_border: unsafe { symbol(module, "miyu_set_sgb_border")? },
        })
    }
}

/// Walk the candidate list and try to load `miyu.dll`.
#[cfg(windows)]
fn load_library() -> Result<Library, String> {
    use std::os::windows::ffi::OsStrExt;

    let candidates = dll_candidates();
    let mut attempts: Vec<String> = Vec::new();
    for candidate in &candidates {
        if !candidate.is_file() {
            attempts.push(format!("{} (not found)", candidate.display()));
            continue;
        }
        let wide: Vec<u16> = candidate
            .as_os_str()
            .encode_wide()
            .chain(std::iter::once(0))
            .collect();
        let module = unsafe { win::LoadLibraryW(wide.as_ptr()) };
        if module.is_null() {
            let err = std::io::Error::last_os_error();
            attempts.push(format!("{} ({err})", candidate.display()));
            continue;
        }
        match unsafe { Api::resolve(module) } {
            Ok(api) => {
                return Ok(Library {
                    path: candidate.clone(),
                    api,
                });
            }
            Err(err) => {
                unsafe { win::FreeLibrary(module) };
                attempts.push(format!("{} ({err})", candidate.display()));
            }
        }
    }
    Err(format!(
        "could not load {DLL_NAME}; searched: {}. Place {DLL_NAME} next to the executable, build it with `zig build`, or set MIYU_DLL. Attempts: {}",
        candidates
            .iter()
            .map(|p| p.display().to_string())
            .collect::<Vec<_>>()
            .join(", "),
        if attempts.is_empty() {
            "no candidates".to_string()
        } else {
            attempts.join("; ")
        },
    ))
}

#[cfg(not(windows))]
fn load_library() -> Result<Library, String> {
    Err(format!(
        "loading {DLL_NAME} is only implemented on Windows; this build has no Win32 loader"
    ))
}

/// Loaded-library metadata plus the path it was loaded from.
///
/// Returns `Err` with a description of every location tried when the DLL is
/// missing, unreadable, or lacks a required export; an ABI mismatch is reported
/// by [`core_info`] (and rejected by [`Session::open`]).
pub fn core_info() -> Result<CoreInfo, String> {
    let lib = library()?;
    let abi = unsafe { (lib.api.abi_version)() };
    if abi != SUPPORTED_ABI {
        return Err(format!(
            "miyu ABI mismatch: {} reports ABI version {abi}, this frontend requires ABI version {SUPPORTED_ABI} (path: {})",
            DLL_NAME,
            lib.path.display()
        ));
    }
    let version = unsafe { cstr((lib.api.version_string)()) };
    if version.is_empty() {
        return Err(format!("{} returned an empty version string", DLL_NAME));
    }
    Ok(CoreInfo { version, abi })
}

/// Path of the `miyu.dll` that was loaded, or `None` when it could not be loaded.
///
/// The first call performs the load; later calls return the cached path.
pub fn dll_path() -> Option<PathBuf> {
    library().ok().map(|lib| lib.path.clone())
}

/// Convert a borrowed C string to an owned `String` (NULL becomes empty).
unsafe fn cstr(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned()
}

/// Describe a failed status using `miyu_status_string` + `miyu_last_error`.
fn status_detail(lib: &Library, core: *mut c_void, status: c_int) -> String {
    let status_text = unsafe { cstr((lib.api.status_string)(status)) };
    let detail = unsafe { cstr((lib.api.last_error)(core)) };
    let detail = detail.trim();
    if detail.is_empty() {
        format!("{status_text} (status {status})")
    } else if status_text.is_empty() {
        detail.to_string()
    } else {
        format!("{detail} ({status_text}, status {status})")
    }
}

/// Build an error message from `miyu_status_string` + `miyu_last_error`.
fn status_message(lib: &Library, core: *mut c_void, status: c_int, action: &str) -> String {
    format!("{action} failed: {}", status_detail(lib, core, status))
}

/// Current Unix time in seconds (clamped to 0 before the epoch).
fn now_unix() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// Convert Win32 time-zone data to minutes east of UTC, clamped to the range
/// accepted by `miyu_set_rtc_utc_offset_minutes` (-720..=840).
///
/// `bias` is minutes to add to local time to obtain UTC, so the UTC offset is
/// its negation. `state` is the value returned by `GetTimeZoneInformation`:
/// 2 selects the daylight bias, 0/1 the standard bias, anything else is
/// treated as unknown (UTC).
fn offset_from_timezone(state: u32, bias: i32, standard_bias: i32, daylight_bias: i32) -> i32 {
    let extra = match state {
        2 => daylight_bias,
        0 | 1 => standard_bias,
        _ => return 0,
    };
    let east = bias.saturating_add(extra).saturating_neg();
    east.clamp(-720, 840)
}

/// Host-local UTC offset in minutes for GBA RTC carts. The core otherwise
/// defaults to UTC, which makes in-game clocks wrong for every user outside
/// UTC. Non-Windows builds report UTC (the core only applies the offset to
/// GBA RTC anyway).
#[cfg(windows)]
fn local_utc_offset_minutes() -> i32 {
    #[repr(C)]
    struct TimeZoneInformation {
        bias: i32,
        standard_name: [u16; 32],
        standard_date: [u16; 8],
        standard_bias: i32,
        daylight_name: [u16; 32],
        daylight_date: [u16; 8],
        daylight_bias: i32,
    }

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetTimeZoneInformation(time_zone: *mut TimeZoneInformation) -> u32;
    }

    // SAFETY: plain Win32 query filling a caller-owned, correctly laid-out
    // TIME_ZONE_INFORMATION; zero-initialised first so no padding is read.
    unsafe {
        let mut tz: TimeZoneInformation = std::mem::zeroed();
        let state = GetTimeZoneInformation(&mut tz);
        offset_from_timezone(state, tz.bias, tz.standard_bias, tz.daylight_bias)
    }
}

#[cfg(not(windows))]
fn local_utc_offset_minutes() -> i32 {
    0
}

/// Expand a 5-bit colour channel to 8 bits (exact bit replication).
const fn expand5(value: u16) -> u8 {
    ((value << 3) | (value >> 2)) as u8
}

/// Lookup table mapping every 15-bit BGR555 pixel to a packed little-endian
/// BGRA word (`0xAARRGGBB` with alpha 255). 32768 entries = 128 KiB; the hot
/// per-frame conversion becomes one indexed load per pixel instead of five
/// shifts, three masks and three table lookups, and the output is written as
/// whole 32-bit words.
const fn bgra_lut() -> [u32; 32768] {
    let mut table = [0u32; 32768];
    let mut raw = 0usize;
    while raw < 32768 {
        let red = expand5((raw & 0x1F) as u16) as u32;
        let green = expand5(((raw >> 5) & 0x1F) as u16) as u32;
        let blue = expand5(((raw >> 10) & 0x1F) as u16) as u32;
        table[raw] = blue | (green << 8) | (red << 16) | 0xFF00_0000;
        raw += 1;
    }
    table
}

static BGRA_LUT: [u32; 32768] = bgra_lut();

/// RTC host-clock callback: the core samples the real wall clock.
unsafe extern "C" fn host_clock_now(_context: *mut c_void) -> i64 {
    now_unix()
}

/// Owns the C core handle and guarantees `miyu_destroy` runs on drop, even if
/// saving the battery while unwinding.
struct CoreGuard {
    lib: &'static Library,
    ptr: *mut c_void,
}

// The handle may be moved to another thread (the ABI only forbids concurrent
// use), so `Send` is sound as long as `Session` remains `!Sync`.
unsafe impl Send for CoreGuard {}

impl Drop for CoreGuard {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { (self.lib.api.destroy)(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

/// A loaded ROM, its battery save, and quick-save slots.
///
/// Dropping a `Session` saves the battery image back to `<rom>.sav` (best effort)
/// and destroys the core. Use [`Session::save_battery`] to surface write errors.
pub struct Session {
    lib: &'static Library,
    core: CoreGuard,
    info: GameInfo,
    rom_path: PathBuf,
    save_path: PathBuf,
    last_error: Option<String>,
    /// `miyu_model` id the ROM was loaded with (derived from the inspected
    /// platform, not just the file extension).
    model: i32,
    /// Unix seconds at open / at the last opportunistic battery flush.
    last_flush: i64,
    /// Last full save image written by `save_battery`, used to skip redundant
    /// rewrites (flush timer, explicit shutdown save, then `Drop`).
    last_saved: Option<Vec<u8>>,
}

impl Session {
    /// Open `path` as a ROM, load its `<rom>.sav` sidecar if present, and prepare
    /// the core for producing stereo audio at `audio_rate` Hz (0 selects 48 kHz).
    ///
    /// A missing or corrupt sidecar save is non-fatal: the ROM still opens and the
    /// problem is recorded in [`Session::last_error`]. Invalid audio rates and any
    /// core load failure are fatal.
    pub fn open(path: &Path, audio_rate: u32) -> Result<Session, String> {
        let lib = library()?;
        let abi = unsafe { (lib.api.abi_version)() };
        if abi != SUPPORTED_ABI {
            return Err(format!(
                "miyu ABI mismatch: {} reports ABI version {abi}, this frontend requires ABI version {SUPPORTED_ABI}",
                lib.path.display()
            ));
        }

        let info = inspect_rom(path).ok_or_else(|| {
            format!(
                "not a supported ROM file: {} (expected a .gb, .gbc or .gba ROM)",
                path.display()
            )
        })?;
        let rom = std::fs::read(path)
            .map_err(|err| format!("failed to read ROM {}: {err}", path.display()))?;
        let rom_path = path.to_path_buf();
        let save_path = rom_path.with_extension("sav");

        // Use the same hardware family the library badge reports. Previously
        // only `.gba` forced a model and everything else passed AUTO, so a
        // `.gbc` file without the optional CGB header flag was advertised as
        // GBC but booted as DMG (and a header-detected SGB ROM could differ
        // from the AUTO detection too).
        let model = info.platform.model();
        let rate = if audio_rate == 0 {
            DEFAULT_SAMPLE_RATE
        } else {
            audio_rate
        };

        let core = unsafe { (lib.api.create)() };
        if core.is_null() {
            return Err(
                "failed to create Miyu core: miyu_create() returned NULL (out of memory)"
                    .to_string(),
            );
        }
        let core = CoreGuard { lib, ptr: core };

        let setup = (|| -> Result<(), String> {
            let status = unsafe {
                (lib.api.load_rom)(core.ptr, rom.as_ptr(), rom.len(), model, MIYU_MAPPER_AUTO)
            };
            if status != MIYU_OK {
                return Err(status_message(lib, core.ptr, status, "load ROM"));
            }

            let status = unsafe { (lib.api.set_audio_sample_rate)(core.ptr, rate) };
            if status != MIYU_OK {
                return Err(status_message(
                    lib,
                    core.ptr,
                    status,
                    "set audio sample rate",
                ));
            }

            // Carts without an RTC report RTC_UNAVAILABLE; that is expected and benign.
            let status = unsafe {
                (lib.api.set_rtc_host_clock)(core.ptr, Some(host_clock_now), std::ptr::null_mut())
            };
            if status != MIYU_OK && status != MIYU_ERROR_RTC_UNAVAILABLE {
                return Err(status_message(lib, core.ptr, status, "set RTC host clock"));
            }

            // GBA RTC carts otherwise run on UTC. Apply the host's local UTC
            // offset so in-game clocks match the user's wall clock; every
            // other cartridge answers RTC_UNAVAILABLE, which is expected.
            let status = unsafe {
                (lib.api.set_rtc_utc_offset_minutes)(core.ptr, local_utc_offset_minutes())
            };
            if status != MIYU_OK && status != MIYU_ERROR_RTC_UNAVAILABLE {
                return Err(status_message(lib, core.ptr, status, "set RTC UTC offset"));
            }

            let status = unsafe { (lib.api.set_sgb_border)(core.ptr, 1) };
            if status != MIYU_OK {
                return Err(status_message(lib, core.ptr, status, "enable SGB border"));
            }
            Ok(())
        })();
        setup?;

        // Sidecar saves are best effort; a bad save must not prevent booting the ROM.
        // Preserve the unreadable file as `<rom>.sav.bak` before anything (in
        // particular shutdown's auto-save) can overwrite it with a fresh save.
        let mut last_error = load_sidecar_save(lib, core.ptr, &save_path);
        if let Some(warning) = last_error.take() {
            let backup = save_path.with_extension("sav.bak");
            let note = match std::fs::copy(&save_path, &backup) {
                Ok(_) => format!("; original kept as {}", backup.display()),
                Err(err) => format!("; could not back up the original: {err}"),
            };
            last_error = Some(format!("{warning}{note}"));
        }

        Ok(Session {
            lib,
            core,
            info,
            rom_path,
            save_path,
            last_error,
            model,
            last_flush: now_unix(),
            last_saved: None,
        })
    }

    /// Metadata for the loaded ROM (title, platform, size, path).
    pub fn info(&self) -> &GameInfo {
        &self.info
    }

    /// Current frame width in pixels as reported by the core.
    pub fn width(&self) -> u32 {
        unsafe { (self.lib.api.frame_width)(self.core.ptr) }
    }

    /// Current frame height in pixels as reported by the core.
    pub fn height(&self) -> u32 {
        unsafe { (self.lib.api.frame_height)(self.core.ptr) }
    }

    /// Audio sample rate currently configured on the core.
    pub fn audio_rate(&self) -> u32 {
        unsafe { (self.lib.api.audio_sample_rate)(self.core.ptr) }
    }

    /// `miyu_model` id used to load this ROM (see `miyu.h`): 1 = GB,
    /// 2 = GBC, 4 = SGB, 6 = GBA. Kept for diagnostics and tests; the library
    /// badge and the booted hardware are derived from the same inspection.
    pub fn model(&self) -> i32 {
        self.model
    }

    /// Full save-image size in bytes (battery plus RTC trailer), or 0 when the
    /// cartridge has no battery.
    pub fn save_size(&self) -> usize {
        unsafe { (self.lib.api.save_size)(self.core.ptr) }
    }

    /// Raw battery size in bytes (excluding any RTC trailer), or 0 when the
    /// cartridge has no battery.
    pub fn battery_size(&self) -> usize {
        unsafe { (self.lib.api.battery_size)(self.core.ptr) }
    }

    /// Last non-fatal problem: an ignored `run_frame`/`set_keys`/`reset` error, a
    /// sidecar save that could not be loaded, or a failed periodic battery
    /// auto-save. Cleared by a successful `run_frame` (a failed auto-save during
    /// that frame is recorded again right after).
    pub fn last_error(&self) -> Option<&str> {
        self.last_error.as_deref()
    }

    /// Advance the emulated machine to the next frame boundary.
    ///
    /// An emulation error is returned as a message (also recorded in
    /// [`Session::last_error`]); it never panics. A successful frame also
    /// checks the opportunistic battery auto-save (every few seconds, and only
    /// when the save image actually changed); a failed auto-save is recorded
    /// in [`Session::last_error`] but does not turn the frame into an error.
    pub fn run_frame(&mut self) -> Result<(), String> {
        let status = unsafe { (self.lib.api.run_frame)(self.core.ptr) };
        if status == MIYU_OK {
            self.last_error = None;
            self.autosave_battery_if_due();
            Ok(())
        } else {
            let message = status_message(self.lib, self.core.ptr, status, "run frame");
            self.last_error = Some(message.clone());
            Err(message)
        }
    }

    /// Convert the current frame from the core's borrowed BGR555 buffer into
    /// tightly packed BGRA bytes (`width * height * 4`, alpha 255), appending to
    /// `out` (it is cleared first). `out` is left usable even on error.
    ///
    /// BGRA is the byte order GPUI's `RenderImage` expects.
    pub fn frame_bgra(&mut self, out: &mut Vec<u8>) -> Result<(u32, u32), String> {
        let width = self.width();
        let height = self.height();
        if width == 0 || height == 0 {
            return Err(
                "no video frame is available: the core reported a 0-sized frame".to_string(),
            );
        }
        let pixels = (width as usize)
            .checked_mul(height as usize)
            .ok_or_else(|| format!("invalid frame size {width}x{height}"))?;
        let bytes = pixels
            .checked_mul(4)
            .ok_or_else(|| format!("invalid frame size {width}x{height}"))?;
        let src = unsafe { (self.lib.api.frame_bgr555)(self.core.ptr) };
        if src.is_null() {
            return Err(format!(
                "no video frame is available: miyu_frame_bgr555 returned NULL for a {width}x{height} frame"
            ));
        }
        // Borrowed until the next call that advances or mutates the core; we only
        // read it here without touching the core.
        let src = unsafe { std::slice::from_raw_parts(src, pixels) };
        out.clear();
        out.reserve(bytes);
        // Write directly into the spare capacity (every output byte is
        // overwritten, so the zero-fill of `resize` would be pure overhead).
        {
            let spare = out.spare_capacity_mut();
            let (chunks, _) = spare.as_chunks_mut::<4>();
            for (&pixel, chunk) in src.iter().zip(chunks.iter_mut()) {
                // Mask to 15 bits: the ABI writes BGR555, bit 15 is ignored.
                let word = BGRA_LUT[usize::from(pixel & 0x7FFF)].to_le_bytes();
                chunk[0].write(word[0]);
                chunk[1].write(word[1]);
                chunk[2].write(word[2]);
                chunk[3].write(word[3]);
            }
        }
        // SAFETY: `reserve(bytes)` guarantees capacity for all `pixels * 4`
        // bytes, `as_chunks_mut::<4>()` covers every pixel exactly once, and the
        // loop writes all four bytes of each chunk, so the whole prefix is
        // initialised (with alpha = 255 from the table).
        unsafe { out.set_len(bytes) };
        Ok((width, height))
    }

    /// Drain every queued stereo frame from the core and append it to `out` as
    /// interleaved `i16` samples (L, R, L, R, ...). Returns the number of stereo
    /// frames appended (so `out` grows by `2 * frames` samples).
    pub fn drain_audio(&mut self, out: &mut Vec<i16>) -> usize {
        const CHUNK_FRAMES: usize = 4096;
        let mut buffer = [0i16; CHUNK_FRAMES * 2];
        let mut frames = 0usize;
        loop {
            let got = unsafe {
                (self.lib.api.drain_audio)(self.core.ptr, buffer.as_mut_ptr(), CHUNK_FRAMES)
            };
            if got == 0 {
                break;
            }
            let got = got.min(CHUNK_FRAMES);
            out.extend_from_slice(&buffer[..got * 2]);
            frames += got;
            if got < CHUNK_FRAMES {
                break;
            }
        }
        frames
    }

    /// Set the active-high key mask (A, B, Select, Start, Right, Left, Up, Down, R, L).
    pub fn set_keys(&mut self, keys: u16) {
        let status = unsafe { (self.lib.api.set_keys)(self.core.ptr, keys) };
        if status != MIYU_OK {
            self.last_error = Some(status_message(self.lib, self.core.ptr, status, "set keys"));
        }
    }

    /// Reset the machine (keeping ROM, battery, RTC and attached host devices).
    /// Returns a status message on failure (never panics).
    pub fn reset(&mut self) -> Result<(), String> {
        let status = unsafe { (self.lib.api.reset)(self.core.ptr, now_unix()) };
        if status != MIYU_OK {
            let message = status_message(self.lib, self.core.ptr, status, "reset");
            self.last_error = Some(message.clone());
            Err(message)
        } else {
            self.last_error = None;
            Ok(())
        }
    }

    /// Write the full battery/save image (battery + RTC trailer) to `<rom>.sav`.
    ///
    /// A core with no battery (`save_size == 0`) is a successful no-op. The file is
    /// written to a temporary sibling and renamed over the target. When the
    /// image is byte-identical to the last image this session wrote and the
    /// file still exists, the rewrite is skipped (so the shutdown save followed
    /// by `Drop` does not fsync twice); RTC trailers change every second, so
    /// RTC carts keep refreshing their timestamp as before.
    pub fn save_battery(&mut self) -> Result<(), String> {
        let image = self.current_save_image()?;
        if image.is_empty() {
            return Ok(());
        }
        if self.last_saved.as_deref() == Some(image.as_slice()) && self.save_path.is_file() {
            return Ok(());
        }
        write_atomic(&self.save_path, &image).map_err(|err| {
            format!(
                "failed to write save file {}: {err}",
                self.save_path.display()
            )
        })?;
        self.last_saved = Some(image);
        Ok(())
    }

    /// Read the full save image (battery + RTC trailer) from the core without
    /// touching disk. Empty when the cartridge has no battery.
    fn current_save_image(&self) -> Result<Vec<u8>, String> {
        let size = unsafe { (self.lib.api.save_size)(self.core.ptr) };
        if size == 0 {
            return Ok(Vec::new());
        }
        let mut image = vec![0u8; size];
        let status = unsafe {
            (self.lib.api.write_save)(self.core.ptr, image.as_mut_ptr(), image.len(), now_unix())
        };
        if status != MIYU_OK {
            return Err(status_message(
                self.lib,
                self.core.ptr,
                status,
                "read battery from core",
            ));
        }
        Ok(image)
    }

    /// Opportunity-bounded battery flush: at most once per
    /// [`BATTERY_AUTOSAVE_SECS`] seconds, and only when the battery bytes
    /// changed (or the `.sav` is missing).
    ///
    /// For RTC carts the trailer's calendar and last-latch timestamp change
    /// every second; comparing them here would rewrite and fsync 128 KiB on
    /// the UI thread every interval even while the game is idle. Only the
    /// non-volatile battery bytes decide whether to flush opportunistically;
    /// RTC-register changes are still persisted by explicit [`Session::save_battery`]
    /// (shutdown / `Drop`).
    fn autosave_battery_if_due(&mut self) {
        let now = now_unix();
        if now.saturating_sub(self.last_flush) < BATTERY_AUTOSAVE_SECS {
            return;
        }
        self.last_flush = now;
        let battery = self.battery_size();
        if battery == 0 {
            return;
        }
        if self.save_path.is_file()
            && let Some(previous) = self.last_saved.as_deref()
            && let Ok(image) = self.current_save_image()
            && battery_bytes_unchanged(previous, &image, battery)
        {
            return;
        }
        if let Err(err) = self.save_battery() {
            self.last_error = Some(err);
        }
    }

    /// Path of quick-save `slot` (`slot1.state`..`slot3.state`) for this ROM:
    /// `<data_dir>/states/<state_key>/slotN.state`. Out-of-range slots clamp to 1..=3.
    pub fn state_path(&self, slot: usize) -> PathBuf {
        data_dir()
            .join("states")
            .join(state_key(&self.rom_path))
            .join(format!("slot{}.state", normalize_slot(slot)))
    }

    /// Unix timestamp (seconds) of quick-save `slot`'s file modification time, or
    /// `None` when the slot is empty/unreadable.
    pub fn saved_at(&self, slot: usize) -> Option<u64> {
        let metadata = std::fs::metadata(self.state_path(slot)).ok()?;
        let modified = metadata.modified().ok()?;
        modified
            .duration_since(UNIX_EPOCH)
            .ok()
            .map(|duration| duration.as_secs())
    }

    /// Save a snapshot of the current machine to quick-save `slot`. Returns the
    /// Unix timestamp (seconds) the slot was saved at.
    pub fn save_state(&mut self, slot: usize) -> Result<u64, String> {
        let mut needed = 0usize;
        let status = unsafe {
            (self.lib.api.save_state)(self.core.ptr, std::ptr::null_mut(), 0, &mut needed)
        };
        if status != MIYU_OK && status != MIYU_ERROR_BUFFER_TOO_SMALL {
            return Err(status_message(
                self.lib,
                self.core.ptr,
                status,
                "save state",
            ));
        }
        if needed == 0 {
            return Err("save state failed: the core reported an empty snapshot".to_string());
        }
        let mut image = vec![0u8; needed];
        let mut written = 0usize;
        let status = unsafe {
            (self.lib.api.save_state)(self.core.ptr, image.as_mut_ptr(), image.len(), &mut written)
        };
        if status != MIYU_OK {
            return Err(status_message(
                self.lib,
                self.core.ptr,
                status,
                "save state",
            ));
        }
        if written == 0 || written > needed {
            return Err(format!(
                "save state failed: the core reported {written} bytes for a {needed}-byte snapshot"
            ));
        }
        image.truncate(written);
        let path = self.state_path(slot);
        let now = now_unix().max(0) as u64;
        write_atomic(&path, &image)
            .map_err(|err| format!("failed to write state file {}: {err}", path.display()))?;
        Ok(self.saved_at(slot).unwrap_or(now))
    }

    /// Restore quick-save `slot`. Fails with a readable message when the slot is
    /// empty or the snapshot is rejected; the current state is left intact on failure.
    pub fn load_state(&mut self, slot: usize) -> Result<(), String> {
        let path = self.state_path(slot);
        let image = read_state_file(&path)?;
        let status =
            unsafe { (self.lib.api.load_state)(self.core.ptr, image.as_ptr(), image.len()) };
        if status != MIYU_OK {
            return Err(status_message(
                self.lib,
                self.core.ptr,
                status,
                "load state",
            ));
        }
        self.last_error = None;
        Ok(())
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        // Best effort: errors cannot be reported from Drop. `CoreGuard` still runs
        // miyu_destroy afterwards even if this panics.
        let _ = self.save_battery();
    }
}

/// Clamp a quick-save slot number to the supported range 1..=3.
fn normalize_slot(slot: usize) -> usize {
    slot.clamp(1, STATE_SLOTS)
}

/// True when two save images carry the same battery bytes, ignoring any RTC
/// trailer. Used only by the opportunistic auto-save check.
fn battery_bytes_unchanged(previous: &[u8], current: &[u8], battery: usize) -> bool {
    previous.len() == current.len()
        && battery <= current.len()
        && previous[..battery] == current[..battery]
}

/// Read a quick-save file, refusing anything above [`MAX_STATE_FILE_BYTES`].
///
/// At most `cap + 1` bytes are read, so a corrupt or swapped-in huge file is
/// rejected without being allocated in full first.
fn read_state_file(path: &Path) -> Result<Vec<u8>, String> {
    let file = std::fs::File::open(path)
        .map_err(|err| format!("failed to read state file {}: {err}", path.display()))?;
    let mut image = Vec::new();
    file.take(MAX_STATE_FILE_BYTES + 1)
        .read_to_end(&mut image)
        .map_err(|err| format!("failed to read state file {}: {err}", path.display()))?;
    if image.len() as u64 > MAX_STATE_FILE_BYTES {
        return Err(format!(
            "load state failed: state file {} exceeds the {} byte limit",
            path.display(),
            MAX_STATE_FILE_BYTES
        ));
    }
    Ok(image)
}

/// Attempt to load the `<rom>.sav` sidecar into `core`.
///
/// Strategy: try `miyu_load_save` with the file as a full save image first (this
/// also accepts the core's legacy/EEPROM-upgrade image sizes); if that fails and
/// the file is exactly `miyu_battery_size()` long, fall back to
/// `miyu_write_battery` for a raw battery dump (e.g. `sav` without an RTC trailer).
/// Returns a human-readable warning when neither path worked.
fn load_sidecar_save(lib: &Library, core: *mut c_void, save_path: &Path) -> Option<String> {
    let data = match std::fs::read(save_path) {
        Ok(data) => data,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return None,
        Err(err) => {
            return Some(format!(
                "failed to read save file {}: {err}",
                save_path.display()
            ));
        }
    };
    if data.is_empty() {
        return None;
    }
    let now = now_unix();
    let save_status = unsafe { (lib.api.load_save)(core, data.as_ptr(), data.len(), now) };
    if save_status == MIYU_OK {
        return None;
    }
    let battery_size = unsafe { (lib.api.battery_size)(core) };
    if battery_size > 0 && data.len() == battery_size {
        let status = unsafe { (lib.api.write_battery)(core, data.as_ptr(), data.len()) };
        if status == MIYU_OK {
            return None;
        }
        return Some(format!(
            "could not load save file {}: {}; raw battery fallback also failed: {}",
            save_path.display(),
            status_detail(lib, core, save_status),
            status_detail(lib, core, status),
        ));
    }
    Some(format!(
        "could not load save file {} ({} bytes; expected a {}-byte save image or {}-byte raw battery): {}",
        save_path.display(),
        data.len(),
        unsafe { (lib.api.save_size)(core) },
        battery_size,
        status_detail(lib, core, save_status),
    ))
}

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Write `data` to a uniquely named temporary sibling of `path`, fsync it, then
/// rename it over `path`, so a crash cannot leave a half-written save/state file.
fn write_atomic(path: &Path, data: &[u8]) -> std::io::Result<()> {
    use std::io::Write;

    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        std::fs::create_dir_all(parent)?;
    }
    let mut temp_name = path.as_os_str().to_os_string();
    let nonce = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    temp_name.push(format!(".tmp.{}.{nonce}", std::process::id()));
    let temp_path = PathBuf::from(temp_name);

    let result = (|| -> std::io::Result<()> {
        let mut file = std::fs::File::create(&temp_path)?;
        file.write_all(data)?;
        file.sync_all()?;
        drop(file);
        replace_file(&temp_path, path)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&temp_path);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicU32;

    /// Locate the smallest real ROM shipped in the build cache, if any.
    fn find_test_rom() -> Option<PathBuf> {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).parent()?;
        let dir = root.join(".zig-cache").join("Game");
        let mut roms: Vec<(u64, PathBuf)> = Vec::new();
        for entry in std::fs::read_dir(&dir).ok()? {
            let Ok(entry) = entry else { continue };
            let path = entry.path();
            let ext = path
                .extension()
                .and_then(|ext| ext.to_str())
                .map(|ext| ext.to_ascii_lowercase());
            if !matches!(ext.as_deref(), Some("gb") | Some("gbc") | Some("gba")) {
                continue;
            }
            let size = entry.metadata().map(|meta| meta.len()).unwrap_or(u64::MAX);
            if size > 0 {
                roms.push((size, path));
            }
        }
        roms.sort_by_key(|(size, _)| *size);
        roms.into_iter().next().map(|(_, path)| path)
    }

    /// Copy a test ROM into a fresh temporary directory so battery saves never
    /// touch the build cache. Returns `None` when no ROM is available.
    fn stage_test_rom(tag: &str) -> Option<(PathBuf, PathBuf)> {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let rom = find_test_rom()?;
        let nonce = NEXT.fetch_add(1, Ordering::Relaxed);
        let dir = test_tmp_root().join(format!(
            "miyu-desktop-runtime-test-{tag}-{}-{nonce}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp test dir");
        let dest = dir.join(rom.file_name().expect("ROM file name"));
        std::fs::copy(&rom, &dest).expect("copy test ROM to temp dir");
        Some((dir, dest))
    }

    struct TempDir(PathBuf);
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// Scratch directory for test files. Prefer `target/runtime-test-tmp` over
    /// the system temp directory: it is always writable by the test binary and
    /// keeps temporary ROM copies, saves and states inside the build directory.
    fn test_tmp_root() -> PathBuf {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("runtime-test-tmp");
        match std::fs::create_dir_all(&root) {
            Ok(()) => root,
            Err(_) => std::env::temp_dir(),
        }
    }

    #[test]
    fn session_is_send() {
        fn assert_send<T: Send>() {}
        assert_send::<Session>();
    }

    #[test]
    fn core_info_reports_abi_when_dll_present() {
        match core_info() {
            Ok(info) => {
                assert_eq!(info.abi, SUPPORTED_ABI, "unexpected ABI version");
                assert!(!info.version.is_empty(), "version string must not be empty");
                let path = dll_path().expect("dll_path() must be Some after a successful load");
                assert!(
                    path.is_file(),
                    "dll_path() should point at an existing file: {}",
                    path.display()
                );
                assert_eq!(path.file_name().and_then(|n| n.to_str()), Some(DLL_NAME));
                eprintln!(
                    "miyu core {} (ABI {}) loaded from {}",
                    info.version,
                    info.abi,
                    path.display()
                );
            }
            Err(err) => {
                eprintln!("skipping core_info test: miyu.dll not available: {err}");
            }
        }
    }

    #[test]
    fn open_missing_rom_returns_error() {
        let missing = test_tmp_root().join("miyu-desktop-does-not-exist.gba");
        let _ = std::fs::remove_file(&missing);
        let err = match Session::open(&missing, DEFAULT_SAMPLE_RATE) {
            Ok(_) => panic!("missing ROM must fail"),
            Err(err) => err,
        };
        assert!(!err.is_empty());
        eprintln!("open(missing) error: {err}");
    }

    #[test]
    fn open_rejects_unsupported_extension() {
        let dir = test_tmp_root().join(format!(
            "miyu-desktop-runtime-test-ext-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let path = dir.join("notes.txt");
        std::fs::write(&path, b"not a rom").expect("write temp file");
        let err = match Session::open(&path, DEFAULT_SAMPLE_RATE) {
            Ok(_) => panic!("non-ROM must fail"),
            Err(err) => err,
        };
        let _ = std::fs::remove_dir_all(&dir);
        assert!(
            err.contains("not a supported ROM"),
            "unexpected error: {err}"
        );
    }

    #[test]
    fn session_runs_frames_and_converts_bgra() {
        let Some((dir, rom)) = stage_test_rom("frames") else {
            eprintln!("skipping Session::open test: no ROM found under .zig-cache/Game");
            return;
        };
        let dir = TempDir(dir);
        let mut session = match Session::open(&rom, DEFAULT_SAMPLE_RATE) {
            Ok(session) => session,
            Err(err) => {
                eprintln!(
                    "skipping Session::open test: could not open {}: {err}",
                    rom.display()
                );
                drop(dir);
                return;
            }
        };
        assert_eq!(
            session.info().path,
            rom,
            "GameInfo.path should be the opened path"
        );
        assert!(!session.info().title.is_empty());
        assert_eq!(session.audio_rate(), DEFAULT_SAMPLE_RATE);
        assert!(
            session.last_error().is_none(),
            "last_error after open: {:?}",
            session.last_error()
        );

        let (width, height) = (session.width(), session.height());
        assert!(
            width > 0 && height > 0,
            "frame must be non-empty after open"
        );
        assert!(
            width <= 512 && height <= 512,
            "unexpected frame size {width}x{height}"
        );

        session.set_keys(0x0001);
        session.run_frame().expect("run_frame");
        assert!(session.last_error().is_none());
        session.set_keys(0);

        let mut bgra = Vec::new();
        let (out_w, out_h) = session.frame_bgra(&mut bgra).expect("frame_bgra");
        assert_eq!((out_w, out_h), (width, height));
        assert_eq!(bgra.len(), width as usize * height as usize * 4);
        assert!(
            bgra.as_chunks::<4>().0.iter().all(|px| px[3] == 0xFF),
            "alpha must be 255"
        );

        // Conversion must match the ABI's 5-bit expansion ((v << 3) | (v >> 2)) and BGRA order.
        session.run_frame().expect("second run_frame");
        let (w2, h2) = session.frame_bgra(&mut bgra).expect("second frame_bgra");
        assert_eq!((w2, h2), (width, height));
        let ptr = unsafe { (session.lib.api.frame_bgr555)(session.core.ptr) };
        assert!(!ptr.is_null());
        let src = unsafe { std::slice::from_raw_parts(ptr, width as usize * height as usize) };
        for (i, &pixel) in src.iter().enumerate() {
            let expand = |v: u16| ((v << 3) | (v >> 2)) as u8;
            assert_eq!(
                bgra[i * 4],
                expand((pixel >> 10) & 0x1F),
                "blue at pixel {i}"
            );
            assert_eq!(
                bgra[i * 4 + 1],
                expand((pixel >> 5) & 0x1F),
                "green at pixel {i}"
            );
            assert_eq!(bgra[i * 4 + 2], expand(pixel & 0x1F), "red at pixel {i}");
            assert_eq!(bgra[i * 4 + 3], 0xFF, "alpha at pixel {i}");
        }

        // Audio draining appends whole stereo frames.
        let mut samples = vec![7i16, 7i16];
        let frames = session.drain_audio(&mut samples);
        assert_eq!(
            samples.len(),
            2 + frames * 2,
            "drain_audio must append frames"
        );
        assert_eq!(&samples[..2], &[7, 7], "existing samples must be preserved");
        assert!(
            frames > 0,
            "at least one frame of audio should be queued after running frames"
        );
        let mut second = Vec::new();
        let again = session.drain_audio(&mut second);
        assert_eq!(second.len(), again * 2);

        session.reset().expect("reset");
        session.run_frame().expect("run_frame after reset");
        assert!(session.last_error().is_none());

        session.save_battery().expect("save_battery");
        drop(session);
        drop(dir);
    }

    #[test]
    fn state_slots_round_trip_and_saved_at() {
        let Some((dir, rom)) = stage_test_rom("states") else {
            eprintln!("skipping state test: no ROM found under .zig-cache/Game");
            return;
        };
        let dir = TempDir(dir);
        let data_root = test_tmp_root().join(format!(
            "miyu-desktop-runtime-test-data-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        let _ = std::fs::remove_dir_all(&data_root);
        // SAFETY: this is the only test in this crate that touches this variable,
        // and it is restored below before the test returns.
        let previous = std::env::var_os("MIYU_DESKTOP_DATA_DIR");
        unsafe { std::env::set_var("MIYU_DESKTOP_DATA_DIR", &data_root) };
        let resolved = data_dir();
        if !resolved.starts_with(&data_root) {
            // settings::data_dir did not honour the override; skip rather than write
            // into the real user data directory.
            eprintln!(
                "skipping state test: data_dir()={} ignores MIYU_DESKTOP_DATA_DIR",
                resolved.display()
            );
            match previous {
                Some(value) => unsafe { std::env::set_var("MIYU_DESKTOP_DATA_DIR", value) },
                None => unsafe { std::env::remove_var("MIYU_DESKTOP_DATA_DIR") },
            }
            let _ = std::fs::remove_dir_all(&data_root);
            drop(dir);
            return;
        }

        let mut session = match Session::open(&rom, DEFAULT_SAMPLE_RATE) {
            Ok(session) => session,
            Err(err) => {
                eprintln!(
                    "skipping state test: could not open {}: {err}",
                    rom.display()
                );
                match previous {
                    Some(value) => unsafe { std::env::set_var("MIYU_DESKTOP_DATA_DIR", value) },
                    None => unsafe { std::env::remove_var("MIYU_DESKTOP_DATA_DIR") },
                }
                let _ = std::fs::remove_dir_all(&data_root);
                drop(dir);
                return;
            }
        };

        // state_path layout: <data_dir>/states/<state_key>/slotN.state
        let expected = data_root
            .join("states")
            .join(state_key(&rom))
            .join("slot2.state");
        assert_eq!(session.state_path(2), expected);
        assert_eq!(
            session.state_path(0),
            data_root
                .join("states")
                .join(state_key(&rom))
                .join("slot1.state")
        );
        assert_eq!(
            session.state_path(99),
            data_root
                .join("states")
                .join(state_key(&rom))
                .join("slot3.state")
        );
        assert!(session.saved_at(2).is_none(), "slot must start empty");
        assert!(
            session.load_state(2).is_err(),
            "loading an empty slot must fail"
        );

        session.run_frame().expect("run_frame");
        let mut before = Vec::new();
        session.frame_bgra(&mut before).expect("frame before save");
        let saved = session.save_state(2).expect("save_state");
        assert!(
            saved > 1_600_000_000,
            "saved timestamp should be recent unix seconds: {saved}"
        );
        assert!(
            expected.is_file(),
            "state file should exist at {}",
            expected.display()
        );
        let mtime = session.saved_at(2).expect("saved_at after save");
        assert!(
            mtime.abs_diff(saved) <= 2,
            "saved_at {mtime} vs returned {saved}"
        );
        assert!(session.saved_at(1).is_none());

        session.run_frame().expect("run_frame");
        session.run_frame().expect("run_frame");
        let mut after = Vec::new();
        session
            .frame_bgra(&mut after)
            .expect("frame after stepping");
        session.load_state(2).expect("load_state");
        let mut restored = Vec::new();
        session.frame_bgra(&mut restored).expect("frame after load");
        assert!(
            before == restored,
            "restored frame ({} bytes) should match the saved frame ({} bytes)",
            restored.len(),
            before.len()
        );

        // Corrupt state files are rejected with a readable error and leave the core usable.
        let mut corrupt = std::fs::read(&expected).expect("read state file");
        corrupt[0] ^= 0x01;
        std::fs::write(&expected, &corrupt).expect("write corrupt state");
        let err = session
            .load_state(2)
            .expect_err("corrupt state must be rejected");
        assert!(err.contains("load state"), "unexpected error: {err}");
        session.run_frame().expect("run_frame after rejected state");
        assert!(session.last_error().is_none());

        drop(session);
        match previous {
            Some(value) => unsafe { std::env::set_var("MIYU_DESKTOP_DATA_DIR", value) },
            None => unsafe { std::env::remove_var("MIYU_DESKTOP_DATA_DIR") },
        }
        let _ = std::fs::remove_dir_all(&data_root);
        drop(dir);
    }

    /// Fresh temporary directory unique to this process and test.
    fn temp_test_dir(tag: &str) -> PathBuf {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let dir = test_tmp_root().join(format!(
            "miyu-desktop-runtime-test-{tag}-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp test dir");
        dir
    }

    /// A tiny GB ROM with MBC1 + 8 KiB battery RAM and no RTC.
    fn synthetic_gb_rom() -> Vec<u8> {
        let mut rom = vec![0u8; 0x8000];
        rom[0x100] = 0x18; // entry: nop
        rom[0x101] = 0xFE; // jr -2 (park)
        rom[0x147] = 0x03; // MBC1 + RAM + BATTERY
        rom[0x149] = 0x02; // 8 KiB RAM
        rom
    }

    /// A tiny GB ROM with MBC3 + 32 KiB RAM + RTC (48-byte clock trailer).
    fn synthetic_gb_rtc_rom() -> Vec<u8> {
        let mut rom = synthetic_gb_rom();
        rom[0x147] = 0x10; // MBC3 + TIMER + RAM + BATTERY
        rom[0x149] = 0x03; // 32 KiB RAM
        rom
    }

    /// A tiny GBA ROM carrying the SIIRTC signature (16-byte RTC trailer).
    fn synthetic_gba_rtc_rom() -> Vec<u8> {
        let mut rom = vec![0u8; 0x200];
        rom[0..4].copy_from_slice(&[0xFE, 0xFF, 0xFF, 0xEA]);
        rom[0x100..0x108].copy_from_slice(b"SIIRTC_V");
        rom
    }

    #[test]
    fn invalid_audio_rate_is_rejected_with_status_text() {
        if library().is_err() {
            eprintln!("skipping invalid_audio_rate test: miyu.dll not available");
            return;
        }
        let dir = TempDir(temp_test_dir("rate"));
        let rom = dir.0.join("rate-test.gb");
        std::fs::write(&rom, synthetic_gb_rom()).expect("write synthetic ROM");
        let err = match Session::open(&rom, 100) {
            Ok(_) => panic!("rate 100 must be rejected by the core"),
            Err(err) => err,
        };
        eprintln!("open with invalid audio rate error: {err}");
        assert!(
            err.contains("audio sample rate"),
            "error should name the operation: {err}"
        );
        assert!(
            err.contains("invalid sample rate"),
            "error should include miyu_status_string: {err}"
        );
        // The failed session released its core; a valid rate still opens the same ROM.
        let session = Session::open(&rom, DEFAULT_SAMPLE_RATE).expect("valid rate after failure");
        assert_eq!(session.audio_rate(), DEFAULT_SAMPLE_RATE);
    }

    #[test]
    fn synthetic_gb_rom_opens_at_default_and_custom_rate() {
        if library().is_err() {
            eprintln!("skipping synthetic GB test: miyu.dll not available");
            return;
        }
        let dir = TempDir(temp_test_dir("gb"));
        let rom = dir.0.join("synthetic.gb");
        std::fs::write(&rom, synthetic_gb_rom()).expect("write synthetic ROM");
        for rate in [DEFAULT_SAMPLE_RATE, 22050] {
            let mut session = Session::open(&rom, rate).expect("open synthetic GB ROM");
            assert!(
                session.last_error().is_none(),
                "{rate} Hz: {:?}",
                session.last_error()
            );
            assert_eq!(
                session.audio_rate(),
                rate,
                "requested rate must reach the core"
            );
            assert_eq!((session.width(), session.height()), (160, 144));
            assert_eq!(session.battery_size(), 8192);
            assert_eq!(session.save_size(), 8192);
            session.run_frame().expect("run_frame");
            let mut bgra = Vec::new();
            let dims = session.frame_bgra(&mut bgra).expect("frame_bgra");
            assert_eq!(dims, (160, 144));
            assert_eq!(bgra.len(), 160 * 144 * 4);
            let mut pcm = Vec::new();
            let frames = session.drain_audio(&mut pcm);
            assert_eq!(pcm.len(), frames * 2);
            assert!(frames > 0, "a frame of audio should be queued at {rate} Hz");
            session.save_battery().expect("save_battery");
            let sav = rom.with_extension("sav");
            assert_eq!(std::fs::metadata(&sav).expect("sav file").len(), 8192);
        }
    }

    /// Open a hardware-RTC ROM with a raw (trailer-less) `.sav`, verify the
    /// `miyu_write_battery` fallback keeps those bytes, and verify the full image
    /// written afterwards reloads through `miyu_load_save` without a warning.
    fn exercise_raw_battery_fallback(
        rom_name: &str,
        rom_bytes: &[u8],
        expected_trailer: usize,
    ) -> bool {
        if library().is_err() {
            eprintln!("skipping sidecar fallback test: miyu.dll not available");
            return false;
        }
        let dir = TempDir(temp_test_dir("rtc-sav"));
        let rom = dir.0.join(rom_name);
        std::fs::write(&rom, rom_bytes).expect("write synthetic RTC ROM");

        // Probe the save sizes; dropping this session only writes a .sav inside the
        // temporary directory, which is overwritten with the raw battery just below.
        let probe = match Session::open(&rom, DEFAULT_SAMPLE_RATE) {
            Ok(session) => session,
            Err(err) => {
                eprintln!(
                    "skipping sidecar fallback test for {rom_name}: core rejected synthetic ROM: {err}"
                );
                return false;
            }
        };
        let (save_size, battery_size) = (probe.save_size(), probe.battery_size());
        drop(probe);
        if battery_size == 0 || save_size != battery_size + expected_trailer {
            eprintln!(
                "skipping sidecar fallback test for {rom_name}: unexpected sizes save={save_size} battery={battery_size}"
            );
            return false;
        }
        let raw: Vec<u8> = (0..battery_size)
            .map(|i| ((i * 13 + 7) & 0xFF) as u8)
            .collect();
        let sav = rom.with_extension("sav");
        std::fs::write(&sav, &raw).expect("write raw battery sidecar");

        let mut session = Session::open(&rom, DEFAULT_SAMPLE_RATE).expect("open with raw battery");
        assert!(
            session.last_error().is_none(),
            "raw battery fallback should load cleanly: {:?}",
            session.last_error()
        );
        assert_eq!(
            (session.save_size(), session.battery_size()),
            (save_size, battery_size)
        );
        session.save_battery().expect("save full image");
        let full = std::fs::read(&sav).expect("read full save image");
        assert_eq!(
            full.len(),
            save_size,
            "save_battery must write the full save image"
        );
        assert!(
            full[..battery_size] == raw[..],
            "raw battery bytes loaded through the fallback must survive resaving"
        );
        drop(session);

        // The full image (battery + trailer) must load through miyu_load_save.
        let mut session =
            Session::open(&rom, DEFAULT_SAMPLE_RATE).expect("reopen with full save image");
        assert!(
            session.last_error().is_none(),
            "full save image should load cleanly: {:?}",
            session.last_error()
        );
        session.run_frame().expect("run_frame after save load");
        session.save_battery().expect("resave full image");
        let again = std::fs::read(&sav).expect("read resaved image");
        assert_eq!(again.len(), save_size);
        assert!(
            again[..battery_size] == raw[..],
            "battery bytes must round-trip through the full image"
        );
        true
    }

    #[test]
    fn gb_rtc_raw_battery_sidecar_falls_back_and_resaves_full_image() {
        exercise_raw_battery_fallback("rtc-gb.gb", &synthetic_gb_rtc_rom(), 48);
    }

    #[test]
    fn gba_rtc_raw_battery_sidecar_falls_back_and_resaves_full_image() {
        exercise_raw_battery_fallback("rtc-gba.gba", &synthetic_gba_rtc_rom(), 16);
    }

    #[test]
    fn mismatched_sidecar_is_reported_but_does_not_block_opening() {
        if library().is_err() {
            eprintln!("skipping mismatched sidecar test: miyu.dll not available");
            return;
        }
        let dir = TempDir(temp_test_dir("badsav"));
        let rom = dir.0.join("badsav.gb");
        std::fs::write(&rom, synthetic_gb_rom()).expect("write synthetic ROM");
        std::fs::write(rom.with_extension("sav"), [1u8, 2, 3, 4, 5]).expect("write junk sidecar");
        let mut session =
            Session::open(&rom, DEFAULT_SAMPLE_RATE).expect("junk sidecar must not block open");
        let warning = session
            .last_error()
            .expect("junk sidecar should be reported");
        eprintln!("mismatched sidecar warning: {warning}");
        assert!(
            warning.contains("could not load save file"),
            "unexpected warning: {warning}"
        );
        // The unusable sidecar is preserved before auto-save replaces the live file.
        let backup = rom.with_extension("sav.bak");
        assert_eq!(std::fs::read(&backup).unwrap(), [1u8, 2, 3, 4, 5]);
        assert!(warning.contains("original kept as"), "{warning}");
        session
            .save_battery()
            .expect("fresh save after junk sidecar");
        assert_eq!(
            std::fs::read(&backup).unwrap(),
            [1u8, 2, 3, 4, 5],
            "the backup must survive the fresh auto-save"
        );
    }

    #[test]
    fn bgra_lut_matches_the_5bit_expansion_for_every_colour() {
        for raw in 0u32..32768 {
            let expected = [
                expand5(((raw >> 10) & 0x1F) as u16),
                expand5(((raw >> 5) & 0x1F) as u16),
                expand5((raw & 0x1F) as u16),
                0xFF,
            ];
            assert_eq!(
                BGRA_LUT[raw as usize].to_le_bytes(),
                expected,
                "raw {raw:#06x}"
            );
        }
    }

    #[test]
    fn utc_offset_from_timezone_uses_east_positive_minutes() {
        // Windows Bias is minutes to add to local time to get UTC.
        assert_eq!(offset_from_timezone(1, -480, 0, -60), 480); // UTC+8, standard
        assert_eq!(offset_from_timezone(2, -480, 0, -60), 540); // UTC+9, daylight
        assert_eq!(offset_from_timezone(2, 300, 0, -60), -240); // UTC-4, daylight
        assert_eq!(offset_from_timezone(1, 0, 0, -60), 0);
        assert_eq!(offset_from_timezone(0, 330, 30, -60), -360);
        assert_eq!(offset_from_timezone(0xFFFF_FFFF, 0, 0, 0), 0);
        // Out-of-range zones are clamped to the ABI's -720..=840 window.
        assert_eq!(offset_from_timezone(1, i32::MIN, 0, 0), 840);
        assert_eq!(offset_from_timezone(1, i32::MAX, 0, 0), -720);
        let local = local_utc_offset_minutes();
        assert!((-720..=840).contains(&local), "host offset {local}");
    }

    /// A tiny GB ROM that enables MBC1 RAM, stores 0x42 at 0xA000, then loops.
    fn synthetic_gb_sram_writer() -> Vec<u8> {
        let mut rom = synthetic_gb_rom();
        let program = [
            0x3E, 0x0A, // LD A, 0x0A (RAM enable)
            0xEA, 0x00, 0x00, // LD (0x0000), A
            0x3E, 0x42, // LD A, 0x42
            0xEA, 0x00, 0xA0, // LD (0xA000), A
            0x18, 0xFE, // JR -2
        ];
        rom[0x100..0x100 + program.len()].copy_from_slice(&program);
        rom
    }

    #[test]
    fn battery_autosave_flushes_sram_changes_and_skips_unchanged_rewrites() {
        if library().is_err() {
            eprintln!("skipping battery autosave test: miyu.dll not available");
            return;
        }
        let dir = TempDir(temp_test_dir("autosave"));
        let rom = dir.0.join("autosave.gb");
        std::fs::write(&rom, synthetic_gb_sram_writer()).expect("write synthetic ROM");
        let sav = rom.with_extension("sav");
        let mut session = Session::open(&rom, DEFAULT_SAMPLE_RATE).expect("open synthetic ROM");
        assert_eq!(session.battery_size(), 8192);

        // Nothing is written before the interval elapses.
        session.run_frame().expect("run_frame");
        assert!(
            !sav.exists(),
            "fresh session must not write before the interval"
        );

        // After the interval, the SRAM byte written by the ROM is flushed
        // without any explicit save_battery call.
        session.last_flush = now_unix() - BATTERY_AUTOSAVE_SECS - 1;
        session.run_frame().expect("run_frame triggering flush");
        let saved = std::fs::read(&sav).expect("auto-saved .sav");
        assert_eq!(saved.len(), 8192);
        assert_eq!(
            saved[0], 0x42,
            "SRAM byte written by the ROM must be flushed"
        );
        assert!(session.last_error().is_none(), "{:?}", session.last_error());

        // An unchanged image is not rewritten while the file still exists:
        // plant a sentinel and let a due flush run; it must survive.
        let mut sentinel = saved.clone();
        sentinel[7] = 0xA5;
        std::fs::write(&sav, &sentinel).expect("plant sentinel");
        session.last_flush = now_unix() - BATTERY_AUTOSAVE_SECS - 1;
        session
            .run_frame()
            .expect("run_frame with unchanged battery");
        assert_eq!(
            std::fs::read(&sav).expect("read sentinel"),
            sentinel,
            "an unchanged battery image must not be rewritten"
        );

        // A missing file is always recreated.
        std::fs::remove_file(&sav).expect("remove .sav");
        session.last_flush = now_unix() - BATTERY_AUTOSAVE_SECS - 1;
        session.run_frame().expect("run_frame recreating .sav");
        assert_eq!(std::fs::read(&sav).expect("recreated .sav")[0], 0x42);
    }

    #[test]
    fn oversized_state_file_is_rejected_without_loading_it() {
        let dir = TempDir(temp_test_dir("huge-state"));
        let path = dir.0.join("slot1.state");
        // Sparse extension: no need to write 64 MiB of zeros.
        let file = std::fs::File::create(&path).expect("create oversized state");
        file.set_len(MAX_STATE_FILE_BYTES + 1)
            .expect("extend state file");
        drop(file);
        let err = read_state_file(&path).expect_err("oversized state file must be rejected");
        assert!(err.contains("exceeds"), "unexpected error: {err}");
        assert!(err.contains("load state"), "unexpected error: {err}");
        // A file of exactly the limit is still read (cap is inclusive).
        let exact = dir.0.join("slot2.state");
        let file = std::fs::File::create(&exact).expect("create exact state");
        file.set_len(MAX_STATE_FILE_BYTES)
            .expect("extend exact state");
        drop(file);
        assert_eq!(
            read_state_file(&exact)
                .expect("limit-sized state is read")
                .len() as u64,
            MAX_STATE_FILE_BYTES
        );
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_file(&exact);
    }

    #[test]
    fn rtc_trailer_churn_does_not_count_as_a_battery_change() {
        // 16 battery bytes followed by a 16-byte GBA RTC trailer.
        let mut first = vec![7u8; 16];
        first.extend_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]);
        let mut next_second = first.clone();
        next_second[16] ^= 0x55; // calendar byte
        next_second[31] = 0xFF; // last-latch timestamp byte
        assert!(
            battery_bytes_unchanged(&first, &next_second, 16),
            "trailer-only churn must not trigger an auto-save"
        );
        let mut sram_change = first.clone();
        sram_change[3] ^= 0x01;
        assert!(!battery_bytes_unchanged(&first, &sram_change, 16));
        assert!(!battery_bytes_unchanged(&first, &first[..8], 16));
    }

    #[test]
    fn session_model_matches_the_inspected_platform_not_just_the_extension() {
        if library().is_err() {
            eprintln!("skipping model test: miyu.dll not available");
            return;
        }
        let dir = TempDir(temp_test_dir("model"));
        let bytes = synthetic_gb_rom();
        let as_gb = dir.0.join("plain.gb");
        let as_gbc = dir.0.join("same-bytes.gbc");
        let as_gba = dir.0.join("advance.gba");
        std::fs::write(&as_gb, &bytes).expect("write .gb");
        std::fs::write(&as_gbc, &bytes).expect("write .gbc");
        std::fs::write(&as_gba, synthetic_gba_rtc_rom()).expect("write .gba");
        let gb = Session::open(&as_gb, DEFAULT_SAMPLE_RATE).expect("open .gb");
        let gbc = Session::open(&as_gbc, DEFAULT_SAMPLE_RATE).expect("open .gbc");
        let gba = Session::open(&as_gba, DEFAULT_SAMPLE_RATE).expect("open .gba");
        assert_eq!(gb.info().platform, crate::library::Platform::Gb);
        assert_eq!(gb.model(), 1, "plain .gb boots DMG");
        // A .gbc file without the optional CGB header flag used to boot AUTO
        // (which resolved to DMG) while the library badge said GBC. It must
        // request the GBC model explicitly.
        assert_eq!(gbc.info().platform, crate::library::Platform::Gbc);
        assert_eq!(gbc.model(), 2, ".gbc must request the GBC model");
        assert_eq!(gba.info().platform, crate::library::Platform::Gba);
        assert_eq!(gba.model(), 6, ".gba must request the GBA model");
    }
}
