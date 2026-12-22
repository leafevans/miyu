# Bundled fonts

The desktop UI embeds four font families so the intended typography does not depend on fonts installed on the machine. HarmonyOS Sans SC and Maple Mono NF CN are copied unmodified from their upstream packages; Fraunces and Noto Serif SC are static display instances generated from the upstream OFL variable fonts (details below). Licence texts live next to the files.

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

## Fraunces — Latin editorial display face

- Files: `fraunces/Fraunces-Regular.ttf` and `fraunces/Fraunces-Italic.ttf` (about 73 KB and 89 KB).
- Family: **Fraunces** (one Regular and one Italic static face). Used for Latin/extended-Latin display type: home hero and shelf game names, library cards and cover titles, player title, editorial page headings and file-browser headings.
- Instance: generated from the Google Fonts variable `Fraunces[SOFT,WONK,opsz,wght].ttf` with `opsz=72`, `wght=400`, `SOFT=50`, `WONK=0`; the `wght` axis is pinned so the file is a static face, family names are normalised to `Fraunces`, and OS/2 weight is placed at the regular slot requested by the app's `FontWeight::NORMAL` display styles. `wght=400` (not 500) keeps Latin display strokes visually matched to the Noto Serif SC 600 companion; at the same nominal 500 the English titles read noticeably heavier than the Chinese ones.
- Source: Google Fonts `ofl/fraunces` (<https://github.com/google/fonts/tree/main/ofl/fraunces>).
- Licence: SIL Open Font License 1.1, Copyright 2018 The Fraunces Project Authors. See `fraunces/OFL.txt` (and `THIRD_PARTY_NOTICES.md`).

## Noto Serif SC — Chinese/Japanese display pair

- File: `noto-serif-sc/NotoSerifSC-Regular.ttf` (about 14.9 MB).
- Family: **Noto Serif SC** (one Regular static face, 600 design weight placed at the regular slot). Paired with Fraunces: chosen whenever display copy contains CJK ideographs, kana or CJK/full-width punctuation (mixed Latin + CJK uses this face, which also covers Latin). Chinese and Japanese mastheads switch to it; Russian stays on the UI sans. It also covers Traditional Chinese, kana and Cyrillic.
- Instance: generated from the Google Fonts variable `NotoSerifSC[wght].ttf` with `wght=600`, family names normalised to `Noto Serif SC`, OS/2 weight at the regular slot. The 600 weight balances the thinner-stemmed Noto Song strokes against Fraunces 400 in mixed Latin/CJK shelves and headings.
- Source: Google Fonts `ofl/notoserifsc` (<https://github.com/google/fonts/tree/main/ofl/notoserifsc>).
- Licence: SIL Open Font License 1.1, Copyright 2012 Google Inc. See `noto-serif-sc/OFL.txt` (and `THIRD_PARTY_NOTICES.md`).

## Loading

`src/fonts.rs` embeds the six files with `include_bytes!` and registers them at startup through `cx.text_system().add_fonts(...)` (GPUI 0.3 on Windows uses an in-memory DirectWrite font collection). `src/theme.rs` sets `FONT_SANS = "HarmonyOS Sans SC"`, `FONT_MONO = "Maple Mono NF CN"`, `FONT_SERIF = "Fraunces"` and `FONT_SERIF_CJK = "Noto Serif SC"`.

The display pair is selected per string (`views::serif_family`): Fraunces for Latin/extended Latin, Noto Serif SC for CJK, and UI sans for Cyrillic/unsupported scripts. Both headings (`i18n::lang_uses_serif`/`serif_font`) and game titles use the same pair. The in-app notice is under Settings → About → Fonts.

Total embedded font payload: about 76 MB, which is why the release executable is larger than the icon-only build.
