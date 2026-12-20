# CPUI migration guide (historical development notes)

> The migration is complete: `desktop/` is now the CPUI 0.4 frontend and the GPUI crate
> has been removed. This document is kept as a maintainer's map of the state/view/worker
> API, CPUI idioms and the GPUI→CPUI mapping. Some “remaining work” notes describe optional
> polish rather than unfinished migration. See [README.md](README.md) for current usage.

This is the working contract for replacing GPUI with CPUI 0.4. `desktop/` compiles as
one crate around a single `App`; views are functions that borrow `&mut App` and `&mut Ui`.
The player is complete; Home, Library and Settings are implemented on this contract;
`file_browser` is still a placeholder.

## 1. Architecture

```text
                 ┌────────────────────────────────────────────────────────────┐
  CPUI main thread│ cpui::run(Options, App)                                    │
                 │   App::ui(&mut self, ui)  ──► views::<page>::ui(self, ui) │
                 │   App::paint(tag, frame, rect) ──► views::player::paint    │
                 │   ui.request_repaint() in the player page → ~60 UI frames/s │
                 └───────────▲───────────────────────────┬────────────────────┘
                     copy_newer_frame (≤92 KB)          │ request_* atomics / commands
                             │                           ▼
                 ┌───────────┴────────────────────────────────────────────┐
  worker thread  │ player::worker(Session, AudioOutput, keymap, Shared)     │
  ('miyu-player')│   60 Hz paced tick → run_frame → drain_audio → frame_bgra │
                 │   → BGRA→RGBA swap → publish frame; GetAsyncKeyState poll  │
                 └───────────────────────────┬────────────────────────────┘
                                             │ reused, unchanged modules
                 runtime::Session (miyu.dll) · audio::AudioOutput (waveOut+sinc resampler)
                 library · browser · settings · i18n · locales
```

