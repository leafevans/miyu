# Bundled fonts

The desktop UI embeds three font families so the intended typography does not depend on fonts installed on the machine. Files are copied **unmodified** from the packages supplied for this project; licence texts live next to them.

## HarmonyOS Sans SC — UI (sans-serif)

- File: `harmonyos-sans/HarmonyOS_Sans_SC.ttf` (20.6 MB)
- Family: **HarmonyOS Sans SC**; a variable font with a `wght` axis from 40 to 900 (default 400). GPUI/DirectWrite selects Regular, Medium, Bold and weights in between for our `font_weight` values.
- Source: extracted from Huawei's official HarmonyOS Sans package (the `HarmonyOS-Sans-v3.zip` distribution linked from Huawei's design resources, <https://developer.huawei.com/consumer/cn/doc/design-guides/font-0000001157868583>). The same package also contains `HarmonyOS_Sans.ttf` for Latin, TC, condensed, italic and Naskh/Arabic faces. Only the extracted face below is vendored; the original download directory is not kept in the repository.
- Why only SC: the app ships ten UI languages — English, 简体中文, 繁體中文, 日本語, Español, Français, Deutsch, Italiano, Português and Русский. A cmap audit of the bundled variable `HarmonyOS_Sans_SC.ttf` confirms it covers Latin (including accents), Cyrillic, Japanese kana and both Simplified and Traditional Han, so the Latin-only `HarmonyOS_Sans.ttf`, the TC face and the other faces in the official package are redundant for this UI. (Korean Hangul is not covered; Korean is therefore not offered.) If a language outside this coverage is added later, bundle its face and translations together.
- Licence: HarmonyOS Sans Fonts License Agreement, © Huawei Device Co., Ltd. See `harmonyos-sans/LICENSE.txt` (and THIRD_PARTY_NOTICES.md). The licence allows bundling unmodified copies with software if the app carries a prominent notice, the files are not modified, they are not redistributed standalone and the copyright/licence are retained. The in-app notice is in Settings → About → Fonts.

## Maple Mono NF CN — monospace

- Files: `maple-mono/MapleMono-NF-CN-Regular.ttf`, `maple-mono/MapleMono-NF-CN-SemiBold.ttf` (20.56 MB and 20.54 MB)
- Family: **Maple Mono NF CN** (v7.9). Only the two weights used by the UI are bundled: Regular (400) for most labels/counters/keycaps and SemiBold (600) for the remaining mono labels.
- Source: the v7.9 `MapleMono-NF-CN-unhinted` archive from the Maple Mono releases (<https://github.com/subframe7536/maple-font/releases/tag/v7.9>; `version: v7.9`, `ligature: true`). The other weights, italics, Nerd Font/CN variants were not copied; the original download directory is not kept in the repository.
- The NF CN build includes CJK glyphs as well, so Chinese strings that use the mono style (shortcuts, stats, save slots) stay in Maple Mono rather than falling back to another system font.
- Licence: SIL Open Font License 1.1, © 2022 The Maple Mono Project Authors. See `maple-mono/LICENSE.txt` (and THIRD_PARTY_NOTICES.md).

## Instrument Serif — editorial display face

- Files: `instrument-serif/InstrumentSerif-Regular.ttf` and `instrument-serif/InstrumentSerif-Italic.ttf` (about 64 KB and 62 KB).
- Family: **Instrument Serif** (400 Regular / Italic). Used only for editorial display type: the home hero game title, shelf game names, player title and similar Latin display accents. Chinese, Cyrillic and body/UI text stay on HarmonyOS Sans or Maple Mono, so all ten UI languages keep full coverage.
- Source: the `Instrument Serif` family in Google Fonts (<https://github.com/google/fonts/tree/main/ofl/instrumentserif>), downloaded from the Google Fonts CSS API. The original download directory is not kept in the repository.
- Licence: SIL Open Font License 1.1, © 2022 The Instrument Serif Project Authors (<https://github.com/Instrument/instrument-serif>). See `instrument-serif/OFL.txt` (and `THIRD_PARTY_NOTICES.md`). The in-app notice is under Settings → About → Fonts.

## Loading

`src/fonts.rs` embeds the five files with `include_bytes!` and registers them at startup through `cx.text_system().add_fonts(...)` (GPUI 0.3 on Windows uses an in-memory DirectWrite font collection). `src/theme.rs` sets `FONT_SANS = "HarmonyOS Sans SC"`, `FONT_MONO = "Maple Mono NF CN"` and `FONT_SERIF = "Instrument Serif"`.

Total embedded font payload: about 61.8 MB, which is why the release executable is larger than the icon-only build.
