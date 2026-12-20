# Miyu Desktop (CPUI 0.4)

`desktop/` is Miyu's Windows native desktop frontend, now built on **CPUI 0.4** — an immediate-mode, CPU-rendered Rust UI. It replaces the former GPUI 0.3 frontend completely; there is no GPUI dependency left. The app talks to the emulator only through the versioned [C ABI](../include/miyu.h) and runtime-loads `miyu.dll`.

The interface is still the **Pocket Library**: warm-paper daylight / warm-ink night palette, burnt-vermilion accent, Instrument Serif titles over HarmonyOS Sans SC UI copy and Maple Mono NF CN labels. Home, Library and Settings are CPUI widgets; the player is a full-window CPUI `custom_area` whose pixels are CPU-blitted edge-to-edge every frame.

![Player — KORO (GBC) filling the whole window](docs/screenshots/player.png)

![Home — dark](docs/screenshots/home-dark.png)

![Library — dark](docs/screenshots/library-dark.png)

## Why CPUI

- **No per-frame GPU texture churn.** The GPUI player built a new `RenderImage` every frame (a dedicated D3D11 texture above 512 px) and uploaded it through a GPU atlas. CPUI renders the whole window on the CPU: the game frame goes through `Frame::pixels_scaled` straight into the software framebuffer, at ~1.8 ms for 1280×720 and ~4.0 ms for 1920×1080 (nearest-neighbour, RGBA, full window).
- **The game is the whole window.** The player occupies the entire client area edge-to-edge; the HUD floats above it and reveals when the pointer enters the top 72 px, when paused, or with `O`. There is no stage width cap, top bar or dock stealing pixels. `--fit` keeps the console aspect with letterbox bars; the default fills the window completely; `Pixel-perfect scaling` in Settings uses whole handheld pixels centred on black bars.
- **Emulation, input and audio run on a worker thread.** CPUI's UI thread only consumes the newest RGBA frame and forwards hotkeys. If a redraw or the compositor is slow, the worker keeps emulating and the audio queue stays fed. Audio uses the same WinMM `waveOut` sink and band-limited windowed-sinc speed resampler as before, with a real bug fixed: ratios below 1.0 are now supported (0.25×–12×) so a slower-than-59.7275 fps tick no longer clamps audio to 1× while the queue overfills, and the worker resets its measured-FPS window whenever fast-forward state or speed changes, so 1× ↔ 2×…10× pitch/tempo changes immediately instead of after up to one second of stale rate.

## Run it

Requirements: Windows 10/11 x86_64, Rust 1.89+ (built and tested with 1.100.1), and a built `zig-out/bin/miyu.dll` from the repository root.

```powershell
# from the repository root
zig build -Doptimize=ReleaseFast      # produces zig-out/bin/miyu.dll
cd desktop
cargo run --release                  # window opens on Home (or pass a ROM)
```

Build the standalone release executable with `cargo build --release`; it is `desktop/target/release/miyu-desktop.exe` (about 70 MB because the five bundled font files dominate). For a portable folder copy the exe and `miyu.dll` together. The app looks for `miyu.dll` in this order: `MIYU_DLL` environment variable → executable folder → repository `zig-out/bin/` → `zig-out/bin/` under the current directory.

```powershell
miyu-desktop.exe [ROM]                         # open a ROM in the full-window player
miyu-desktop.exe --page home                    # Home / library / settings without a ROM
miyu-desktop.exe --library C:\roms              # add a folder and rescan
```

### CLI

```text
miyu-desktop [OPTIONS] [ROM]     live window; ROM -> player, no ROM -> Home
miyu-desktop --bench             offscreen CPUI paint benchmark (no window)
miyu-desktop --headless N [ROM]  real-ROM offscreen render + pixel verification
miyu-desktop --smoke             synthetic full-window blit check
```