Why a worker: CPUI redraws on its own event loop and gives the app no vsync callback and no
way to pull a frame. Putting emulation + audio on a dedicated 60 Hz worker keeps audio fed
independently of CPUI paint time, keeps pacing identical to the GPUI player (`pacing.rs`
mirrors `desktop/src/app.rs`'s `steps_for_tick`/`playback_ratio`), and lets `App::ui` stay
cheap: it copies the newest RGBA frame and bumps the `custom_area` revision.

## 2. `App` — the single shared state (`src/app.rs`)

```rust
pub struct App {
    // cross-page state
    pub page: Page,                    // Play | Home | Library | Settings
    pub settings: Settings,            // reused desktop settings (serde JSON)
    pub lang: Lang,                    // resolved from settings.language
    pub theme: cpui::Theme,            // theme::cpui_theme(&settings)
    pub library: Vec<GameInfo>,        // scan_library(settings.library_dirs)
    pub recent: Vec<RecentEntry>,      // mirror of settings.recent for views
    pub session: Option<Session>,      // None in worker mode (the worker owns the live Session)
    pub audio: Option<AudioOutput>,    // None in worker mode (the worker owns the live AudioOutput)
    pub stats: Stats,                  // latest worker snapshot + UI/paint window counters
    pub toast: Option<Toast>,          // transient message { message, kind, until }
    pub overlay: OverlayState,         // HUD visibility state machine (player page)
    pub browser: Option<BrowserState>, // file-browser view state (placeholder view reads it)
    // player runtime
    pub shared: Arc<player::Shared>,   // atomics + mutexes shared with the worker
    pub worker: Option<PlayerHandle>,  // Some while a ROM is loaded; Drop joins + saves battery
    pub player: PlayerViewState,       // frame RGBA cache, width/height, last_seq/revision, title, hotkey bookkeeping
    pub fullscreen: bool, pub fit: bool, pub audio_enabled: bool,
    pub fatal: Option<String>,         // fatal worker error shown as an overlay
    pub audio_warned: bool, pub audio_applied: Option<(bool, f32, bool)>,
    pub rom_dialog_pending: bool,
    // logging / timings
    pub logger: StatsLogger, pub started: Instant, pub next_log_at: Option<Instant>,
    pub rom_path: Option<PathBuf>, pub exit_at: Option<Instant>, // --run-for
}
```

### Helpers views should use (do not duplicate state or spawn threads in a view)

| Method | Purpose |
|---|---|
| `App::new(options)` / `App::with_settings(settings, options)` / `App::with_shared(settings, options, shared)` | Construct; auto-scans library when `settings.library_dirs` is non-empty. Tests use `with_settings(Settings::default(), …)` to stay hermetic. |
| `play_rom(&Path) -> Result<(), String>` | Open a ROM and start the worker (replaces any running session). |
| `open_rom_ui(&Path, now) -> bool` | UI entry point: `inspect_rom`, `play_rom`, `settings.touch_recent(now_unix)`, `settings.save()`, `page = Play`, success/error toast. Invalid paths only toast. |
| `play_path(&Path)` | Alias of `play_rom` without recents/toast. |
| `open_rom_dialog(ui)` | `ui.show_file_dialog(ROM_DIALOG_KEY, FileDialog::open_file().filter(ROM…))`; `App::ui` polls the outcome on every page and calls `open_rom_ui` for the chosen path (toast if unavailable). |
| `rescan_library() -> usize` | `library = scan_library(&settings.library_dirs)`, refreshes `recent`, returns count. |
| `refresh_theme()` | Recompute `theme` + `lang` from `settings` (theme/lang changes). |
| `apply_settings()` | Refresh theme/lang, write `shared.set_fast_forward_speed`, push `set_keymap(settings.keymap)` and (only if the audio tuple changed) `shared.apply_audio(enabled, volume, muted)`; clears `audio_warned`. Call after mutating `settings`; call `settings.save()` yourself to persist. |
| `poll_worker_results(now)` | Called by `App::ui` on every page: drains `CommandResult`s into toasts (`Saved slot N`, `Loaded slot N`, `Console reset`, `Audio settings applied`, failures). |
| `toggle_pause(now) -> bool`, `toggle_fast_forward() -> bool` | Flip shared flags (return new state); pause also drives the overlay. |
| `set_fullscreen(ui, on)` | Updates `self.fullscreen` and calls `ui.set_fullscreen(on)`. |
| `quit(ui)` | `shared.request_quit()` + `ui.quit()`. |
| `show_toast(msg, kind, now)` | Toast for `TOAST_DURATION` (4 s); kinds `Info`, `Success`, `Error`. |
| `set_page(page)` | Navigate. |
| `stop_worker()` | Join the worker (Drop also does this). |
| `note_ui_frame(now)` / `note_paint(elapsed)` / `log_if_due(now)` / `stats_line(now)` | Stats plumbing (`App::ui` already calls the first and last). |
| `now_unix()` (free fn), `theme::cpui_theme(&settings)`, `theme::canvas_color(&settings)` | Time, theme, canvas/letterbox colour. |

Constants: `TOAST_DURATION`, `ROM_DIALOG_KEY`, `DEFAULT_LOG_INTERVAL`, `OVERLAY_TOP_STRIP`
(72 px), `OVERLAY_POINTER_HOLD` (2.2 s), `views::player::GAME_TAG`, `views::player::LEGEND`.

### `App::ui` (trait impl) order per CPUI frame

1. `note_ui_frame(now)`; process `exit_at` (`--run-for` → `quit(ui)` and keep repainting).
2. Expire `toast`; `poll_worker_results(now)`; handle `ui.file_dialog_outcome(ROM_DIALOG_KEY)`.
3. Dispatch `match self.page { Play => views::player::ui, Home => …, Library => …, Settings => … }`.
4. If `browser.is_some()`, draw `views::file_browser::ui` as an overlay on top.
5. `log_if_due(now)` (worker snapshot + one stats line per interval).

`App::paint(tag, frame, rect)` forwards to `views::player::paint` only on `Page::Play`.
`close_requested` asks the worker to stop and returns `true`.

## 3. Views — contract and current files

Every view is `pub fn ui(app: &mut App, ui: &mut Ui<'_>)` in `src/views/<name>.rs`.
Views own layout and transient widget state only; domain state lives on `App`.

| File | State | Owner / status |
|---|---|---|
| `views/player.rs` | `PlayerViewState` on `App`, `OverlayState`, `Stats` | cpui-spike — implemented: game `custom_area`, paint, HUD, hotkeys, slots, toasts, fatal/empty overlays |
| `views/home.rs` | `App.library/recent/settings`; transient hero/shelf state in CPUI `ui.local` | view agent — implemented (hero poster, recents, nav, theme/lang toggles, Open ROM) |
| `views/library.rs` | `App.library/settings/recent`; search + grid/list mode in CPUI frame-local state | view agent — implemented (shelf/list, search, Rescan, Add folder, Open ROM) |
| `views/settings.rs` | `App.settings`, calls `apply_settings`/`rescan_library`/`settings.save`; rebind capture in `ui.local_mut` | view agent — implemented (theme, language, audio, speed, key bindings, folders) |
| `views/file_browser.rs` | `App.browser` | placeholder (`ui.overlay(Place::Center)` with Close); native CPUI file dialog already covers ROM picking |

Navigation: `app.set_page(Page::…)`. Each view draws its own top bar (Home/Library/Settings
do); the player page intentionally has no chrome — only the floating HUD.

## 4. `Shared` + worker API (`src/player.rs`)

### UI → worker

- Flags/atomics: `toggle_pause()/set_paused/is_paused`, `toggle_fast_forward()/set_fast_forward/is_fast_forward`,
  `set_fast_forward_speed(u32)` / `fast_forward_speed()` (read every tick, clamped 2..=10).
- Event counters bumped by the worker on hotkey edges, consumed by `views::player::ui`:
  `request_esc()/esc_seq()`, `request_fullscreen()/fullscreen_seq()`, `request_overlay_toggle()/overlay_seq()`.
- `push_command(WorkerCommand)` or shortcuts (`request_reset()`, `request_save_slot(1..=3)`,
  `request_load_slot(1..=3)`, `apply_audio(enabled, volume, muted)`). Commands run on the
  worker's next tick, **including while paused**; `take_command_results()` returns
  `CommandResult { command, result: Result<(), String>, saved_at: Option<u64> }`.
  `App::poll_worker_results` turns them into toasts.
- `set_keymap(KeyMap)` → worker swaps bindings on the next tick without restarting the core.
- `request_quit()` / `is_quit()`.

### Worker → UI

- Frames: `copy_newer_frame(after_seq, &mut out) -> Option<(seq, w, h)>`, `latest_seq()`, `publish_frame(w, h, rgba)` (tests/headless). The worker reuses two buffers (no steady-state allocation).
- Slots: `slot_saved_at(u8)`, `slot_snapshot() -> [Option<u64>; 3]`, `slots_seq()` (bumped on change), `set_slot_saved_at` (worker). Slots are 1-based, matching `runtime::Session` (`slot1.state`..`slot3.state`). The worker seeds them from `Session::saved_at` at start; save/load commands update them.
- Stats: `measured_fps()`, `work_ms()`, `emu_ms()`, `frames()`, `audio_queue()`, `audio_ok()`, `audio_error()`, `fatal()`.
- `overlay_visible()` / `set_overlay_visible(bool)` (informational).

### Worker commands

| Command | Effect in the worker |
|---|---|
| `Reset` | `Session::reset()`, release keys, flush audio, reset pacing/measurement window. |
| `SaveSlot(n)` | `Session::save_state(n)`; updates `slots[n]`; result carries `saved_at`. |
| `LoadSlot(n)` | `Session::load_state(n)`; updates `slots[n]`; releases keys, flushes audio, resets pacing/measurement/prev-speed so audio restarts at the nominal ratio. |
| `ApplyAudio { enabled, volume, muted }` | Opens a fresh `AudioOutput` when enabling (or when the old sink was unavailable), drops it when disabling, otherwise `set_volume`/`set_muted` live. Updates `audio_ok`/`audio_error`. |

Hotkeys sampled by the worker: Space (pause, unless bound), Tab hold (fast-forward, unless
bound), F (latch fast-forward, unless bound), F11 (fullscreen, unless bound), O (overlay pin,
unless bound), Esc (always). `input::vk_for_key` resolves the same key names the settings
editor stores (`x`, `enter`, `space`, `left`, `f11`, punctuation, numpad…).

## 5. CPUI 0.4 idioms and gotchas learned in this prototype

1. **`App::ui` is a declaration, `App::paint` is a draw callback.** Declare the game with
   `ui.custom_area(tag, Sizing::FILL, Sizing::FILL).revision(seq).opaque()`. `paint(tag, frame, rect)`
   runs only while some of that area is damaged and may run more than once per frame; it must
   be a pure function of state. `rect` is logical pixels; `frame.bounds()` is the whole logical window.
2. **`ui.request_repaint()` is mandatory for continuous animation.** CPUI correctly idles
   when nothing changes. Without it the player showed the first frame only, the worker kept
   running unseen and `--run-for` never fired. The player page calls it every frame; other
   pages should call it only while they animate (e.g. rebind capture, theme fades) —
   `toast` expiry/`--run-for` are handled in `App::ui`.
3. **`Frame::pixels_scaled(rect, width, height, rgba, clip)`** takes *non-premultiplied RGBA*
   (unlike `runtime::Session::frame_bgra`, which produces BGRA for GPUI's `RenderImage`; swap
   R/B in place: `player::bgra_to_rgba_in_place`). It is nearest-neighbour: `sy = dy*src_h/win_h`,
   `sx = (dx*ceil(src_w*2^32/win_w)) >> 32`, clamped. `rect` and `clip` are logical; `clip` must
   be `frame.bounds()` or narrower. The source slice shorter than `w*h*4` draws nothing
   (no panic) — the view checks it anyway.
4. **Damage/revision.** Bumping the `custom_area` revision marks the whole area damaged. With
   an opaque full-window custom area, CPUI repaints the full window (reported `damaged` ≈
   the window area, `FrameOutput::drawn == true`). Do not put layout siblings before the game
   area if it must be edge-to-edge: use `ui.overlay(Place::At(x, y) | Place::Center | …)`
   floating layers declared after the game area (later layers draw above).
5. **Overlay hit-testing works** (verified by the integration test clicking the Pause button
   at a coordinate through `Context::input`). Hover the top strip to reveal the HUD; paused
   forces it until Esc dismisses; `O` pins/unpins.
6. **Fonts.** `FontSpec::Bytes(&'static [u8])` + `FontSet::ui/mono` embeds fonts; pass the same
   `FontSet` to `Options::fonts` and `Offscreen::with_fonts`. `cpui`'s default font scan uses
   system fonts (`FontSet::default()`). `cpui` has no `png` feature needed for `cpui_render::png::encode`
   (it is always compiled; add `cpui-render = "0.4.0"` to call it directly).
7. **Headless driving.** `cpui::Context::new(theme)` + `Offscreen::with_fonts(w, h, 1.0, &fonts)`
   + `ctx.frame(&mut target, &mut app)` runs the real `App::ui`/`paint`/layout/text code
   with no window; `target.snapshot()` yields `width/height` and `pixels: Vec<u32>` in
   `0xAARRGGBB`. `ctx.profile_frames(true)` + `ctx.frame_times()` gives `input/layout/paint/total`
   (`FrameTiming::paint` is the renderer draw phase; for this app ≈ blit call). `Offscreen::with_threads(1)`
   measures single-thread paint; `with_threads(0)` (default) lets CPUI pick helper threads.
   `Offscreen::new`/`with_fonts` takes logical size and scale; physical = size × scale.
8. **File dialogs are non-blocking.** `ui.show_file_dialog(key, FileDialog::open_file().filter(…))`,
   then poll `ui.file_dialog_outcome(key)` in a later frame (`Chosen/Cancelled/Unavailable`).
   `App::ui` does this for `ROM_DIALOG_KEY`; views just call `app.open_rom_dialog(ui)`.
9. **Window state.** `Options::focused(false)` opens without stealing focus (Windows/macOS);
   `Options::fullscreen(true)` starts fullscreen; `ui.set_fullscreen(bool)` toggles live.
   `ui.set_title(impl Display)` works. There is no vsync callback and no window-occlusion hook
   exposed to `App`; the worker keeps emulating while occluded (documented limitation).
10. **`App::update` is the waker-based hook** (called at startup and on `Waker::wake`), not a
    per-frame callback; the prototype doesn't need it. `Waker` from `ui.waker()`/`AppControl::waker()`
    can wake CPUI from another thread if a future view needs push-style updates.
11. **Text/inputs:** `ui.text(impl Display)` accepts `format_args!` directly; `.muted()/.mono()/
    .text_sm()/.text_color(color)`; `ui.button(impl Display).small().primary()/outline()/ghost().clicked()`;
    containers chain `.p().px().py().gap().items_center().bg_surface().rounded().bordered().shadow()/.children(|ui| …)`.
    `Place::At(x, y)` is window-logical top-left; `Place::Center` centers in the window.
12. **Theme switching:** CPUI's built-in widgets read `ui.theme()` which is fixed at startup;
    a view that wants live dark/light must call `ui.set_theme(app.theme)` at the start of its
    frame (Settings does this) and use `app.theme` for explicit colours. `Options::theme(theme)`
    sets the initial theme. `Options::fonts`/`theme` are consumed at `cpui::run` time.

## 6. Old GPUI desktop → CPUI mapping

| GPUI desktop | CPUI replacement |
|---|---|
| `AppView` (~66 KB) + `views/*` + `components.rs` + `icons.rs` + `assets.rs` | `app::App` + `views/{player,home,library,settings,file_browser}.rs`; CPUI ships 40+ widgets and icons (`cpui::IconName`) so `components.rs`/`icons.rs`/`assets.rs` are not copied |
| `theme.rs` (`gpui::Hsla`, bundled fonts) | `theme.rs` (CPUI `Theme::dark/light().with_accent(Miyu accent)`), `fonts.rs` (`FontSet` + `FontSpec::Bytes` for the same bundled TTFs) |
| `main.rs` GPUI `application().with_assets(Assets).run(...)` | `main.rs` `cpui::run(Options::new("Miyu").size(..).fonts(..).theme(..), app)` |
| `on_tick` (vsync callback), `fast_forward` latched/tab, stats, `run_frame`/`drain_audio`/`frame_bgra` | `player::worker` + `pacing.rs` + `input.rs`; stats in `Shared`/`StatsLogger` |
| `on_key_down/up` (GPUI key events), keymap | `input::poll_hotkeys` + `is_key_down` via `GetAsyncKeyState`; keymap resolved to VK codes |
| `views::player` game image (`RenderImage` BGRA, GPUI upscale) | full-window `custom_area` + `Frame::pixels_scaled` RGBA (nearest, fill or fit/integer) |
| GPUI overlays/drawers/toasts | `ui.overlay(Place::…)` floating layers; `App.toast` + player toast overlay |
| GPUI `window.toggle_fullscreen()` | `ui.set_fullscreen(bool)` via `App::set_fullscreen` |
| GPUI file dialog / custom file browser | `ui.show_file_dialog` (`App::open_rom_dialog`) + `views::file_browser` placeholder for a custom browser |
| `desktop/src/{runtime,audio,library,browser,settings,i18n,locales}.rs` | copied unchanged into `desktop/src/` (no GPUI dependency) |
| `desktop/Cargo.toml` (`gpui`, `gpui_platform`, `image`, `serde`, `serde_json`) | `cpui 0.4`, `cpui-render 0.4`, `serde`, `serde_json` (no GPU/GPUI) |

CLI compatibility: positional ROM, `--rom PATH`, repeatable `--library DIR` (merged and
persisted), `--page play|library|settings` (+ `home`), `--theme dark|light` all accepted; no
ROM now lands on Home (old app landed on Play with an empty state). Additions: `--size`,
`--fullscreen`, `--fit`, `--muted`, `--volume`, `--speed`, `--no-audio`, `--log`, `--overlay`,
`--no-focus`, `--run-for`, `--bench*`, `--json`, `--headless`, `--render`, `--smoke`, `--version`.

## 7. What is done, what remains, effort estimate

Done and verified (this task): shared `App` + routing; full player view/paint; worker +
audio + pacing + Win32 input; HUD + hotkeys + slots + reset; worker command queue; settings
live apply (theme/lang/audio/speed/keymap) and `integer_scale`; Open-ROM dialog wiring;
library rescan + `open_rom_ui`; CLI compatibility; offscreen bench/headless/smoke; 124 unit
+ 9 integration tests; release build; live smoke. Home/Library/Settings views are implemented
by the view agents on the same `App` and compile in-tree.

Remaining for a full replacement:

| Item | Notes | Estimate |
|---|---|---|
| `views/file_browser.rs` | Native CPUI Open-ROM dialog already works; a custom browser is optional (browse `crate::browser::BrowserState`, `inspect_rom`/`is_rom_path`, breadcrumbs, folder/file list, back/forward, Home key). Could reuse the Library page patterns. | 0.5–1 day (optional) |
| Save/Load hotkeys (F5/F9) + optional save drawer with thumbnails | Worker commands + slot timestamps are ready; F5/F9 are two more edges in `input::HotkeyState`; thumbnails would need a snapshot picker in `App.paint`. | 0.5 day |
| Gamepad / rumble / link UI / screenshots / rewind | No GPUI-dependent work; CPUI doesn't provide gamepad input — poll XInput or Win32; screenshots can reuse `Context`/`Offscreen` or frame cache. | 1–3 days depending on scope |
| Pause-on-minimize / present-rate awareness | CPUI exposes no occlusion/vsync callback; could poll `GetForegroundWindow`/`IsIconic` alongside `GetAsyncKeyState`, or ask CPUI for a hook. | 0.5 day |
| Direct BGR555→RGBA converter | Remove the BGRA intermediate (~0.03 ms/frame); trivial in `player.rs` if desired. | <1 h |
| Interaction polish | Audio device hot-plug retry, keybinding conflicts, i18n of new HUD strings (`Windowed`, `Quit`, `Save slot 2/3`, …), theme fade, accessibility labels on custom HUD/game area. | 0.5–1 day |
| Full regression of Home/Library/Settings | View agents' own tests + a manual smoke of navigation, settings persistence, library add/rescan, Open ROM, dark/light. | 0.5 day |

Overall: the risky replacement path (full-window RGBA player + worker + audio + input +
settings/library plumbing on CPUI 0.4) is proven and measured. The remaining work is
ordinary UI polish and optional features: roughly **2–4 focused days** to feature-parity
with the GPUI desktop (fewer if file browser/gamepad/screenshots are out of scope). The
main migration risks are resolved; the only CPUI-specific gap worth flagging is the lack
of a vsync/occlusion callback (worked around by the worker + `ui.request_repaint`).

## 8. Verification commands

```powershell
$env:CARGO_TARGET_DIR = "$PWD/.zig-cache/team/cpui-target"
cd desktop
cargo test                                     # 124 unit + 9 offscreen integration tests
cargo build --release                          # 64.6 MB with embedded-fonts (default)
cargo check --no-default-features              # system-font fallback still compiles
$exe = "$PWD/../.zig-cache/team/cpui-target/release/miyu-desktop.exe"
& $exe --version; & $exe --smoke
& $exe --bench --bench-frames 180 --bench-warmup 20 --json ../.zig-cache/team/cpui-spike/bench.json
& $exe --headless 180 --size 1280x720 --render ../.zig-cache/team/cpui-spike/out.png <rom>
& $exe --run-for 3.2 --no-focus --muted --overlay --log ../.zig-cache/team/cpui-spike/live.txt <rom>
```

Evidence files: `.zig-cache/team/cpui-spike/bench.{txt,json}`,
`headless-*.txt`, `koro-*.png`, `mercury-*.png`, `live-*.txt`; notes in
`.zig-cache/team/cpui-spike/notes.md`.
