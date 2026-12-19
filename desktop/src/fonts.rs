// SPDX-License-Identifier: MPL-2.0
//! Bundled UI fonts registered with GPUI's text system at startup.
//!
//! - HarmonyOS Sans SC (variable) — © Huawei Device Co., Ltd.; HarmonyOS Sans Fonts License Agreement.
//! - Maple Mono NF CN Regular / SemiBold — © The Maple Mono Project Authors; SIL OFL 1.1.
//! - Instrument Serif Regular / Italic — © The Instrument Serif Project Authors; SIL OFL 1.1.
//!
//! Both families are embedded unmodified; see `assets/fonts/` for the license texts
//! and `THIRD_PARTY_NOTICES.md` for attribution. Registering them here means the
//! interface does not depend on fonts installed on the machine.

use std::borrow::Cow;

use gpui::App;

const HARMONYOS_SC: &[u8] = include_bytes!("../assets/fonts/harmonyos-sans/HarmonyOS_Sans_SC.ttf");
const MAPLE_MONO_REGULAR: &[u8] =
    include_bytes!("../assets/fonts/maple-mono/MapleMono-NF-CN-Regular.ttf");
const MAPLE_MONO_SEMIBOLD: &[u8] =
    include_bytes!("../assets/fonts/maple-mono/MapleMono-NF-CN-SemiBold.ttf");
const INSTRUMENT_SERIF_REGULAR: &[u8] =
    include_bytes!("../assets/fonts/instrument-serif/InstrumentSerif-Regular.ttf");
const INSTRUMENT_SERIF_ITALIC: &[u8] =
    include_bytes!("../assets/fonts/instrument-serif/InstrumentSerif-Italic.ttf");

/// Register the bundled fonts with GPUI. Returns false when the platform rejects them;
/// the app then falls back to the system font matching.
pub fn load(cx: &App) -> bool {
    let fonts = vec![
        Cow::Borrowed(HARMONYOS_SC as &[u8]),
        Cow::Borrowed(MAPLE_MONO_REGULAR as &[u8]),
        Cow::Borrowed(MAPLE_MONO_SEMIBOLD as &[u8]),
        Cow::Borrowed(INSTRUMENT_SERIF_REGULAR as &[u8]),
        Cow::Borrowed(INSTRUMENT_SERIF_ITALIC as &[u8]),
    ];
    match cx.text_system().add_fonts(fonts) {
        Ok(()) => true,
        Err(err) => {
            eprintln!("Miyu: failed to register bundled fonts: {err}");
            false
        }
    }
}
