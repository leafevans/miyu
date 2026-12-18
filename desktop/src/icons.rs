// SPDX-License-Identifier: MPL-2.0
//! SVG icon constants and a small helper for consistent icon sizing.

use gpui::prelude::*;
use gpui::{Hsla, Svg, px, rgb, svg};

pub const LOGO: &str = "icons/logo.svg";
pub const PLAY: &str = "icons/play.svg";
pub const PAUSE: &str = "icons/pause.svg";
pub const PLUS: &str = "icons/plus.svg";
pub const GAMEPAD: &str = "icons/gamepad.svg";
pub const HOME: &str = "icons/home.svg";
pub const LIBRARY: &str = "icons/library.svg";
pub const SETTINGS: &str = "icons/settings.svg";
pub const REFRESH: &str = "icons/refresh.svg";
pub const SAVE: &str = "icons/save.svg";
pub const LOAD: &str = "icons/load.svg";
pub const VOLUME: &str = "icons/volume.svg";
pub const VOLUME_OFF: &str = "icons/volume_off.svg";
pub const CHEVRON_LEFT: &str = "icons/chevron_left.svg";
pub const CHEVRON_RIGHT: &str = "icons/chevron_right.svg";
pub const CHEVRON_UP: &str = "icons/chevron_up.svg";
pub const CHEVRON_DOWN: &str = "icons/chevron_down.svg";
pub const ARROW_UP: &str = "icons/arrow_up.svg";
pub const X: &str = "icons/x.svg";
pub const MINUS: &str = "icons/minus.svg";
pub const MAXIMIZE: &str = "icons/maximize.svg";
pub const RESTORE: &str = "icons/restore.svg";
pub const SUN: &str = "icons/sun.svg";
pub const MOON: &str = "icons/moon.svg";
pub const KEYBOARD: &str = "icons/keyboard.svg";
pub const CLOCK: &str = "icons/clock.svg";
pub const FOLDER: &str = "icons/folder.svg";
pub const FOLDER_OPEN: &str = "icons/folder_open.svg";
pub const CHECK: &str = "icons/check.svg";
pub const ALERT: &str = "icons/alert.svg";
pub const INFO: &str = "icons/info.svg";
pub const MONITOR: &str = "icons/monitor.svg";
pub const SPARKLES: &str = "icons/sparkles.svg";
pub const TRASH: &str = "icons/trash.svg";
pub const MORE: &str = "icons/more.svg";
pub const FLAG: &str = "icons/flag.svg";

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
