// SPDX-License-Identifier: MPL-2.0
//! `miyu-desktop` - Miyu's CPUI 0.4 player prototype and offscreen benchmarks.

use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Instant;

use miyu_desktop::app::{App, AppOptions, DEFAULT_LOG_INTERVAL, LogTarget, Page, StatsLogger};
use miyu_desktop::bench::{self, BenchOptions};
use miyu_desktop::fonts;
use miyu_desktop::headless::{self, HeadlessOptions};
use miyu_desktop::settings::{MAX_FAST_FORWARD_SPEED, MIN_FAST_FORWARD_SPEED, Settings, ThemeMode};

const USAGE: &str = "\
miyu-desktop - Miyu desktop frontend on CPUI 0.4 (CPU-rendered UI, full-window RGBA blit)

USAGE:
  miyu-desktop [OPTIONS] [ROM]           Live window; opens the ROM in the player, or lands
                                      on Home when no ROM is given (GB/GBC 160x144, GBA 240x160)
  miyu-desktop --bench [OPTIONS]         Offscreen CPUI paint benchmark (no ROM, no window)
  miyu-desktop --headless <FRAMES> [OPTIONS] <ROM>
                                      Step a real ROM, render through App offscreen, verify
                                      pixels and optionally write a PNG
  miyu-desktop --smoke                   Synthetic offscreen full-window blit check

OPTIONS:
  -h, --help              Show this help
  --version               Show version and whether fonts are embedded
  --rom PATH              ROM to open (same as the positional argument)
  --page play|home|library|settings
                          Initial page (default: play with a ROM, home without)
  --library DIR           Add a library folder (repeatable; merged with settings.library_dirs)
  --size WxH              Window / offscreen size (default 1280x720)
  --fullscreen            Open the live window fullscreen (F11 toggles at runtime)
  --fit                   Aspect-fit with letterbox bars instead of filling the window
  --muted                 Start muted
  --volume 0..1           Override settings.volume
  --speed N               Fast-forward multiplier, 2..=10 (default from settings)
  --theme dark|light      Override settings.theme for this run
  --no-audio              Do not open an audio output device
  --log PATH|-            Append per-second player stats to PATH (or stdout for '-')
  --no-focus              Open the live window without taking keyboard focus (smoke tests)
  --overlay               Pin the HUD overlay on start (for screenshots / smoke tests)
  --run-for SECS          Auto-quit the live player after SECS seconds (smoke tests)

BENCH / HEADLESS:
  --bench-frames N        Measured frames per configuration (default 180)
  --bench-warmup N        Warmup frames per configuration (default 20)
  --json PATH             Write benchmark results as JSON
  --render PATH.png       (--headless) write the CPUI snapshot as PNG

PLAYER HOTKEYS (sampled with Win32 GetAsyncKeyState; bound game keys win over defaults):
  Space   Pause / resume          Tab (hold)  Fast-forward while held
  F       Toggle latched fast-forward          F11  Toggle fullscreen
  O       Pin / unpin the HUD overlay          Esc  Dismiss HUD -> leave fullscreen -> quit
  Hover the top 72 px (or pause) to reveal the floating HUD; its buttons are clickable.

The ROM is opened through the reused desktop runtime, which loads zig-out/bin/miyu.dll
(override with the MIYU_DLL environment variable, e.g. when running the exe from elsewhere).
";

#[derive(Debug, Default)]
struct Cli {
    rom: Option<PathBuf>,
    help: bool,
    version: bool,
    size: Option<(u32, u32)>,
    fullscreen: bool,
    fit: bool,
    muted: bool,
    volume: Option<f32>,
    speed: Option<u32>,
    theme: Option<ThemeMode>,
    page: Option<Page>,
    library: Vec<PathBuf>,
    no_focus: bool,
    overlay: bool,
    run_for: Option<f32>,
    log: Option<String>,
    no_audio: bool,
    bench: bool,
    bench_frames: Option<usize>,
    bench_warmup: Option<usize>,
    json: Option<PathBuf>,
    headless: Option<usize>,
    render: Option<PathBuf>,
    smoke: bool,
}

