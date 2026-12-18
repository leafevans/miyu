# Miyu Desktop

A native desktop frontend for Miyu, built with [GPUI 0.3](https://gpui.rs) (the standalone Rust UI framework from the Zed team). It talks to the emulator only through the versioned [C ABI](../include/miyu.h); no Zig code is linked into the app.

The interface is deliberately calm and Codex-inspired: near-black neutral surfaces, thin 1px borders, one soft mint accent, bundled HarmonyOS Sans SC / Maple Mono NF CN typography and a narrow navigation sidebar. A light theme mirrors the same layout. The UI ships ten languages (English, 简体中文, 繁體中文, 日本語, Español, Français, Deutsch, Italiano, Português, Русский) and follows the Windows display language by default.

![Miyu Desktop home](docs/screenshots/home-dark.png)

## Status

- **Platform:** Windows 10/11 (x86_64) only. The DLL loader and audio backend use Win32 directly; Linux and macOS are not supported.
- **Built and verified with:** Zig 0.17.1 (`miyu.dll` ReleaseFast build), Rust 1.100.1, GPUI 0.3.0 / gpui_platform 0.3.0, Windows 11 at 125% DPI.
- **Validated:** live GBA and GBC gameplay at 59–60 fps, keyboard input/remapping, pause and fast-forward (with audio following the 2×/3×/4×/6× speed), three save slots, PNG screenshots, file browser, library scanning, dark/light themes, language switching and settings persistence. `cargo test --lib` passes 63/63 unit tests.
- **Typography (bundled):** HarmonyOS Sans SC for UI text and Maple Mono NF CN for monospace labels/counters/keycaps. The three font files are embedded in the executable and registered at startup via GPUI's `add_fonts`, so no system font installation is required. Details, provenance and licences: [`assets/fonts/README.md`](assets/fonts/README.md) and [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md). The in-app notice is under Settings → About → Fonts.
- **Languages:** English, 简体中文, 繁體中文, 日本語, Español, Français, Deutsch, Italiano, Português and Русский. The stored preference defaults to **System** (the Windows display language), and any language can be selected from the dropdown list in Settings → Appearance → Language. See [Languages](#languages).
- **Not yet:** gamepads, BIOS picker, rewind, cheats/debugger UI, packaging/installer, macOS/Linux support, additional UI languages. The app is not built by `zig build`; it is a separate Cargo crate.

## Run it

From the repository root:

```sh
zig build -Doptimize=ReleaseFast        # produces zig-out/bin/miyu.dll
cd desktop
cargo run --release
```

The app looks for `miyu.dll` in this order: `MIYU_DLL` environment variable → the executable's folder → the repository's `zig-out/bin/` (the default for `cargo run` from this checkout) → `zig-out/bin/` under the current directory. For a standalone copy, put `miyu.dll` next to `miyu-desktop.exe` or set `MIYU_DLL`.

You can open a game directly and seed the library at the same time:

```sh
cargo run --release -- "C:\path\to\Pokemon.gba" --library "C:\path\to\roms"
```

`miyu-desktop --help` lists the small developer CLI:

| Flag | Effect |
| --- | --- |
| `[ROM]` or `--rom PATH` | Load this ROM at startup. |
| `--library DIR` | Add a ROM folder to the library and rescan (repeatable). |
| `--page play\|library\|settings` | Open a page directly. |
| `--theme dark\|light` | Start in a specific theme and persist it. |

## What is in the app

![Player](docs/screenshots/player-gba.png)

- **Play** — the game-first stage with nearest-neighbour scaling (pixel-perfect by default, or fill the stage), live session stats (FPS, frame ms, frames, speed), save-state slots with timestamps, current controls and a quick pause/reset/FF toolbar. Fast-forward runs at the selected 2×/3×/4×/6× speed and the audio thread resamples music and effects at the same rate so BGM stays in step with the game. When no game is open, the same page becomes a home screen with the recent-games list, a new-session panel and an empty-state hint.
- **Library** — every `.gb`, `.gbc` and `.gba` file found under the configured folders, shown as a clean card grid with ROM-title, game code, size, platform and last-played time. `Rescan` picks up new files without restarting.
- **File browser** — an in-app modal (no native dialog dependency) for opening a ROM or adding a library folder. Quick access to Home, Desktop, Documents, Downloads and drives; single click opens a ROM; Backspace/Up button goes up a level; Esc/Cancel closes.
- **Settings** — theme (Dark/Light), language dropdown, pixel-perfect scaling, fast-forward speed (2×/3×/4×/6×), audio output switch, mute, volume, full keyboard remapping with conflict swapping, fixed app shortcuts, library folder management and an About card that reports the loaded `miyu.dll` version and ABI.
- **Everything persists** in `%APPDATA%\Miyu\settings.json` (override the directory with `MIYU_DESKTOP_DATA_DIR`; if the per-user folder cannot be created, the app falls back to `./.miyu-desktop`): theme, volume, controls, recent games, library folders and the last browser directory/ROM.

![Library](docs/screenshots/library.png)

![Settings in light theme](docs/screenshots/settings-light.png)

![File browser](docs/screenshots/file-browser.png)

## Keyboard

Game buttons use the standard handheld layout and can be remapped under **Settings → Controls** (click a binding, press a key; Esc cancels; a key already in use is swapped):

| Game button | Default key |
| --- | --- |
| A / B | `X` / `Z` |
| L / R | `A` / `S` |
| D-pad | Arrow keys |
| Start / Select | `Enter` / `Backspace` |

Frontend shortcuts are fixed for now:

| Action | Shortcut |
| --- | --- |
| Pause / resume | `Space` or `Ctrl+P` |
| Fast-forward while held | `Tab` |
| Save slot 1 / load slot 1 | `F5` / `F9` |
| Reset console | `Ctrl+R` |
| Open ROM | `Ctrl+O` |
| Screenshot (native-resolution PNG) | `F12` |
| Fullscreen | `F11` |
| Settings | `Ctrl+,` |
| Close overlay / leave Settings or Library | `Esc` |

## Files and data

- **Battery/RTC saves** use Miyu's standard `<rom-stem>.sav` sidecar next to the ROM (full save image including the RTC trailer when present). They load when the ROM opens and are flushed atomically when the session ends (opening another ROM, closing the window or normal exit). A sidecar that cannot be decoded is ignored with a warning while the ROM still opens.
- **Save states** are MIYU v1 snapshots stored under `<data-dir>/states/<16-hex-path-key>/slot1.state` … `slot3.state`. `F5`/`F9` use slot 1; every slot has its own save/load buttons and timestamp. Loading a state never rolls back the `.sav` battery file.
- **Screenshots** (`F12`) write `<rom-stem>-1.png`, `-2.png`, … beside the ROM at the native 240×160 / 160×144 resolution (RGBA PNG, never overwriting an existing file). Only the emulated frame is captured, never the UI chrome.
- **Settings** live at `%APPDATA%\Miyu\settings.json` (falling back to `./.miyu-desktop/settings.json` when that folder is not writable); nothing is written to the registry or network. The app does not modify ROMs.

## Architecture

```
desktop/
  Cargo.toml / Cargo.lock      standalone crate (not part of zig build)
  assets/icons/*.svg           vendored Lucide v1.94.0 icons (ISC) + LICENSE/README (AssetSource)
  assets/fonts/                bundled HarmonyOS Sans SC + Maple Mono NF CN faces, licences and provenance
  src/main.rs                  application entry, window options, native close hook
  src/app.rs                   AppView state, key handling, vsync-driven ~59.73 Hz tick loop, frame scaling, motion keys, screenshot
  src/runtime.rs               dynamic miyu.dll loader + safe Session wrapper over C ABI v1
  src/audio.rs                 WinMM waveOut output thread, 48 kHz stereo i16 queue, fast-forward resampler
  src/library.rs               ROM header parsing, scanning, formatting, path keys
  src/settings.rs              settings schema, key map, recent list, data directory
  src/browser.rs               file/folder browser state (read_dir + filtering)
  src/theme.rs                 dark/light design tokens and font families
  src/fonts.rs                 embeds and registers the bundled fonts with GPUI at startup
  src/i18n.rs                  language preference/system detection, translation lookup, plural and time helpers
  src/locales.rs               UI strings for ten languages keyed by English source text
  src/components.rs, icons.rs (32 Lucide icons), assets.rs
  src/views/                   titlebar, sidebar, home, player, library, settings, file browser
```

**Runtime loop.** `AppView` owns a `Session` and is driven by GPUI's frame loop: `start_frame_loop` schedules a callback just after every presented frame, `on_tick` steps frames against the 1/59.7275 s clock, drains PCM into the audio queue, converts the latest borrowed BGR555 frame to BGRA, asks GPUI to repaint, and chains the next callback. Driving the clock from display vsync instead of an independent 8 ms background timer keeps camera motion in step with the display and avoids timer/vsync phase jitter; a minimized window simply stops receiving callbacks until it is presentable again. The core itself runs on the UI thread (≈0.3–1.7 ms per frame on the tested workloads). The emulator is paused whenever a modal/settings/library page is in front, and resumes where it left off.

**Fast-forward audio.** During fast-forward the tick sets the audio thread's playback speed to the selected 2×/3×/4×/6×. `render_into` then consumes source frames that many times faster than the 48 kHz output rate with linear interpolation between adjacent stereo frames and a carried fractional phase — the standard resampler model between an emulated audio buffer and a fixed-rate device. Music and effects therefore rise in pitch and tempo with the game instead of piling up in the queue. Normal-speed playback stays bit-exact; `clear()` resets the phase, speeds clamp to 1.0..=8.0, and volume/mute still apply to the resampled output.

**Layout and motion.** Home and Settings use wider centred columns (1180 / 1080 logical px), the Library grid adapts from one to five columns and fills the row with the games available, and the Player stage keeps filling the remaining width. Page, theme, language and session changes fade/slide content in over 220 ms; the sidebar selection highlight, language dropdown and file-browser overlay fade over 180 ms, and toasts fade/slide over 200 ms. All use GPUI's `with_animation` (which respects `App::reduce_motion`) so no animation frames are scheduled once settled or when motion is reduced. The language control is a dropdown list with native names, a checkmark on the active choice, an optional resolved-language hint for System, Esc/click-outside dismissal and a crossfade on open.

**Frame presentation.** The nearest-neighbour scaler precomputes the horizontal source lookup once per frame and transfers the scaled buffer directly into `RenderImage`; the per-pixel divisions and the whole-buffer clone from the first implementation are gone.

**Pixel-perfect output.** GPUI 0.3's D3D11 renderer samples images bilinearly and exposes no nearest-neighbour switch. The app therefore upscales the native BGRA frame itself with nearest-neighbour sampling to the stage's exact device-pixel size (integer multiples when **Pixel-perfect scaling** is on) and draws the `RenderImage` at the matching logical size. The result is crisp pixels at any window size and DPI.

**Core bridge.** `runtime.rs` resolves `miyu.dll` at runtime with `LoadLibraryW`/`GetProcAddress`; no import library is linked. `Session` covers ROM load (GBA selected by extension, everything else auto-detected), 48 kHz audio, RTC host clock, SGB border, save/RTC images, three snapshot slots and reset, and returns `miyu_last_error` text on failure. `audio.rs` feeds four 20 ms stereo buffers to the default waveOut device and zero-fills underruns; if no device exists the game still runs silently and Settings says so.

**GPUI notes.** Built on the standalone GPUI 0.3 crate (`gpui` + `gpui_platform`, not the older Zed-internal copy). The interface icons are unmodified [Lucide](https://lucide.dev) `lucide-static` v1.94.0 SVGs (ISC; Feather-derived subset MIT), vendored under `assets/icons/` with their license and mapping README and embedded through an `AssetSource`; `src/icons.rs` keeps logical names stable and tints each icon explicitly. The title bar is a custom-drawn bar with native `WindowControlArea` hit testing for drag/minimise/maximise/close and double-click snap.

**Fonts.** `fonts.rs` embeds `assets/fonts/harmonyos-sans/HarmonyOS_Sans_SC.ttf` (a variable font covering Latin + Simplified Chinese) and `assets/fonts/maple-mono/MapleMono-NF-CN-{Regular,SemiBold}.ttf` (Maple Mono NF CN v7.9) and calls `cx.text_system().add_fonts(...)` before opening the window. GPUI's Windows backend keeps an in-memory DirectWrite collection, so fonts are loaded from the executable, not installed. The HarmonyOS licence permits bundling unmodified copies with a prominent notice, no modification and no standalone redistribution; the app shows that notice in Settings → About → Fonts and ships both licence texts alongside the files.

## Languages

The app ships **ten UI languages** through a dependency-free table layer:

| Language | Stored value |
| --- | --- |
| System (default) | `system` |
| English | `english` |
| 简体中文 (Simplified Chinese) | `simplified_chinese` |
| 繁體中文 (Traditional Chinese) | `traditional_chinese` |
| 日本語 (Japanese) | `japanese` |
| Español (Spanish) | `spanish` |
| Français (French) | `french` |
| Deutsch (German) | `german` |
| Italiano (Italian) | `italian` |
| Português (Portuguese) | `portuguese` |
| Русский (Russian) | `russian` |

`Settings.language` stores the preference (`system` by default); the Settings control is a dropdown list rather than an inline chip grid. On Windows `Language::System` calls `GetUserDefaultUILanguage()` and maps the display language to one of the ten languages: Chinese sublanguages pick Simplified (zh-CN/zh-SG) or Traditional (zh-TW/zh-HK/zh-MO), Japanese/Spanish/French/German/Italian/Portuguese/Russian map by primary LANGID, and anything else falls back to English. On other systems `LC_ALL`/`LC_MESSAGES`/`LANG` are parsed instead. Selecting a language in **Settings → Appearance → Language** applies immediately and persists to `settings.json`; choosing **System** returns to automatic detection.

Copy is looked up by its English source text (`lang.t("Open ROM")`); templates use `{0}` placeholders via `i18n::tf`, and plurals/relative time are handled by small helpers with proper Russian/Spanish/French/German/Italian/Portuguese singular/plural forms. The translated tables live in [`src/locales.rs`](src/locales.rs) and an unknown key intentionally falls back to English. Unit tests enforce that all nine translation tables have the same 154 keys in the same order and keep `{0}` placeholders intact, and cover system-locale detection for every language plus plural/time helpers.

To add a language: add a `Lang` variant and `Language` option, add a same-length table to `locales.rs`, extend `tr`/`language_from_langid`/`language_from_locale` and the LANGID tests. The bundled HarmonyOS Sans SC + Maple Mono NF CN fonts cover Latin, Cyrillic, Japanese kana and Traditional/Simplified Han; Korean Hangul is not covered by these faces and is intentionally not offered yet (a Korean font would need to be bundled first). RTL languages such as Arabic are not laid out yet.

| 简体中文 | 日本語 |
| --- | --- |
| ![Home in Simplified Chinese](docs/screenshots/home-zh-hans.png) | ![Home in Japanese](docs/screenshots/home-ja.png) |
| **Deutsch** | **Русский** |
| ![Settings in German](docs/screenshots/settings-de.png) | ![Home in Russian](docs/screenshots/home-ru.png) |

## Development

```sh
cd desktop
cargo check --offline
cargo fmt --check
cargo test --lib --offline
```

Rust formatting follows the repository-root `rustfmt.toml` (edition 2024, 100 columns, four spaces, LF line endings); run `cargo fmt` from `desktop/`. All Rust sources and the Cargo manifest carry `SPDX-License-Identifier: MPL-2.0` headers; third-party assets (Lucide icons and the two bundled font families) keep their upstream licenses and are listed in [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md). `.editorconfig`/`.gitattributes` cover Rust indentation and LF endings. CI runs only `cargo fmt --check` for the desktop crate; the GUI build and tests stay local.

The library tests (63) cover the runtime against the real `miyu.dll` (when present), synthetic GB/GBA save/RTC round trips, BGRA conversion, waveOut queue/mute/volume and fast-forward resampling behavior (interpolation, carried phase, speed clamp, gain/mute), ROM header parsing, library scanning, key mapping, settings serialization, translation-table integrity/placeholder parity, language resolution and localized plural/time helpers. They do not require a GPU or a window. Tests use the workspace `target/` for temporary fixtures, so they also work where the OS temp directory is restricted. The app was visually verified on Windows 11 (125% DPI) against the real GBA/GBC workloads: all ten languages on the home and settings screens, plus the player, library, controls card and file browser in English, Simplified Chinese, Russian and German. There is no automated UI test harness yet.

To make a portable folder, copy `desktop/target/release/miyu-desktop.exe` and `miyu.dll` together — icons and fonts are embedded in the executable, so no other resource files are needed. `miyu.dll` needs no other Zig runtime files. The app is licensed MPL-2.0 like the rest of Miyu; GPUI and its crates are Apache-2.0/MIT-style dependencies resolved through Cargo; HarmonyOS Sans and Maple Mono remain under their own licences as listed in [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).
