# Miyu Desktop

A native desktop frontend for Miyu, built with [GPUI 0.3](https://gpui.rs) (the standalone Rust UI framework from the Zed team). It talks to the emulator only through the versioned [C ABI](../include/miyu.h); no Zig code is linked into the app.

The interface is a native **Pocket Library**: a warm-paper daylight theme and a warm-ink night theme, a narrow 84 px ink spine down the left, one burnt-vermilion accent, editorial Instrument Serif titles over HarmonyOS Sans SC UI text and Maple Mono NF CN labels. The home screen is a game poster plus a quiet shelf, not a dashboard; the player is an always-dark theater with the game frame as the hero, one floating control dock and a slide-over drawer for stats, save slots and controls. The player now defaults to a full-window stage: the game fills the entire client area while a minimal title bar, dock and key legend float over it and auto-hide when the pointer rests. Palette pairings are contrast-checked for WCAG AA in both themes. The UI ships ten languages (English, 简体中文, 繁體中文, 日本語, Español, Français, Deutsch, Italiano, Português, Русский) and follows the Windows display language by default.

> The home, library, settings, language-popover, about and file-browser screenshots in `docs/screenshots/` are fresh captures of the Pocket Library build at 1320×800 plus the 1040×660 minimum on the GBA player (125% DPI), taken from the live GPUI window — not from HTML replicas. The player screenshots show the framed theater (`Full-window player` off) from that pass and predate the 2026-12-20 full-window default; with it on the game fills the entire client area with the title bar and dock floating over it.

![Miyu Desktop home in the warm-ink night theme](docs/screenshots/home-dark.png)

The same Pocket Library home in the warm-paper daylight theme:

![Miyu Desktop home in the warm-paper light theme](docs/screenshots/home-light.png)

## Status

- **Platform:** Windows 10/11 (x86_64) only. The DLL loader and audio backend use Win32 directly; Linux and macOS are not supported.
- **Built and verified with:** Zig 0.17.1 (`miyu.dll` ReleaseFast build), Rust 1.100.1, GPUI 0.3.0 / gpui_platform 0.3.0, Windows 11 at 125% DPI.
- **Validated:** live GBC KORO and GBA Pokémon Fire gameplay at 59–60 fps in the shaped stages (10:9 and 3:2 respectively), pause/resume, latched fast-forward with the live speed badge, the session drawer (live stats, save-slot controls, control map, X/Esc/scrim close, drawer stays open when using a slot button), file-browser open/close, library scanning, dark/light theme switching, switching the language to English, Settings section-index jumps and live layout inspection at 1320×800 plus the 1040×660 minimum on the GBA player (125% DPI). Tab-hold, audio resampling and save-state serialization remain covered by the unit tests. The 2026-12-19 Pocket Library redesign passes `cargo check`, `cargo build --release`, `cargo fmt --check`, and `cargo test --lib` (98/98 after the pacing/audio follow-up, the full-window player and the code/audio audits; Zig core tests also pass), with WCAG AA contrast checks and a live GPUI capture/QA pass in both themes. The follow-up was also checked live in the dark player with KORO at 3× and 10× fast-forward: the 2×–10× speed pills, live badge and values, pause/resume and restored 3× default worked without an audio or core error. The audit pass was smoke-tested live at normal speed: the player ran at ~60 FPS and the drawer showed WaveOut 48 kHz and ≈0.49 ms whole-tick frame work at 125% DPI; `cargo clippy --all-targets` was warning-free through the audit pass (the later audio follow-up leaves two test-only `chunks_exact_to_as_chunks` style hints in `audio.rs`). A save-state write attempted from the automation sandbox hit a Windows AppData permission denial and correctly surfaced the error toast; the save-state round trip itself is covered by `runtime::tests::state_slots_round_trip_and_saved_at`. The 2026-12-20 full-window follow-up passes `cargo fmt --check`, `cargo check`, `cargo check --release` and `cargo test --lib` (**98/98**): full-window stage and Fit/Cover/Stretch scaling, integer-scale rounding, paused re-scaling, chrome auto-hide/pointer pinning, fill-mode settings persistence, and the 0.25×–12× resampling range. Its visual pass is covered by geometry/layout unit tests rather than a fresh live capture (the player screenshots below still show the framed theater); the emulator audio range was additionally measured end to end with sine tones.
- **Typography (bundled):** HarmonyOS Sans SC for UI text, Maple Mono NF CN for monospace labels/counters/keycaps and Instrument Serif (Regular/Italic) for editorial game titles and hero headlines. Five font files are embedded in the executable and registered at startup via GPUI's `add_fonts`, so no system font installation is required. Details, provenance and licences: [`assets/fonts/README.md`](assets/fonts/README.md) and [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md). The in-app notice is under Settings → About → Fonts.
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

![Player — KORO (GBC) in the default full-window player, floating chrome auto-hidden](docs/screenshots/player.png)

![Player — KORO full-window with the floating title bar and dock revealed](docs/screenshots/player-chrome.png)

![Player — Pokémon Fire (GBA) fitted to the 3:2 stage](docs/screenshots/player-gba.png)

At the 1040×660 minimum window the same top bar, stage and dock still fit without clipping:

![Player — GBA at the 1040×660 minimum window](docs/screenshots/player-gba-small.png)

> `player.png` and `player-chrome.png` are live captures (1320×800 at 125% DPI) of the default full-window player with Fit scaling: the game fills the client height, the bars are the warm-ink gradient, and the floating title bar/dock auto-hide after 2.6 s of pointer inactivity (moving the mouse or pressing a shortcut such as F11 brings them back). `player-gba.png` and `player-gba-small.png` predate the full-window default and show the framed theater with **Full-window player** off; the 1040×660 layout still fits in either mode.

- **Pocket Library home** — no game loaded: the latest played title becomes a full-bleed poster (the KORO sunset is original Miyu pixel art; other titles get a deterministic typographic cover) with one **Resume** action. The right-hand shelf lists up to three recent/library games with square cartridge cover plates, and a quiet footer keeps the keyboard legend. Games without supplied art get flat-colour, geometric cover plates derived from title + path, never generic gradients. With no history the same poster is the first-run invitation; the old status chip, green hero and feature cards are gone.
- **Play** — an always-dark theater that owns the whole client area. By default (**Full-window player** on) the stage fills the window edge to edge in windowed and fullscreen alike: the title bar floats over the top with a soft ink gradient, the transport dock and key legend float over the bottom, and both auto-hide after 2.6 s without pointer activity. Any mouse movement or shortcut reveals them; resting the pointer on the top 76 px or bottom 140 px strip keeps them up, and pausing, the drawer or the file browser pins them open. **Fit** (default) keeps the whole frame visible at the console's aspect (GBC/GB 10:9, GBA 3:2) with letterbox bars in a warm-ink vertical gradient, **Cover** fills every pixel at that aspect and crops the overflow symmetrically, and **Stretch** fills the window and distorts the picture. Fit/Cover combine with **Pixel-perfect scaling** (whole multiples: Fit rounds down, Cover rounds up); Stretch ignores it. A paused frame is re-scaled immediately on window resize, fullscreen toggle, DPI move or fill-mode change, and pausing dims the frozen frame under a "Paused · Space to resume" pill. Turning **Full-window player** off restores the framed 10:9/3:2 poster theater with the title bar, rounded stage, dock and legend in flow. The floating dock holds Pause/Resume, Reset, the clickable **Fast-forward** latch with 2×–10× speed pills (2×/3×/4×/5×/6×/7×/8×/9×/10×), a **Save states** button, Screenshot and Fullscreen; holding `Tab` still works as a temporary override. The top-bar info button or Save states button opens a slide-over drawer (Esc / X / scrim closes it) with live FPS/frame-ms/frames/speed, audio status, three timestamped save/load slots and the control map with an Edit link; in full-window mode the drawer opens below the floating title bar. Fast-forward runs at the selected speed and the audio thread resamples music and effects at the same rate so BGM stays in step; a live accent badge appears over the stage while active. In the full-window player `Esc` closes the drawer, leaves fullscreen if fullscreen, otherwise returns to the library.
- **Library** — every `.gb`, `.gbc` and `.gba` file found under the configured folders, shown on an editorial cover shelf (5 columns at 1320 px, 4 at 1040 px). Each tile pairs a deterministic flat-colour cover plate with a serif title, platform, size / last-played time, game code and faint filename; the dashed open slot is an Add folder shortcut. **Rescan** and **Add folder** sit in the masthead; `Rescan` picks up new files without restarting.
- **File browser** — an in-app sheet over an ink scrim (no native dialog dependency) for opening a ROM or adding a library folder. Paper quick-access rail on the left (Home, Desktop, Documents, Downloads, drives) with a clean hairline list on the right; single click opens a ROM; Up/Backspace goes up a level and is disabled at drive roots; Esc, X, Cancel or a backdrop click closes.
- **Settings** — a fixed editorial column (eyebrow, large heading, numbered section index 01–05 that jumps to a section and follows scroll) beside a scrolling panel of compact hairline rows: animated Dark/Light and fast-forward speed segments, a floating two-column language popover with native names and System hint, animated pixel-perfect/full-window/audio/mute switches, a three-way **Fit / Cover / Stretch** window fill-mode segment below the **Full-window player** toggle, a track volume control, two-column key rebinding with conflict swapping and waiting state, fixed app shortcuts, library folder management, and About with core/ABI, DLL path, GPUI and font licence attribution.
- **Everything persists** in `%APPDATA%\Miyu\settings.json` (override the directory with `MIYU_DESKTOP_DATA_DIR`; if the per-user folder cannot be created, the app falls back to `./.miyu-desktop`): theme, volume, controls, recent games, library folders, the last browser directory/ROM, and the new `fill_window` (default `true`) and `fill_mode` (`fit` / `cover` / `stretch`, default `fit`) player preferences. Older settings files without those fields load with the full-window Fit defaults.

![Library in the warm-paper theme](docs/screenshots/library.png)

![Library in the warm-ink theme](docs/screenshots/library-dark.png)

![Settings in light theme](docs/screenshots/settings-light.png)

![Settings in dark theme](docs/screenshots/settings-dark.png)

![Language popover](docs/screenshots/language-popover.png)

![About and font attributions](docs/screenshots/settings-about.png)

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
| Fast-forward toggle / speed | Click **Fast-forward** in the player toolbar; click 2×–10× beside it |
| Fast-forward while held | `Tab` (temporary override; releasing Tab does not cancel a clicked toggle) |
| Save slot 1 / load slot 1 | `F5` / `F9` |
| Reset console | `Ctrl+R` |
| Open ROM | `Ctrl+O` |
| Screenshot (native-resolution PNG) | `F12` |
| Fullscreen | `F11` (reveals the floating controls too) |
| Reveal full-window controls | Move the mouse; any shortcut also re-reveals them (paused, drawer or file browser pins them) |
| Settings | `Ctrl+,` |
| Close overlay / leave Settings or Library | `Esc` |
| Full-window player: step back | `Esc` closes the drawer, leaves fullscreen if fullscreen, otherwise returns to the library |

While a ROM is running, a key explicitly bound to a game button takes precedence over these default shortcuts (for example, binding a button to `F5` or `Tab` reaches the core instead of saving or fast-forwarding). `Ctrl` shortcuts, `Esc` and overlay navigation stay reserved. Losing window focus releases held game keys and a held `Tab`; a clicked fast-forward latch deliberately survives focus changes. In the full-window player the floating title bar and dock are revealed by pointer movement and hide again after 2.6 s of idle; the pointer resting within the top 76 px or bottom 140 px strip keeps them revealed, and pausing, the drawer or the file browser pins them open. Keyboard shortcuts (Space, Tab, F5/F9, F11, F12, Ctrl+R and `Esc`) keep working while the chrome is hidden.

## Files and data

- **Battery/RTC saves** use Miyu's standard `<rom-stem>.sav` sidecar next to the ROM (full save image including the RTC trailer when present). They load when the ROM opens and are flushed atomically when the session ends (opening another ROM, closing the window or normal exit). A sidecar that cannot be decoded is copied to `<rom>.sav.bak`, shown as a player warning/toast while the ROM still opens, and only then may auto-save replace the live `.sav`.
- **Save states** are MIYU v2 snapshots (legacy v1 states still load) stored under `<data-dir>/states/<16-hex-path-key>/slot1.state` … `slot3.state`. `F5`/`F9` use slot 1; every slot has its own save/load buttons and timestamp. Loading a state never rolls back the `.sav` battery file.
- **Screenshots** (`F12`) write `<rom-stem>-1.png`, `-2.png`, … beside the ROM at the native 240×160 / 160×144 resolution (RGBA PNG, never overwriting an existing file). Only the emulated frame is captured, never the UI chrome.
- **Settings** live at `%APPDATA%\Miyu\settings.json` (falling back to `./.miyu-desktop/settings.json` when that folder is not writable); nothing is written to the registry or network. Saves are atomic (temp sibling + `sync_all` + rename); an unparseable `settings.json` is preserved as `settings.json.bak`, and saved fast-forward speed / recent entries are normalized on load. `fill_window` and `fill_mode` are written by Settings → Appearance; a settings file from before the full-window player loads with `fill_window: true` and `fill_mode: "fit"`. The app does not modify ROMs.

## Architecture

```
desktop/
  Cargo.toml / Cargo.lock      standalone crate (not part of zig build)
  assets/icons/*.svg           vendored Lucide v1.94.0 icons (ISC), project brand.svg + LICENSE/README (AssetSource)
  assets/art/koro_scene_8x.png original Miyu KORO pixel art, pre-upscaled 8× for the home poster
  assets/fonts/                bundled HarmonyOS Sans SC + Maple Mono NF CN + Instrument Serif, licences and provenance
  src/main.rs                  application entry, window options, native close hook
  src/app.rs                   AppView state, key handling, vsync-driven ~59.73 Hz tick loop, full-window stage/scaling (Fit/Cover/Stretch, integer scale), floating-chrome auto-hide, motion keys, screenshot
  src/runtime.rs               dynamic miyu.dll loader + safe Session wrapper over C ABI v1
  src/audio.rs                 WinMM waveOut output thread, 48 kHz stereo i16 queue, fast-forward resampler
  src/library.rs               ROM header parsing, scanning, formatting, path keys
  src/settings.rs              settings schema, key map, recent list, data directory
  src/browser.rs               file/folder browser state (read_dir + filtering)
  src/theme.rs                 Pocket Library tokens: warm-paper light + warm-ink dark palettes, WCAG AA contrast tests, font families
  src/fonts.rs                 embeds and registers the five bundled font files with GPUI at startup
  src/i18n.rs                  language preference/system detection, translation lookup, plural and time helpers
  src/locales.rs               UI strings for ten languages keyed by English source text
  src/components.rs, icons.rs (Lucide icons + brand), assets.rs
  src/views/                   unified top bar (page breadcrumb or floating player strip), 84 px ink rail, Pocket Library home, full-window theater player + drawer, cover-shelf library, indexed settings, file-browser sheet
```

**Runtime loop.** `AppView` owns a `Session` and is driven by GPUI's frame loop: `start_frame_loop` schedules a callback just after every presented frame, `on_tick` drains PCM into the audio queue, converts the latest borrowed BGR555 frame to BGRA, asks GPUI to repaint, and chains the next callback. Driving the clock from display vsync instead of an independent 8 ms background timer keeps camera motion in step with the display and avoids timer/vsync phase jitter; a minimized window stops receiving callbacks until it is presentable again.

**Frame pacing.** The GBA frame clock is 59.7275 Hz while a 60 Hz panel refreshes at 60.000 Hz. The old threshold accumulator let that 0.45% mismatch build until a tick ran two emulated frames and presented only the second — a skipped image roughly every 3.7 s, even though the core and CPU path took only ≈1.4 ms per tick at 125% DPI. `on_tick` now calls `steps_for_tick`: it adds elapsed wall time (× fast-forward speed) to the accumulator and rounds it to whole frames at the pacing interval. When `window.refresh_interval` reports a 58–61 Hz display, that interval is the panel's real refresh, so a 60 Hz panel runs exactly one emulated frame per presented frame; away from that range the native 1/59.7275 s interval is used. Rounding absorbs sub-millisecond callback jitter, a missed vsync catches up two frames, unfocused half-rate callbacks run two frames without slowing the game, and the residual is clamped to ±½ interval so a long stall cannot bank a catch-up burst. The 60/59.7275 factor is passed to the audio resampler as its initial playback ratio, and each completed 0.5 s stats window switches that ratio to the *measured* emulated frames per second (`playback_ratio`), so drift between the reported panel refresh, the actual callback cadence and the nominal fast-forward multiplier cannot slowly drain or overfill the queue. The core itself runs on the UI thread; in the pre-fix trace a whole tick took ≈1.4 ms including BGRA conversion, nearest-neighbour upscale, audio push and image allocation. The audit replaced the per-pixel byte loop with 32-bit pixel copies and made the drawer's `FRAME MS` report the whole CPU-side tick per emulated frame (core + drain + BGRA + upscale/image handoff + audio enqueue) instead of only `run_frame`; the live dark-player drawer then measured **≈0.49 ms/frame** at 125% DPI. The emulator is paused whenever a modal/settings/library page is in front, and resumes where it left off.

**Fast-forward audio.** During fast-forward the tick sets the audio thread's playback speed to the selected 2×–10× (times the tiny display-lock factor on a 60 Hz panel); outside fast-forward it follows the measured UI frame rate, which may dip below 1× on a slow tick. The audio thread accepts any finite positive ratio in **0.25×–12×** (non-positive or non-finite values fall back to 1×). `render_into` consumes source frames at that ratio with a **band-limited windowed-sinc resampler** whose kernel scales with speed: 33 fractional-phase snapshots are precomputed with a Blackman window, the two nearest snapshots are blended per output sample, and the last `half` source frames are kept as history so both halves of the kernel are always available. The half-width is `max(24, ceil(24 × ratio))` source frames — 25 per side at normal playback, 48 at 2×, 96 at 4×, 192 at 8× and 240 at 10× (51–481 taps). That scaling matters: a fixed 49-tap kernel measured only ≈−10 dB at tones just 400–600 Hz above its cutoff at 8×–10×, and drooped the top octave at 10×; the scaled kernel passes a 2 kHz tone at 10× and suppresses 3 kHz (600 Hz above the 2.4 kHz cutoff) to the noise floor, and rejects 3.48 kHz at 8× and 6.9 kHz at 4×. The cutoff is output Nyquist ÷ ratio (12 kHz at 2×, 6 kHz at 4×, 2.4 kHz at 10×), so music and effects rise in pitch and tempo with the game without linear interpolation's aliasing. Native-timing 1.0× playback is a bit-exact raw copy; on a 60 Hz panel normal playback uses the tiny 60/59.7275 resampling ratio, and `clear()` resets phase, history and filter state. Playback ratios clamp to 0.25..=12.0: the 12.0 ceiling leaves headroom for 10× plus the display-lock correction (≈10.046), while the 0.25 floor lets playback follow a slow or temporarily CPU-bound emulation rate (down to ~15 fps) without draining the queue (at sub-native ratios the kernel keeps its 24-frame minimum half-width). `FAST_FORWARD_SPEEDS` is 2×…10× and `FAST_FORWARD_MAX_STEPS` is 24 so 10× still reaches its target on half-rate/unfocused callbacks. End-to-end sine-tone tests measure the dominant frequency and consumed source frames at 0.25×, 0.5×, 1×, 2×, 3×, 4×, 8× and 10×, including mid-stream ratio changes, so pitch and tempo follow the requested playback ratio immediately rather than waiting for the measured-FPS window. After each 0.5 s stats window the playback ratio follows the measured emulated rate (`playback_ratio`) rather than only the nominal multiplier, and partial windows are discarded on every pause/speed/clock reset so a new rate never inherits the previous window's FPS. The queue's base bound is 500 ms, raised to at least `(BUFFER_COUNT + 1) × 20 ms × 12` — 57,600 frames (1.2 s, 225 KiB) at 48 kHz — so all four in-flight `waveOut` buffers can be refilled at maximum speed even when unfocused callbacks deliver audio in 33 ms bursts. `render_into` converts only the prefix of the queue that this render can consume (+ the kernel's right half) instead of copying the whole queue every 20 ms. A `clear()` bumps the flush epoch while holding the queue lock, the audio thread discards a buffer rendered across a flush rather than advertising stale audio, and a drop guard clears `available()` on any thread exit including a panic. The 2026-12-23 pass fuses the phase blend into a padded FIR with a runtime-dispatched AVX2+FMA kernel (portable scalar fallback), cutting a 20 ms buffer at the 60 Hz 1.0046× ratio from ≈49.6 µs to ≈16.7 µs and at 10× from ≈444 µs to ≈80 µs, and fixes the clear/flush epoch race that could drop post-clear audio. Volume and mute still apply to the resampled output. `AppView` tracks latched and Tab-held fast-forward independently (`FastForwardState`), so releasing Tab never cancels a clicked toggle; pausing, resetting, loading a state, opening a ROM or leaving Play clears both and returns to 1×.

**Layout and motion.** The shell is an 84 px ink rail beside a flexible main column; the 76 px top bar doubles as each page's header (breadcrumb + theme + Open ROM on paper pages; brand, back, live FPS, drawer toggle and window buttons on the player). The player hides the rail and forces `Theme::dark()`. With **Full-window player** on (default), the stage is the whole client area and the chrome floats over it: the title bar fades in over a top ink gradient (180 ms), the bottom dock/legend fades in over a bottom gradient (180 ms), any pointer movement re-arms a 2.6 s idle timer, the pointer resting in the top 76 px or bottom 140 px strip holds the chrome open, and pausing, the drawer or a file-browser sheet pins it. The stage paints Fit on a warm-ink vertical gradient backdrop (Cover and Stretch paint every pixel), a paused scrim dims the frozen frame, and the FF badge, paused pill and error pill sit clear of the revealed chrome and tuck into the top/bottom corners while it hides. Turning full-window off restores the framed stage at the console's 10:9 or 3:2 aspect with the dock and tiny key legend below. In both modes the session drawer opens over a scrim with `occlude()` so only its own controls receive clicks; in full-window mode it starts below the floating title bar. A toast in full-window play is lifted above the bottom chrome while the chrome is visible, so it never covers the transport buttons. Home dimensions are computed from the viewport: the poster is 10:9, capped at 62% of the content width and 760 px tall, and the shelf takes the remainder; titles scale down for long names. Page, language and session changes fade/slide content over 220 ms; dark↔light interpolates the whole palette through `Theme::lerp` over 320 ms while page content fades; toggles slide their thumb over 18 px in 180 ms with track/thumb crossfade; theme and speed segmented controls slide a 30 px pill over 200 ms; the language popover is a deferred anchored layer (never clipped by or reflowing the scrolling settings panel) with 180 ms fade + 6 px slide; file-browser/backdrop fade in 180 ms and toasts fade/slide in 200 ms. All use GPUI's `with_animation` (which respects `App::reduce_motion`). The language popover lists native names in two columns, marks the active choice with a check, shows the resolved language next to System, and dismisses on Esc, click-outside, selection or scroll.

**Frame presentation.** The nearest-neighbour scaler caches an O(source-width) run table per `(source width, target width)`, fills whole runs, scales each source row once and copies it to repeated destination rows, and transfers the BGRA buffer directly into `RenderImage`. A standalone 1500×1000 GBA frame benchmark measures ≈1.1 ms end to end (legacy gather ≈1.35 ms; warm-buffer compute ≈0.25 ms; fresh-Vec page faults dominate the rest). GPUI 0.3 keys image atlas tiles by `RenderImage` id and has no in-place update API, so the >512 px player frame still allocates and uploads a fresh D3D11 texture per presented frame; that GPU/driver churn is outside app code and is a known upstream limitation.

**Pixel-perfect output.** GPUI 0.3's D3D11 renderer samples images bilinearly and exposes no nearest-neighbour switch. The app therefore upscales the native BGRA frame itself with nearest-neighbour sampling to the stage's exact device-pixel size (whole multiples when **Pixel-perfect scaling** is on: Fit rounds down, Cover rounds up, Stretch ignores it) and draws the `RenderImage` at the matching logical size. The result is crisp pixels at any window size and DPI. In the full-window player `frame_target_size` maps the frame into the whole client area — Fit contains the whole picture, Cover fills every pixel at the console aspect and clips the symmetric overflow, Stretch fills at the window's aspect. Because GPUI snaps each painted quad edge with `round_half_toward_zero(edge × scale_factor)`, `frame_layout` derives the upload size and whole-device-pixel placement from the snapped stage rectangle so the GPU never bilinearly rescales a 1 px-mismatched texture at fractional DPI (e.g. the old 917 px GBC upload painted into 916 px at 1040×660 @125%); Fit also floors its limiting axis so a frame can never exceed the stage. `AppView::refresh_frame_scaling` re-runs the upscale from the core's current frame when the stage rectangle, source frame shape, DPI, integer-scale toggle or fill mode changes while paused, so a frozen frame never jumps size or blurs on resume or resize. The framed poster stage draws its hairline border as an overlay and rounds the image corners; framed Cover still has square stage corners because GPUI only rect-clips children.

**Core bridge.** `runtime.rs` resolves `miyu.dll` at runtime with `LoadLibraryW`/`GetProcAddress`; no import library is linked. `Session` loads with the model selected by the inspected platform (CGB `.gbc`, GBA `.gba`, GB/SGB otherwise), sets the RTC host clock to the Windows local UTC offset, and covers 48 kHz audio (a host-selected non-48 kHz rate now survives `Console reset`), SGB border, save/RTC images, three snapshot slots and reset, returning `miyu_last_error` text on failure. A corrupt/mismatched `.sav` is reported in the player (not hidden behind the first successful frame) and copied to `<rom>.sav.bak` before shutdown's auto-save can overwrite it. Battery bytes that change are auto-flushed every 5 s and on shutdown; RTC-calendar-only churn is ignored unless an explicit save is requested. Settings are written atomically with unique temp names; a corrupt `settings.json` is salvaged field by field and the original copied to `settings.json.bak`, and saved fast-forward speed, recents and library roots are normalized on load. `audio.rs` feeds four 20 ms stereo buffers to the default waveOut device and zero-fills underruns; if no device exists the game still runs silently and Settings says so.

**GPUI notes.** Built on the standalone GPUI 0.3 crate (`gpui` + `gpui_platform`, not the older Zed-internal copy). The interface icons are unmodified [Lucide](https://lucide.dev) `lucide-static` v1.94.0 SVGs (ISC; Feather-derived subset MIT); `brand.svg` is Miyu's own four-point star. All are vendored under `assets/icons/` with LICENSE/README and embedded through an `AssetSource`; `src/icons.rs` keeps logical names stable and tints each icon explicitly. GPUI's `svg()` element rasterises a **monochrome alpha mask**, so the home poster uses the coloured image pipeline (`img("art/koro_scene_8x.png")`) instead; the pre-upscaled 8× asset keeps the pixel art crisp. The 76 px top bar is custom-drawn with native `WindowControlArea` hit testing for drag, double-click snap, minimise, maximise/restore (the middle button switches to the overlapping-window glyph while the platform reports the window maximized) and close.

**Fonts.** `fonts.rs` embeds `assets/fonts/harmonyos-sans/HarmonyOS_Sans_SC.ttf` (variable, Latin + Cyrillic + CJK), `assets/fonts/maple-mono/MapleMono-NF-CN-{Regular,SemiBold}.ttf` (Maple Mono NF CN v7.9) and `assets/fonts/instrument-serif/InstrumentSerif-{Regular,Italic}.ttf` (OFL 1.1 display face), then calls `cx.text_system().add_fonts(...)` before opening the window. GPUI's Windows backend keeps an in-memory DirectWrite collection, so fonts are loaded from the executable, not installed. Instrument Serif is applied only to Latin display titles; CJK/Cyrillic game titles and all body copy stay on HarmonyOS Sans, and labels on Maple Mono. The HarmonyOS licence permits bundling unmodified copies with a prominent notice, no modification and no standalone redistribution; the app shows all three attributions in Settings → About → Fonts and ships the licence texts alongside the files.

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

Copy is looked up by its English source text (`lang.t("Open ROM")`); templates use `{0}` placeholders via `i18n::tf`, and plurals/relative time are handled by small helpers with proper Russian/Spanish/French/German/Italian/Portuguese singular/plural forms. The translated tables live in [`src/locales.rs`](src/locales.rs) and an unknown key intentionally falls back to English. Unit tests enforce that all nine translation tables have the same 147 keys in the same order and keep `{0}` placeholders intact (including the seven full-window player / fill-mode strings), and cover system-locale detection for every language plus plural/time helpers.

To add a language: add a `Lang` variant and `Language` option, add a same-length table to `locales.rs`, extend `tr`/`language_from_langid`/`language_from_locale` and the LANGID tests. The bundled HarmonyOS Sans SC + Maple Mono NF CN fonts cover Latin, Cyrillic, Japanese kana and Traditional/Simplified Han; Korean Hangul is not covered by these faces and is intentionally not offered yet (a Korean font would need to be bundled first). RTL languages such as Arabic are not laid out yet.

The live GUI capture pass covered the localized Chinese UI plus English settings and the language popover switching from System → English. The rail labels use ellipsis for long locales; the language tables and plural helpers remain covered by the unit tests above. Older pre-redesign localized screenshots were removed from the docs so they cannot be mistaken for the current Pocket Library interface.

## Development

```sh
cd desktop
cargo check --offline
cargo fmt --check
cargo test --lib --offline
```

Rust formatting follows the repository-root `rustfmt.toml` (edition 2024, 100 columns, four spaces, LF line endings); run `cargo fmt` from `desktop/`. All Rust sources and the Cargo manifest carry `SPDX-License-Identifier: MPL-2.0` headers; third-party assets (Lucide icons and the three bundled font families) keep their upstream licenses and are listed in [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md). `.editorconfig`/`.gitattributes` cover Rust indentation and LF endings. CI runs only `cargo fmt --check` for the desktop crate; the GUI build and tests stay local.

The library tests (164; 2 ignored benchmarks) cover the runtime against the real `miyu.dll` (when present), synthetic GB/GBA save/RTC round trips, BGRA conversion, waveOut queue/mute/volume and fast-forward resampling behavior (ratio-scaled windowed-sinc phase continuity, 4×/8×/10× aliasing rejection and in-band pass, four-buffer refill at 10×, DC gain/mute, the 0.25×–12× playback clamp, end-to-end sine pitch/tempo follow across 0.25×–10× and mid-stream speed changes), ROM header parsing, library scanning, key mapping, settings serialization (including corrupt-config backup, atomic save, speed/recent normalization), translation-table integrity/placeholder parity and single-pass placeholder substitution, language resolution and localized plural/time helpers. They also cover nearest-neighbour whole-pixel upscale, and the new audio/core regressions live in the Zig tests (SOUNDBIAS saturation, GBA noise accumulator isolation, sample-rate preservation across reset, alignment-safe C audio drain). They also cover the full-window player: `player_stage_size` (whole client area vs the 78% shaped theater), `frame_target_size` for Fit/Cover/Stretch with and without integer scaling, `centered_offset`, `PlayerChrome` auto-hide/idle/pointer-strip/pause pinning, `FillMode` serde names and settings defaults / round-trip / partial-file persistence; and `FastForwardState` (latched vs Tab-held, keyup isolation, clear, effective speed/frame budget), `steps_for_tick` (one frame per 60 Hz vsync under jitter, missed-vsync catch-up, 10× on full/half-rate callbacks, bounded residual, native-interval hold instead of a double-step), `playback_ratio` (measured-rate following, drift correction, nominal fallback before the first stats window), `Theme::lerp` endpoints/midpoint/clamping, WCAG AA contrast for both new palettes, toggle thumb geometry, motion tracking/restart keys, and `mix_rgb`. They do not require a GPU or a window. Tests use the workspace `target/` for temporary fixtures, so they also work where the OS temp directory is restricted. The Pocket Library redesign was visually verified in the real GPUI window on Windows 11 at 125% DPI (1320×800 default) across dark/light home, library, settings + language popover, the player dock/drawer, pause/fast-forward states and the file-browser sheet, using the real GBC KORO ROM and a library containing the real GBA Pokémon Fire and Balatro ROMs. The 1040×660 minimum layout was visually checked on the GBA player (top bar, stage and dock); home, library and settings were captured at the default 1320×800 window. The 2026-12-20 full-window player follow-up and the 2026-12-23 performance/rendering pass pass `cargo check --all-targets`, `cargo fmt --check`, `cargo clippy --all-targets` and `cargo test --lib` (163/163, 2 ignored benchmarks); the new pass adds 66 tests for maximize/restore icon state, snapped-rect frame layout, fractional-DPI Fit/Cover/Stretch sweeps, exhaustive scaler equivalence, screenshot naming, AVX2/scalar resampler parity and flush-epoch races, model-selection/SRAM autosave, settings salvage and atomic temp names, browser double-click handling, SGB/GB header classification, i18n index parity, home/library geometry and dedupe, settings scroll/volume geometry, and theme contrast. Live validation in this pass was process-level CPU/memory measurement of the release executable because CUA approval was unavailable; the screenshots above still predate the full-window and fractional-DPI fixes, and there is still no automated pixel-diff UI harness.

## Design references

Pocket Library is a reference-driven redo of the previous mint/charcoal dashboard. Its lineage: [Linear — A calmer interface for a product in motion](https://linear.app/now/behind-the-latest-design-refresh) for “don’t compete for attention you haven’t earned”, quieter chrome and fewer decorative borders; [Delta 2.0](https://faq.deltaemulator.com/release-notes) for a game-first library with recents and a clear game-selection screen; [Playnite Harmony](https://github.com/darklinkpower/Harmony) for hierarchy through a simple palette instead of borders; [Raycast — A Technical Deep Dive Into the New Raycast](https://www.raycast.com/blog/a-technical-deep-dive-into-the-new-raycast) for the idea that native feel is mostly behaviour (hover, focus, popovers, window conventions); [Zed — How We Rebuilt Settings](https://zed.dev/blog/settings-ui) for GPUI-native settings organisation; [Analogue Pocket](https://www.analogue.co/pocket) and Panic Playdate for the tactile cartridge/pocket-hardware mood; and [Material 3 motion tokens](https://m3.material.io/styles/motion/easing-and-duration/tokens-specs) / [Fluent timing and easing](https://learn.microsoft.com/en-us/windows/apps/design/motion/timing-and-easing) for the 180–220 ms control choreography that remained. The design proposals and comps live outside the app under `.cache/design-proposals/pocket/` (gitignored, not shipped).

To make a portable folder, copy `desktop/target/release/miyu-desktop.exe` and `miyu.dll` together — icons, artwork and fonts are embedded in the executable, so no other resource files are needed. `miyu.dll` needs no other Zig runtime files. The app is licensed MPL-2.0 like the rest of Miyu; GPUI and its crates are Apache-2.0/MIT-style dependencies resolved through Cargo; HarmonyOS Sans, Maple Mono and Instrument Serif remain under their own licences as listed in [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).
