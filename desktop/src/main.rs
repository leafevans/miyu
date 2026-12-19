// SPDX-License-Identifier: MPL-2.0
use gpui::prelude::*;
use gpui::{App, AppContext, Bounds, TitlebarOptions, WindowBounds, WindowOptions, px, size};
use gpui_platform::application;
use miyu_desktop::app::{AppView, StartOptions, usage};
use miyu_desktop::assets::Assets;
use miyu_desktop::fonts;
use miyu_desktop::settings::{DATA_DIR_ENV, data_dir};

/// Prefer the per-user data directory, but fall back to a local folder when a
/// restricted runner denies writes there (state paths resolve through the env override).
fn ensure_data_dir() {
    if std::env::var_os(DATA_DIR_ENV).is_some_and(|value| !value.is_empty()) {
        return;
    }
    let default = data_dir();
    if std::fs::create_dir_all(&default).is_ok() {
        return;
    }
    let base = std::env::current_dir().unwrap_or_else(|_| std::path::PathBuf::from("."));
    let fallback = base.join(".miyu-desktop");
    if std::fs::create_dir_all(&fallback).is_ok() {
        eprintln!(
            "Miyu: cannot write {}; using {} for settings and save states",
            default.display(),
            fallback.display()
        );
        // SAFETY: called once at startup before any other threads are spawned.
        unsafe {
            std::env::set_var(DATA_DIR_ENV, &fallback);
        }
    }
}

fn main() {
    ensure_data_dir();
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.iter().any(|arg| arg == "-h" || arg == "--help") {
        println!("{}", usage());
        return;
    }
    let options = match StartOptions::parse(args) {
        Ok(options) => options,
        Err(err) => {
            eprintln!("{err}");
            std::process::exit(2);
        }
    };

    application().with_assets(Assets).run(move |cx: &mut App| {
        fonts::load(cx);
        cx.on_window_closed(|cx, _| {
            if cx.windows().is_empty() {
                cx.quit();
            }
        })
        .detach();

        let bounds = Bounds::centered(None, size(px(1320.0), px(800.0)), cx);
        let options = options.clone();
        cx.open_window(
            WindowOptions {
                window_bounds: Some(WindowBounds::Windowed(bounds)),
                titlebar: Some(TitlebarOptions {
                    title: Some("Miyu".into()),
                    appears_transparent: true,
                    ..Default::default()
                }),
                window_min_size: Some(size(px(1040.0), px(660.0))),
                is_resizable: true,
                is_minimizable: true,
                app_id: Some("miyu-desktop".to_string()),
                ..Default::default()
            },
            move |window, cx| {
                let view = cx.new(|cx| AppView::new(window, cx, options));
                view.update(cx, |view, cx| view.start_frame_loop(window, cx));
                let weak = view.downgrade();
                window.on_window_should_close(cx, move |_window, cx| {
                    let _ = weak.update(cx, |view, _| view.shutdown());
                    true
                });
                view
            },
        )
        .detach_and_log_err(cx);
        cx.activate(true);
    });
}
