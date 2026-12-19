// SPDX-License-Identifier: MPL-2.0
//! Lucide icon constants and helpers for consistent icon sizing.
//!
//! The SVG files live in `assets/icons/` and are unmodified Lucide `lucide-static`
//! v1.94.0 icons (ISC; Feather-derived subset under MIT). Their mapping and license
//! are documented in `assets/icons/README.md`, `assets/icons/LICENSE` and
//! `THIRD_PARTY_NOTICES.md`. These logical names keep call sites stable when the
//! upstream icon choice changes.

use gpui::prelude::*;
use gpui::{Hsla, Svg, px, rgb, svg};

pub const BRAND: &str = "icons/brand.svg";
pub const LOGO: &str = "icons/sparkle.svg";
pub const PLAY: &str = "icons/play.svg";
pub const PAUSE: &str = "icons/pause.svg";
pub const FAST_FORWARD: &str = "icons/fast-forward.svg";
pub const PLUS: &str = "icons/plus.svg";
pub const GAMEPAD: &str = "icons/gamepad-2.svg";
pub const HOME: &str = "icons/house.svg";
pub const LIBRARY: &str = "icons/library.svg";
pub const SETTINGS: &str = "icons/sliders-horizontal.svg";
pub const REFRESH: &str = "icons/refresh-cw.svg";
pub const RESET: &str = "icons/rotate-ccw.svg";
pub const SAVE: &str = "icons/save.svg";
pub const LOAD: &str = "icons/folder-open.svg";
pub const VOLUME: &str = "icons/volume-2.svg";
pub const VOLUME_OFF: &str = "icons/volume-x.svg";
pub const CHEVRON_DOWN: &str = "icons/chevron-down.svg";
pub const CHEVRON_LEFT: &str = "icons/chevron-left.svg";
pub const CHEVRON_RIGHT: &str = "icons/chevron-right.svg";
pub const CHEVRON_UP: &str = "icons/chevron-up.svg";
pub const ARROW_UP: &str = "icons/arrow-up.svg";
pub const X: &str = "icons/x.svg";
pub const MINUS: &str = "icons/minus.svg";
pub const MAXIMIZE: &str = "icons/square.svg";
pub const SUN: &str = "icons/sun.svg";
pub const MOON: &str = "icons/moon.svg";
pub const KEYBOARD: &str = "icons/keyboard.svg";
pub const CLOCK: &str = "icons/clock.svg";
pub const FOLDER: &str = "icons/folder.svg";
pub const FOLDER_OPEN: &str = "icons/folder-open.svg";
pub const CHECK: &str = "icons/check.svg";
pub const ALERT: &str = "icons/triangle-alert.svg";
pub const INFO: &str = "icons/info.svg";
pub const MONITOR: &str = "icons/monitor.svg";
pub const SPARKLES: &str = "icons/sparkles.svg";
pub const CAMERA: &str = "icons/camera.svg";
pub const TRASH: &str = "icons/trash-2.svg";

/// A muted icon; pass an explicit color with `icon_c` when the background or state needs it.
pub fn icon(path: &'static str, size: f32) -> Svg {
    icon_c(path, size, rgb(0x8E8E97))
}

/// A monochrome icon tinted with an explicit color.
pub fn icon_c(path: &'static str, size: f32, color: impl Into<Hsla>) -> Svg {
    let color: Hsla = color.into();
    svg()
        .path(path)
        .size(px(size))
        .flex_none()
        .text_color(color)
}