fn parse_size(text: &str) -> Result<(u32, u32), String> {
    let lower = text.to_ascii_lowercase();
    let (w, h) = lower
        .split_once('x')
        .ok_or_else(|| format!("invalid --size `{text}`: expected WxH, e.g. 1280x720"))?;
    let w: u32 = w
        .parse()
        .map_err(|_| format!("invalid width in --size `{text}`"))?;
    let h: u32 = h
        .parse()
        .map_err(|_| format!("invalid height in --size `{text}`"))?;
    if w == 0 || h == 0 {
        return Err(format!("--size `{text}` must be at least 1x1"));
    }
    Ok((w, h))
}

fn parse_args(args: Vec<String>) -> Result<Cli, String> {
    let mut cli = Cli::default();
    let mut iter = args.into_iter();
    while let Some(arg) = iter.next() {
        let mut value = |flag: &str| -> Result<String, String> {
            iter.next().ok_or_else(|| format!("{flag} needs a value"))
        };
        match arg.as_str() {
            "-h" | "--help" => cli.help = true,
            "--version" => cli.version = true,
            "--size" => cli.size = Some(parse_size(&value("--size")?)?),
            "--fullscreen" => cli.fullscreen = true,
            "--fit" => cli.fit = true,
            "--muted" => cli.muted = true,
            "--no-audio" => cli.no_audio = true,
            "--volume" => {
                let raw = value("--volume")?;
                let volume: f32 = raw
                    .parse()
                    .map_err(|_| format!("invalid --volume `{raw}`: expected 0..=1"))?;
                if !volume.is_finite() || !(0.0..=1.0).contains(&volume) {
                    return Err(format!("invalid --volume `{raw}`: expected 0..=1"));
                }
                cli.volume = Some(volume);
            }
            "--speed" => {
                let raw = value("--speed")?;
                let speed: u32 = raw
                    .parse()
                    .map_err(|_| format!("invalid --speed `{raw}`: expected {MIN_FAST_FORWARD_SPEED}..={MAX_FAST_FORWARD_SPEED}"))?;
                if !(MIN_FAST_FORWARD_SPEED..=MAX_FAST_FORWARD_SPEED).contains(&speed) {
                    return Err(format!(
                        "invalid --speed `{raw}`: expected {MIN_FAST_FORWARD_SPEED}..={MAX_FAST_FORWARD_SPEED}"
                    ));
                }
                cli.speed = Some(speed);
            }
            "--theme" => {
                cli.theme = Some(match value("--theme")?.as_str() {
                    "dark" => ThemeMode::Dark,
                    "light" => ThemeMode::Light,
                    other => {
                        return Err(format!("invalid --theme `{other}`: expected dark or light"));
                    }
                });
            }
            "--page" => {
                cli.page = Some(match value("--page")?.as_str() {
                    "play" => Page::Play,
                    "home" => Page::Home,
                    "library" => Page::Library,
                    "settings" => Page::Settings,
                    other => {
                        return Err(format!(
                            "invalid --page `{other}`: expected play, home, library or settings"
                        ));
                    }
                });
            }
            "--library" => cli.library.push(PathBuf::from(value("--library")?)),
            "--no-focus" => cli.no_focus = true,
            "--overlay" => cli.overlay = true,
            "--run-for" => {
                let raw = value("--run-for")?;
                let secs: f32 = raw
                    .parse()
                    .map_err(|_| format!("invalid --run-for `{raw}`: expected seconds"))?;
                if !secs.is_finite() || secs <= 0.0 {
                    return Err("--run-for must be a positive number of seconds".to_string());
                }
                cli.run_for = Some(secs);
            }
            "--log" => cli.log = Some(value("--log")?),
            "--bench" => cli.bench = true,
            "--bench-frames" => {
                let raw = value("--bench-frames")?;
                let frames: usize = raw
                    .parse()
                    .map_err(|_| format!("invalid --bench-frames `{raw}`"))?;
                if frames == 0 {
                    return Err("--bench-frames must be at least 1".to_string());
                }
                cli.bench_frames = Some(frames);
            }
            "--bench-warmup" => {
                let raw = value("--bench-warmup")?;
                cli.bench_warmup = Some(
                    raw.parse()
                        .map_err(|_| format!("invalid --bench-warmup `{raw}`"))?,
                );
            }
            "--json" => cli.json = Some(PathBuf::from(value("--json")?)),
            "--headless" => {
                let raw = value("--headless")?;
                let frames: usize = raw
                    .parse()
                    .map_err(|_| format!("invalid --headless `{raw}`: expected a frame count"))?;
                if frames == 0 {
                    return Err("--headless must be at least 1 frame".to_string());
                }
                cli.headless = Some(frames);
            }
            "--render" => cli.render = Some(PathBuf::from(value("--render")?)),
            "--smoke" => cli.smoke = true,
            "--rom" => cli.rom = Some(PathBuf::from(value("--rom")?)),
            other if other.starts_with('-') && other != "-" => {
                return Err(format!("unknown option `{other}` (try --help)"));
            }
            positional => {
                if cli.rom.is_some() {
                    return Err(format!("unexpected extra argument `{positional}`"));
                }
                cli.rom = Some(PathBuf::from(positional));
            }
        }
    }
    Ok(cli)
}

