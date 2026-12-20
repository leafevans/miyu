# Contributing

Use Zig 0.17.1. Run these checks from the repository root:

```sh
zig fmt --check build.zig build.zig.zon src
python tools/format_c.py --check
ruff check tools
ruff format --check tools
python -m compileall -q tools
zig build
zig build test-core
zig build test
zig build test -Doptimize=ReleaseFast
zig build test-libretro
zig build bench -Doptimize=ReleaseFast
```

CI runs the syntax, C-format (clang-format 18.1.8), Ruff (`ruff.toml`, 0.17.7) and Rust (`cargo fmt --check` with the root `rustfmt.toml`) checks on Ubuntu, plus build, the encoder-free tool scripts, `test-core`, Debug and ReleaseFast `test`, `test-libretro` and `zig build bench` on Ubuntu, Windows and macOS. Optional MP4/WebM checks and fixture-based tools (`suite.py`, `stability.py`, `compatibility.py`, `cinema.py`) need an external encoder or local ROMs and are not in CI; `tools/benchmark.py` is manual paired A/B tooling, separate from the CI benchmark. [tools/README.md](tools/README.md) indexes scripts and flags.

## Architecture and module boundaries

Read [docs/architecture.md](docs/architecture.md) for the directory map, ownership rules and feature-addition steps. In short: `miyu-core` must stay independent of host features; `src/gb/` and `src/gba/` own hardware state; `features/`, `debugger/`, `media/`, `script/` and `cli/` build on `Core`; `miyu` alone links vendored Lua (`vendor/lua`); `root.zig` is the only public re-export surface.

## Documentation

- `README.md` is the English overview and `README.zh-CN.md` its Chinese mirror; keep them in sync on key facts (options, formats, APIs). `docs/` is English-only.
- Keep the project Miyu-native: describe hardware, formats and compatibility on Miyu's own terms. Do not introduce other emulators' names in docs, scripts, comments or test names (`mgba-suite` is the only compatibility-runner exception); hardware-test suite names appear only in verification results and changelog notes.
- [docs/architecture.md](docs/architecture.md) covers code layout; [docs/frontend.md](docs/frontend.md) the libretro adapter; [docs/verification.md](docs/verification.md) tests, formats and limits; [desktop/README.md](desktop/README.md) the CPUI desktop app; [tools/README.md](tools/README.md) scripts.
- Record user-visible changes under Unreleased in [CHANGELOG.md](CHANGELOG.md) as concise user-level bullets. Keep detailed measurements and trial logs in commit messages; keep current anchors in [docs/verification.md](docs/verification.md), and add format, coverage or limit facts there.

## Desktop frontend (Rust + CPUI)

`desktop/` is a standalone Cargo crate and is not built by `zig build`. CI runs its `cargo fmt --check` step, but does not build or test the GUI. Build the core first so `zig-out/bin/miyu.dll` exists, then:

```sh
cd desktop
cargo fmt --check
cargo check --offline
cargo test --offline
```

Rust formatting follows the root `rustfmt.toml` (edition 2024, 100 columns, 4-space indentation, LF); run `cargo fmt` from `desktop/` and check with `cargo fmt --check`. Every Rust source and the Cargo manifest carry `SPDX-License-Identifier: MPL-2.0` headers like the Zig/C sources; third-party fonts under `desktop/assets/fonts/` keep their upstream licence files and are recorded in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). `.editorconfig` and `.gitattributes` cover `.rs` indentation and LF endings. UI copy lives in `src/i18n.rs` + `src/locales.rs` (English source keys, nine translation tables, `Language::System` default with ten explicit language options); add every new user-facing string to every table, keep `{0}` placeholders identical and extend the table-consistency tests when adding a language. Fonts are embedded from `assets/fonts/`: do not modify the vendored HarmonyOS Sans SC or Maple Mono files; keep their licences and the visible Settings → About → Fonts notice in sync. The app is currently Windows-only: `runtime.rs` loads `miyu.dll` with Win32 `LoadLibraryW`/`GetProcAddress`, and `audio.rs` uses WinMM `waveOut`. Keep the UI accessible from the keyboard and preserve focus/key handling when changing views. See [desktop/README.md](desktop/README.md) for architecture, data locations and shortcuts; CPUI/cpui-render and their transitive crates are recorded in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## C style

