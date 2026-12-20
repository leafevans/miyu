// SPDX-License-Identifier: MPL-2.0
//! Placeholder for the CPUI file-browser overlay/view.
//!
//! `App::ui` calls this after the active page while `app.browser` is `Some`. The prototype
//! never opens it; the full migration fills it in with `crate::browser` state and
//! `crate::library::inspect_rom`/`is_rom_path` for ROM picking.

use cpui::{Place, Ui};

use crate::app::App;

/// Placeholder file-browser overlay.
pub fn ui(app: &mut App, ui: &mut Ui<'_>) {
    ui.overlay(Place::Center)
        .p(20.0)
        .bg_surface()
        .rounded(12.0)
        .bordered()
        .children(|ui| {
            ui.column().gap(10.0).children(|ui| {
                ui.heading("Browse for a ROM");
                ui.text("The CPUI file browser is a placeholder.").muted();
                if ui.button("Close").small().outline().clicked() {
                    app.browser = None;
                }
            });
        });
}
