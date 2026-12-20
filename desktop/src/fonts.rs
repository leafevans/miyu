// SPDX-License-Identifier: MPL-2.0
//! Fonts for the CPUI player.
//!
//! By default CPUI uses the platform's UI and monospaced fonts (`FontSet::default()`).
//! With the `embedded-fonts` Cargo feature the same bundled families the GPUI app
//! registers at startup are embedded in the binary and handed to CPUI as
//! `FontSpec::Bytes`, so the interface does not depend on fonts installed on the machine:
//!
//! - HarmonyOS Sans SC (variable) — (c) Huawei Device Co., Ltd.; HarmonyOS Sans license.
//! - Maple Mono NF CN Regular / SemiBold — (c) The Maple Mono Project Authors; SIL OFL 1.1.
//! - Instrument Serif Regular / Italic — (c) The Instrument Serif Project Authors; SIL OFL 1.1.
//!
//! License texts live in `../desktop/assets/fonts/`; the files are referenced in place so
//! this crate never duplicates the ~60 MB of font data in the repository.

#[cfg(feature = "embedded-fonts")]
use cpui::FontWeight;
use cpui::{FontSet, FontSpec, FontStack};

#[cfg(feature = "embedded-fonts")]
const HARMONYOS_SC: &[u8] =
    include_bytes!("../../desktop/assets/fonts/harmonyos-sans/HarmonyOS_Sans_SC.ttf");
#[cfg(feature = "embedded-fonts")]
const MAPLE_MONO_REGULAR: &[u8] =
    include_bytes!("../../desktop/assets/fonts/maple-mono/MapleMono-NF-CN-Regular.ttf");
#[cfg(feature = "embedded-fonts")]
const MAPLE_MONO_SEMIBOLD: &[u8] =
    include_bytes!("../../desktop/assets/fonts/maple-mono/MapleMono-NF-CN-SemiBold.ttf");
#[cfg(feature = "embedded-fonts")]
const INSTRUMENT_SERIF_REGULAR: &[u8] =
    include_bytes!("../../desktop/assets/fonts/instrument-serif/InstrumentSerif-Regular.ttf");
#[cfg(feature = "embedded-fonts")]
const INSTRUMENT_SERIF_ITALIC: &[u8] =
    include_bytes!("../../desktop/assets/fonts/instrument-serif/InstrumentSerif-Italic.ttf");

/// Kinds of custom CPUI font stack the full UI migration can draw with.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FontKinds {
    /// Editorial display face (Instrument Serif), for game titles and hero headings.
    pub serif: cpui::FontKind,
}

/// Builds the `FontSet` passed to `Options::fonts` for the live window and to
/// `Offscreen::with_fonts` for offscreen rendering. Both paths use the same function so the
/// frontend's offscreen paint timings and snapshots exercise the real font setup.
pub fn font_set() -> (FontSet, FontKinds) {
    #[cfg(feature = "embedded-fonts")]
    {
        let mut fonts = FontSet::default();
        fonts.ui = vec![FontSpec::Bytes(HARMONYOS_SC)];
        fonts.mono = vec![
            FontSpec::Bytes(MAPLE_MONO_REGULAR),
            FontSpec::Bytes(MAPLE_MONO_SEMIBOLD),
        ];
        fonts.cjk_language = Some("zh-CN".to_string());
        let serif = fonts.add(
            FontStack::proportional(vec![
                FontSpec::Bytes(INSTRUMENT_SERIF_REGULAR),
                FontSpec::Bytes(INSTRUMENT_SERIF_ITALIC),
            ])
            .weight(FontWeight(400)),
        );
        (fonts, FontKinds { serif })
    }
    #[cfg(not(feature = "embedded-fonts"))]
    {
        let mut fonts = FontSet::default();
        let serif = fonts.add(FontStack::proportional(vec![
            FontSpec::Name("Georgia".into()),
            FontSpec::Name("Times New Roman".into()),
        ]));
        (fonts, FontKinds { serif })
    }
}

/// Whether the bundled fonts are compiled in (shown in `--version` and the README).
pub const fn embedded() -> bool {
    cfg!(feature = "embedded-fonts")
}