- C sources and headers use LLVM `clang-format` with project overrides in `.clang-format`: 4-space indentation (matching Zig), a 100-column limit, attached braces, right-aligned pointers, sorted includes, multiline function definitions, no reflowed comments, unpadded escaped newlines and non-packed long parameter lists. `.clang-format-ignore` excludes `vendor/` and build/cache output.
- Run `python tools/format_c.py` to format tracked C/C++/header files (or pass explicit files); `python tools/format_c.py --check` fails with a unified diff when anything is unformatted. It finds `clang-format` on `PATH`, or use `CLANG_FORMAT=/path/to/clang-format`.
- Keep the public ABI header `include/miyu.h`, `tests/c_abi_smoke.c` and C shims such as `src/script/lua_c.h` formatted. CI runs the check on Ubuntu with `clang-format==18.1.8`; `.editorconfig` mirrors the 4-space C/C++ indentation for editors.
- Python tools and tests use Ruff with the root `ruff.toml` (88-column default, 4-space indentation, `E4`/`E7`/`E9`/`F`/`I` lint rules). Run `ruff check tools` and `ruff format tools`; CI pins `ruff==0.17.7` and runs both checks on Ubuntu.
- `.clang-format-ignore` only affects directory-recursive clang-format scans; editors (Zed/clangd) and format-on-save format an explicit buffer and may not consult it. `vendor/.clang-format` sets `DisableFormat: true`, so files under `vendor/` are left untouched even from an editor; `tools/format_c.py` additionally filters them out.
- `src/script/lua_c.h` intentionally re-exports `lauxlib.h`/`lua.h`/`lualib.h` for `build.zig` translate-c; its includes carry `// IWYU pragma: keep` so clangd's unused-include diagnostic does not remove symbols needed by the Lua host.
- `.clangd` makes clangd/Zed find `miyu.h`: it forces C11 and adds both `-Iinclude` (workspace-root working directory) and `-I../include` (clangd's per-file generic fallback). Restart the language server after changing it.

## Zig style

- Follow `zig fmt`. Separate functions with a blank line. Files use `lower_snake`; types are `PascalCase`, functions/methods `camelCase`, fields/locals `snake_case`; prefer domain words over abbreviations. Use `register_map.zig` names (`iflag`, `vcount`, `capture_latch_line`) instead of raw MMIO offsets or scanline numbers in hot bus code; import modules through top-level typed aliases rather than inline `@import` in field/signature types.
- Start every module with a `//!` summary after its SPDX line: what it models, ownership, key invariants and known approximations. Give public declarations `///` comments in complete sentences covering units, side effects, ranges, ownership and errors.
- Inline `//` comments explain why or which hardware quirk applies, not what the next line does. Keep comments in English and describe current behaviour; mention hardware references only when they aid verification.
- Tests use behaviour sentences, not implementation or bug numbers. Module tests live beside their source (`gba/tests.zig`, `gb/tests.zig`, `debugger/tests.zig`, `script/tests.zig`, `host/config/tests.zig`); cross-module tests live under `src/tests/`.
- Use `@branchHint(.unlikely)` only on cold device/error branches; measure hot-path work with `zig build bench -Doptimize=ReleaseFast` before changing hints or layout; record meaningful A/B results in [docs/verification.md](docs/verification.md) and user-visible performance notes in the changelog.

## Lua style

- The Lua shims in `src/script/` expose host globals (`emu`, `callbacks`, `storage`, `system`, `util`, `console`, `on_frame`, `__miyu_*`); `.luarc.json` declares them for LuaLS. Keep that list in sync rather than silencing `lowercase-global` project-wide.

## Pull requests

- Keep each PR focused; use [Conventional Commits](https://www.conventionalcommits.org/) (for example `fix(gb): preserve the timer divider on reload`).
- Include a minimal regression test for hardware changes and cite the hardware reference or upstream behaviour where applicable; for performance claims report workload, host, build mode and alternating A/B measurements.
- Record user-visible changes under Unreleased in [CHANGELOG.md](CHANGELOG.md); keep English docs and `README.zh-CN.md` in step.
- Use `// SPDX-License-Identifier: MPL-2.0` in Zig sources; preserve notices and document external material in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Do not submit BIOS dumps, commercial ROMs, private saves or unauthorized assets. Contributions are licensed under [MPL-2.0](LICENSE).