| Flag | Meaning |
|---|---|
| `--rom PATH` | ROM to open (same as positional) |
| `--library DIR` | Repeatable; adds to `settings.library_dirs`, persists and rescans |
| `--page play\|home\|library\|settings` | Initial page (default: Play with a ROM, Home without) |
| `--theme dark\|light` | Override the saved theme for this run |
| `--size WxH` | Window / offscreen size (default 1280x720) |
| `--fullscreen` | Open fullscreen |
| `--fit` | Aspect-fit with letterbox bars instead of filling the window |
| `--muted`, `--volume 0..1`, `--speed 2..10`, `--no-audio` | Audio / fast-forward overrides |
| `--log PATH\|-` | Append per-second stats to PATH (`-` = stdout) |
| `--overlay` | Pin the HUD on start (screenshots / smoke) |
| `--no-focus` | Open without taking keyboard focus |
| `--run-for SECS` | Auto-quit after SECS (live smoke tests) |
| `--bench-frames N`, `--bench-warmup N`, `--json PATH` | Benchmark sizing / JSON output |
| `--render PATH.png` | `--headless` snapshot output |

### Hotkeys (sampled by the worker; bound game keys win except Escape)

| Key | Action |
|---|---|
| Space | Pause / resume |
| Tab (hold) | Fast-forward while held |
| F | Toggle latched fast-forward |
| F11 | Toggle fullscreen |
| O | Pin / unpin the HUD overlay |
| Esc | Dismiss HUD → leave fullscreen → quit |
| Ctrl+O | Open ROM (Home) |
| Ctrl+, | Open Settings (Home) |

Hover the top 72 px (or pause) to reveal the HUD. Its buttons are clickable: Pause/Resume, Fast-forward, Fullscreen/Windowed, Quit, Reset console, Save slot 1–3 and Load slot 1–3 with relative ages. Game keys are polled with Win32 `GetAsyncKeyState`, so held directions/buttons work independently of CPUI's redraw cadence; the key map is editable in Settings (click a binding, press a key; collisions swap; reset to defaults is available).

## What is in the app

- **Home** — full-bleed KORO sunset poster for KORO or a deterministic typographic cover for other titles, editorial serif title, Resume pill, recent/library shelf (up to three cards), theme and language quick toggles, Home / Library / Settings pill navigation, Open ROM and Add a folder. Native CPUI folder/file dialogs; no custom browser is needed.
- **Library** — searchable collection in virtualised grid or list view with deterministic typographic cover plates, platform badges, game code, size, recent markers, Rescan, Add folder, Open ROM and click-to-play. Empty/no-results states are included.
- **Settings** — Appearance (Dark/Light, ten languages plus System, pixel-perfect scaling, fast-forward speed), Audio (enable, mute, volume slider with live worker apply and device status), Controls (ten remappable buttons with conflict swapping and reset), Library folders (add/remove/rescan), and About (core/ABI, `miyu.dll` path, CPUI 0.4, embedded fonts notice). All changes persist to `%APPDATA%\Miyu\settings.json`; override the folder with `MIYU_DESKTOP_DATA_DIR`.
- **Player** — full-window, worker-driven emulation, floating auto-hiding HUD, save slots 1–3, reset, pause, click or hold fast-forward (2×–10×), fullscreen, toasts/fatal overlay, stats in the HUD, nearest-neighbour full-window blit.

## Files and data

