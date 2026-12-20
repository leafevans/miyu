// SPDX-License-Identifier: MPL-2.0
//! Page views. Each is `pub fn ui(app: &mut App, ui: &mut Ui<'_>)`; `App::ui` routes by
//! [`crate::app::Page`]. Views own layout and controls only; all state lives on [`App`].
//!
//! The player is implemented; the other modules are compiling placeholders that fix the
//! signature and navigation contract for the full CPUI port.

pub mod file_browser;
pub mod home;
pub mod library;
pub mod player;
pub mod settings;
