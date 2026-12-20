// SPDX-License-Identifier: MPL-2.0
//! Miyu's CPUI 0.4 desktop frontend.
//!
//! The player (`views::player`) proves the replacement path for the GPUI desktop: CPUI owns
//! the window and the CPU-rendered chrome, while emulation + audio run on a paced worker
//! thread and every new RGBA frame is blitted full-window with `Frame::pixels_scaled`.
//!
//! Modules:
//! - [`app`] - single shared `App` state, page enum and helpers (the full-UI migration base).
//! - [`views`] - `player` (working) plus `home`, `library`, `settings`, `file_browser` stubs.
//! - [`player`], [`pacing`], [`input`] - emulation worker, frame pacing, Win32 key polling.
//! - [`runtime`], [`audio`], [`library`], [`browser`], [`settings`], [`i18n`], [`locales`] -
//!   reused unchanged from `desktop/src` (no GPUI dependency).
//! - [`theme`], [`fonts`] - Miyu palette → CPUI theme; bundled-font `FontSet`.
//! - [`bench`], [`headless`] - offscreen paint benchmark and headless real-ROM validation.

pub mod app;
pub mod audio;
pub mod bench;
pub mod browser;
pub mod fonts;
pub mod headless;
pub mod i18n;
pub mod input;
pub mod library;
pub mod locales;
pub mod pacing;
pub mod player;
pub mod runtime;
pub mod settings;
pub mod theme;
pub mod views;