`%APPDATA%\Miyu\settings.json` keeps theme, volume, mute, audio enable, pixel-perfect scaling, fast-forward speed, key map, recent games, library folders and last browser directory. `%APPDATA%\Miyu\saves\` stores three save-state slots per ROM; `<rom>.sav` sidecars are written on graceful quit. The folder can be overridden with `MIYU_DESKTOP_DATA_DIR` (falling back to `./.miyu-desktop`).

## Screenshots

All images under [`docs/screenshots/`](docs/screenshots/) are real CPUI renders: the player, Home and Library were produced by CPUI's offscreen `Context::frame`/`Offscreen` path with the bundled fonts and the same `App` state as the live window; the player images are additionally checked pixel-for-pixel against the handheld RGBA frame. They are not HTML replicas.

| File | Page |
|---|---|
| `player.png`, `player-gba.png`, `player-1080p.png` | KORO GBC / Mercury GBA / 1080p full-window player |
| `home-dark.png`, `home-light.png`, `home-empty.png` | Home, both themes and first-run empty state |
| `library-dark.png`, `library-light.png`, `library-compact.png` | Library list, both themes and narrow layout |

## Architecture

```text
desktop/
  Cargo.toml / Cargo.lock / .gitignore
  README.md / MIGRATION.md     usage + state/API/migration notes
  assets/                      bundled fonts, art, icons (licences under assets/fonts)
  docs/screenshots/            CPUI offscreen renders
  src/main.rs                  CLI: live window, --bench, --headless, --smoke
  src/lib.rs                   module map
  src/app.rs                   single App state, Page, StatsLogger, OverlayState, view routing
  src/player.rs                worker thread: Session + AudioOutput + input polling + commands
  src/input.rs                 GetAsyncKeyState -> key map/game mask + hotkey edges
  src/pacing.rs                59.7275 Hz pacing, steps_for_tick, playback_ratio
  src/theme.rs / src/fonts.rs  Miyu palette -> CPUI Theme; embedded FontSet
  src/views/{player,home,library,settings,file_browser}.rs   CPUI views
  src/{runtime,audio,library,browser,settings,i18n,locales}.rs   reused modules
  src/bench.rs / src/headless.rs   offscreen benchmark + real-ROM pixel verification
  tests/offscreen_player.rs    full-window pixel, HUD, worker-command and routing tests