fn log_target(log: Option<&str>) -> LogTarget {
    match log {
        None => LogTarget::None,
        Some("-") => LogTarget::Stdout,
        Some(path) => LogTarget::File(PathBuf::from(path)),
    }
}

fn run() -> Result<(), String> {
    let cli = parse_args(std::env::args().skip(1).collect())?;
    if cli.help {
        println!("{USAGE}");
        return Ok(());
    }
    if cli.version {
        println!(
            "miyu-desktop {} (CPUI 0.4, embedded-fonts: {})",
            env!("CARGO_PKG_VERSION"),
            fonts::embedded()
        );
        return Ok(());
    }

    if cli.bench {
        let (font_set, _kinds) = fonts::font_set();
        let opts = BenchOptions {
            frames: cli.bench_frames.unwrap_or(180),
            warmup: cli.bench_warmup.unwrap_or(20),
        };
        let results = bench::run_all(&font_set, &opts)?;
        print!("{}", bench::format_table(&results, fonts::embedded()));
        if let Some(path) = &cli.json {
            if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
                std::fs::create_dir_all(parent)
                    .map_err(|err| format!("cannot create {}: {err}", parent.display()))?;
            }
            let json = serde_json::to_string_pretty(&results)
                .map_err(|err| format!("cannot serialize benchmark: {err}"))?;
            std::fs::write(path, json)
                .map_err(|err| format!("cannot write {}: {err}", path.display()))?;
            println!("\nJSON written to {}", path.display());
        }
        return Ok(());
    }

    if cli.smoke {
        let (font_set, _kinds) = fonts::font_set();
        let report = headless::run_smoke(&font_set)?;
        if report.mismatches > 0 {
            return Err(format!(
                "smoke FAILED: {}/{} pixels mismatched ({})",
                report.mismatches,
                report.pixels_checked,
                report.first_mismatch.unwrap_or_default()
            ));
        }
        println!(
            "smoke ok: 160x144 RGBA -> {}x{} full-window blit, {} pixels match, checksum {:016x}",
            report.win_w, report.win_h, report.pixels_checked, report.checksum
        );
        return Ok(());
    }

    let rom = cli
        .rom
        .clone()
        .or_else(|| std::env::var_os("MIYU_DESKTOP_ROM").map(PathBuf::from));
    let (width, height) = cli.size.unwrap_or((1280, 720));

    if let Some(frames) = cli.headless {
        let rom = rom.ok_or_else(|| {
            "--headless needs a ROM (pass a .gb/.gbc/.gba path or --rom PATH)".to_string()
        })?;
        let (font_set, _kinds) = fonts::font_set();
        let opts = HeadlessOptions {
            frames,
            width,
            height,
            render: cli.render.clone(),
            fit: cli.fit,
        };
        let report = headless::run(&rom, &opts, &font_set)?;
        let summary = format!(
            "[miyu-desktop] headless rom={} title={:?} frames={} src={}x{} window={}x{} run_ms={:.3} work_ms={:.3} pcm_frames={} mapping={} checked={} mismatches={} checksum={:016x} png={}",
            report.rom.display(),
            report.title,
            report.frames,
            report.src_w,
            report.src_h,
            report.win_w,
            report.win_h,
            report.run_ms_mean,
            report.work_ms_mean,
            report.audio_frames_drained,
            if report.mismatches == 0 { "ok" } else { "FAIL" },
            report.pixels_checked,
            report.mismatches,
            report.checksum,
            report
                .png
                .as_ref()
                .map_or_else(|| "-".to_string(), |p| p.display().to_string()),
        );
        println!("{summary}");
        let target = log_target(cli.log.as_deref());
        if !matches!(target, LogTarget::None) {
            let mut logger = StatsLogger::new(target, DEFAULT_LOG_INTERVAL);
            logger.record(summary);
        }
        if report.mismatches > 0 {
            return Err(format!(
                "headless render mismatch: {}/{} pixels ({})",
                report.mismatches,
                report.pixels_checked,
                report.first_mismatch.unwrap_or_default()
            ));
        }
        return Ok(());
    }

    // ---- live player ----------------------------------------------------------------------
    let mut settings = Settings::load();
    if let Some(volume) = cli.volume {
        settings.volume = volume;
    }
    if cli.muted {
        settings.muted = true;
    }
    if let Some(speed) = cli.speed {
        settings.fast_forward_speed = speed;
    }
    for dir in &cli.library {
        if !settings.library_dirs.iter().any(|existing| existing == dir) {
            settings.library_dirs.push(dir.clone());
        }
    }
    let options = AppOptions {
        log: log_target(cli.log.as_deref()),
        log_interval: DEFAULT_LOG_INTERVAL,
        fullscreen: cli.fullscreen,
        fit: cli.fit,
        audio_enabled: !cli.no_audio,
        theme_override: cli.theme,
    };
    let mut app = App::with_settings(settings, options);
    if !cli.library.is_empty() {
        let count = app.rescan_library();
        eprintln!("miyu-desktop: library scan found {count} game(s)");
        // Like the GPUI app, --library folders are remembered for the next launch.
        if let Err(err) = app.settings.save() {
            eprintln!("miyu-desktop: could not save settings: {err}");
        }
    }
    let default_page = if rom.is_some() {
        Page::Play
    } else {
        Page::Home
    };
    if let Some(rom) = &rom {
        app.play_rom(rom)?;
    }
    app.set_page(cli.page.unwrap_or(default_page));
    if cli.overlay {
        app.overlay.toggle_pin();
    }
    let theme = app.theme;
    let (font_set, _kinds) = fonts::font_set();
    let mut cpui_options = cpui::Options::new("Miyu")
        .size(width, height)
        .min_size(480u32, 320u32)
        .app_id("miyu-desktop")
        .fonts(font_set)
        .theme(theme);
    if cli.fullscreen {
        cpui_options = cpui_options.fullscreen(true);
    }
    if cli.no_focus {
        // Leaves the user's keyboard focus untouched; used by our short live smoke test.
        cpui_options = cpui_options.focused(false);
    }
    if let Some(secs) = cli.run_for {
        app.exit_at = Some(Instant::now() + std::time::Duration::from_secs_f32(secs));
    }
    let started = Instant::now();
    cpui::run(cpui_options, app).map_err(|err| format!("CPUI: {err}"))?;
    eprintln!(
        "miyu-desktop: exited after {:.1} s",
        started.elapsed().as_secs_f32()
    );
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("miyu-desktop: {err}");
            ExitCode::from(2)
        }
    }
}
