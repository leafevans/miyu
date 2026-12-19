# Icon set — Lucide

All icons in this directory except `brand.svg` are vendored, **unmodified** SVG files from
[Lucide](https://lucide.dev) `lucide-static` **v1.94.0** (npm package `lucide-static@1.94.0`). `brand.svg` is Miyu's own four-point star mark, drawn for this project (MPL-2.0, like the rest of the desktop crate).
They are distributed under the **ISC License**; the subset derived from Feather is
also covered by the **MIT License**. The full upstream license text (including both
copyright notices and the Feather-derived icon list) is in [`LICENSE`](LICENSE) and is
also reproduced in [THIRD_PARTY_NOTICES.md](../../../THIRD_PARTY_NOTICES.md).
Each SVG keeps its upstream `@license lucide-static v1.94.0 - ISC` comment.

The app embeds these files through `src/assets.rs` and tints them explicitly with
`icons::icon_c`; the SVG path geometry is not modified.

## Mapping

| `icons::*` constant | Lucide file | Use |
| --- | --- | --- |
| `BRAND` | `brand.svg` (project-original) | Rail / player brand mark |
| `LOGO` | `sparkle.svg` | Legacy brand/placeholder mark |
| `PLAY` | `play.svg` | Play / resume |
| `PAUSE` | `pause.svg` | Pause |
| `FAST_FORWARD` | `fast-forward.svg` | Toggle fast-forward / speed |
| `PLUS` | `plus.svg` | Open ROM, add folder, increase volume |
| `GAMEPAD` | `gamepad-2.svg` | Play navigation |
| `HOME` | `house.svg` | Browser quick access: Home |
| `LIBRARY` | `library.svg` | Library navigation |
| `SETTINGS` | `sliders-horizontal.svg` | Settings navigation |
| `REFRESH` | `refresh-cw.svg` | Rescan library / refresh browser |
| `RESET` | `rotate-ccw.svg` | Reset console |
| `SAVE` | `save.svg` | Save state |
| `LOAD` | `folder-open.svg` | Load state |
| `VOLUME` | `volume-2.svg` | Audio output on |
| `VOLUME_OFF` | `volume-x.svg` | Muted audio |
| `CHEVRON_DOWN` | `chevron-down.svg` | Dropdown closed affordance |
| `CHEVRON_LEFT` | `chevron-left.svg` | Player back action |
| `CHEVRON_RIGHT` | `chevron-right.svg` | Row and link affordance |
| `CAMERA` | `camera.svg` | Screenshot action |
| `CHEVRON_UP` | `chevron-up.svg` | Dropdown open affordance |
| `ARROW_UP` | `arrow-up.svg` | Parent folder |
| `X` | `x.svg` | Close / dismiss |
| `MINUS` | `minus.svg` | Minimise / decrease volume |
| `MAXIMIZE` | `square.svg` | Maximise window |
| `SUN` | `sun.svg` | Light theme / appearance |
| `MOON` | `moon.svg` | Dark theme |
| `KEYBOARD` | `keyboard.svg` | Controls / shortcuts |
| `CLOCK` | `clock.svg` | Recent games |
| `FOLDER` | `folder.svg` | Folder / drive |
| `FOLDER_OPEN` | `folder-open.svg` | Open ROM / use folder |
| `CHECK` | `check.svg` | Confirm / success |
| `ALERT` | `triangle-alert.svg` | Errors and warnings |
| `INFO` | `info.svg` | Hints and about |
| `MONITOR` | `monitor.svg` | Display / drives |
| `SPARKLES` | `sparkles.svg` | New session accent |
| `TRASH` | `trash-2.svg` | Remove library folder |

## Refreshing

```sh
npm pack lucide-static@1.94.0
tar -xzf lucide-static-1.94.0.tgz
# copy package/icons/<name>.svg for the files in the mapping above, plus package/LICENSE
```

Keep `src/icons.rs` constants and `src/assets.rs` in sync when adding or removing icons.
Upstream source: <https://github.com/lucide-icons/lucide> · package: <https://www.npmjs.com/package/lucide-static>.