```

**Frame loop.** A worker thread owns the live `Session` and `AudioOutput` and is paced at 60 Hz (rounding elapsed wall time to whole 59.7275 Hz handheld frames, absorbing jitter and catching up missed ticks). It drains PCM into the audio queue, converts BGRA→RGBA, publishes the newest frame and stats through `Shared`, and processes commands (reset, save/load slot, audio settings) every tick, including while paused. The CPUI window redraws at display refresh while the player is on screen (`ui.request_repaint`); `App::paint` takes the latest frame copy and calls `Frame::pixels_scaled` into the custom area. No GPU texture/RenderImage is created per frame. The 16-bit RGB source is still produced by the borrowed core as BGRA, then swapped in place to RGBA (~0.03 ms at 160×144).

**Audio.** `audio.rs` is the same WinMM `waveOut` sink with four 20 ms buffers and a windowed-sinc polyphase resampler whose kernel scales with playback ratio. Fast-forward sets the worker's playback speed from the selected multiplier times the measured emulation rate; the FPS window is reset on every speed/pause/reset/load transition so the ratio never lags behind a toggle. Minimum playback speed is 0.25 (so a 58–59 fps panel or a CPU-bound tick follows the actual emulation rate without overfilling the queue); 1.0 stays bit-exact. Pitch tests measure 440 Hz → 880/1320/4400 Hz at 2×/3×/10× and the real panel-locked ratios, plus mid-stream speed changes and resampler stress fuzz. `--no-audio`, a muted setting or no device degrade gracefully; the HUD shows `audio=ok|unavailable|off`.

**Input.** CPUI 0.4 exposes typed/editing keys to widgets but not global held-key state, so the worker samples `GetAsyncKeyState` each tick. This never steals focus. A key bound to a game button wins over a default hotkey (Escape remains the system/hotkey key). Dialogs, text inputs, sliders, switches and navigation use CPUI's native widgets and accessibility.

**Fonts and assets.** `embedded-fonts` is a default Cargo feature. HarmonyOS Sans SC (UI), Maple Mono NF CN Regular/SemiBold (mono) and Instrument Serif Regular/Italic (display) are embedded via `FontSpec::Bytes`; the same font set feeds `Options::fonts` and `Offscreen::with_fonts` so screenshots/benchmarks use the real typography. `--no-default-features` falls back to system fonts. The KORO poster is embedded from `assets/art/koro_scene_8x.png`; cover plates and icons are painted in CPUI.

**Localization.** Ten UI languages (English, 简体中文, 繁體中文, 日本語, Español, Français, Deutsch, Italiano, Português, Русский) plus System from Windows. Existing labels reuse the original tables; new CPUI-only labels (search/grid/list, full-window, folder-removal, no-results, dialog-unavailable, Overlay/Back) were appended to every table — Chinese (Simplified and Traditional) has translations, while the other seven locales currently keep the English source for those new keys.

## Stats log and measured results

`--log -` writes one line per second, for example:

```text
[miyu-desktop] t=2.05 ui_fps=59.9 paint_ms=3.14 paint_max_ms=3.63 emu_fps=60.0 work_ms=0.45 emu_ms=0.40 frames=77 speed=1x paused=0 audio=ok audio_q=2133
```

`ui_fps` is CPUI `App::ui` calls/s; `paint_ms` is time inside `App::paint` around the `pixels_scaled` blit (not CPUI compositing/present); `emu_fps` is worker frames per wall second over its 0.5 s window; `work_ms` includes core + PCM drain + BGRA→RGBA + publish, `emu_ms` is `Session::run_frame` alone.

**Offscreen release benchmark** (`--bench`, 16 logical CPUs, 180 frames + 20 warm-up; wall mean/p95/max ms): full-window nearest-neighbour blit costs about **1.75 ms at 1280×720** and **3.9 ms at 1920×1080** (≈525 Mpx/s), independent of GBC/GBA source size and of CPUI helper threads (auto ≈ single-thread within noise); layout is ~0.01 ms. PNG renders of KORO and Mercury/Pokémon Fire were checked pixel-for-pixel (0 mismatches) and visually: nearest-neighbour, edge-to-edge, no letterbox/chrome. Reproduce with `--bench` and `--headless N --size WxH --render out.png ROM`.

**Live release smoke** (`--no-focus`, window shown unfocused and auto-closed): Home/Library/Settings run at `ui_fps` ~60; the KORO player ran `ui_fps` 59.9–62.2, `emu_fps` 60.0, `paint_ms` 2.9–3.1, `work_ms` 0.45, `audio=ok`, queue ~2,100 stereo frames, exit 0. Earlier player runs reached 14 s with `ui_fps` 60.0 and `emu_fps` 59.9–60.2. These are short smoke runs, not a long soak or a claim about every GPU/driver/audio endpoint.

## Tests and checks

```powershell
cargo test --manifest-path desktop/Cargo.toml      # 124 unit + 9 offscreen integration
cargo fmt --manifest-path desktop/Cargo.toml --check
cargo build --release --manifest-path desktop/Cargo.toml
```

`tests/offscreen_player.rs` covers full-window pixel-exact blit for GB and GBA sizes, integer-scale letterboxing, F11/O/Esc and quit hotkey counters, pause/overlay state, a real CPUI mouse click on the HUD Pause button, worker command results→toasts, invalid ROM errors, page routing and bench mapping. Unit tests cover pacing, input key resolution, worker commands/slots/frame handoff/stats, and the three view layouts, plus the reused runtime/audio/library/settings/i18n suites. Audio tests include pitch/tempo at 0.25×–10× and mid-stream speed changes, and real WinMM device coverage.

## Known limitations / next steps

- `src/views/file_browser.rs` is an unused placeholder; Open ROM / Add folder use CPUI's native Windows file dialogs, so a custom in-app browser is optional polish.
- F5/F9 quick-save hotkeys, screenshot capture, gamepad/rumble, rewind and link UI are not present in this port; save/load slot buttons and Reset are in the HUD. The old GPUI screenshot/folder browser features are superseded by native dialogs and offscreen previews.
- New CPUI-only labels fall back to English in the seven non-Chinese locales (Simplified/Traditional Chinese are translated); all pre-existing strings remain translated.
- Live audio was validated through `audio=ok`, queue depth and the resampler unit/pitch tests, not by listening through speakers in this session. CPUI redraws the player page at panel refresh; the worker keeps running when the window is occluded (CPUI 0.4 exposes no pause-on-minimize hook).
- `MIGRATION.md` records the state/view/worker API, CPUI 0.4 idioms and the GPUI→CPUI mapping for maintainers; it is development history, not required to run the app.

## Third-party

CPUI and cpui-render 0.4 are Apache-2.0 (see [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)). Bundled fonts: HarmonyOS Sans SC (Huawei; licences under `assets/fonts/`), Maple Mono NF CN (SIL OFL 1.1), Instrument Serif (SIL OFL 1.1). Former Lucide SVG icons and GPUI dependencies were removed with the GPUI frontend; CPUI's own icon set and painted covers are used.
