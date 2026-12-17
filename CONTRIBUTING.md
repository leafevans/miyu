# Contributing

Use Zig 0.17.1. Run these checks from the repository root:

```sh
zig fmt --check build.zig build.zig.zon src
python tools/format_c.py --check
ruff check tools
ruff format --check tools
zig build
zig build test-core
zig build test
zig build test -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseFast
```

CI also runs `python -m compileall -q tools`, `python tools/format_c.py --check` (clang-format 18.1.8), Ruff (`ruff check tools` and `ruff format --check tools`, pinned to 0.17.7) and the self-contained tool scripts; optional fixture tools are indexed in [tools/README.md](tools/README.md).

## Module boundaries

- `src/core.zig`, `src/model.zig`, `src/snapshot.zig`, `src/root.zig` are the public machine API, model/firmware identity, snapshot format and package exports; `miyu-core` must stay independent of host features.
- `src/gb.zig`/`src/gba.zig` are the machine facades; blocks live under `src/gb/`, `src/gba/` (with `gba/ereader/` and `gba/video/`), `src/gba/cartridge/` and `src/cartridge/`.
- `src/cpu/` holds `arm7tdmi.zig` and `sm83.zig`; `src/audio.zig` the PSG/FIFO/DAC engine; `src/debugger/` the debugger facade, disassembly, conditions, stack/registers/memory, GDB stub/TCP transport and symbols; `src/host/` config/log/paths; `src/media/` recorders; `src/script/` the Lua facade, `api/` modules, preludes and C shim; `src/features/` grouped host managers (`cheats/`, `session/`, `link/`, `search.zig`); `src/format/` patches and save-exchange formats.
- `src/cli/` holds parsing, cheat preparation, persistence and the benchmark/regression/suite runners; `src/tests/` holds cross-module tests.
- The `miyu` module alone links vendored Lua (`vendor/lua` via `src/script/lua_c.h` and `build.zig` translate-c). Never import Lua or `src/script/` from `core.zig`, machine hardware, `debugger/` or `media/`.
See [docs/architecture.md](docs/architecture.md) for the dependency map and feature-addition steps.

## Documentation and naming

- `README.md` is the English overview and `README.zh-CN.md` its Chinese mirror; keep them in sync on key facts (options, formats, APIs). `docs/` is English-only.
- Keep the project Miyu-native: describe hardware, formats and compatibility on Miyu's own terms. Do not reintroduce other emulators' or external test suites' names in docs, scripts, comments or test names (`mgba-suite` is the only exception).
- Format decisions live in [docs/verification.md](docs/verification.md); priorities in [docs/roadmap.md](docs/roadmap.md); user-visible changes under Unreleased in [CHANGELOG.md](CHANGELOG.md). `docs/` is English-only.

## C style

- C sources and headers use LLVM `clang-format` with project overrides in `.clang-format`: 4-space indentation (matching Zig), a 100-column limit, attached braces, right-aligned pointers, sorted includes, multiline function definitions, no reflowed comments, unpadded escaped newlines and non-packed long parameter lists; `.clang-format-ignore` excludes `vendor/` and build/cache output.
- Run `python tools/format_c.py` to format tracked C/C++/header files (or pass explicit files); `python tools/format_c.py --check` fails with a unified diff when anything is unformatted. It finds `clang-format` on `PATH`, or use `CLANG_FORMAT=/path/to/clang-format`.
- Keep the public ABI header `include/miyu.h`, `tests/c_abi_smoke.c` and C shims such as `src/script/lua_c.h` formatted. CI runs the check on Ubuntu with `clang-format==18.1.8`; `.editorconfig` mirrors the 4-space C/C++ indentation for editors.
- Python tools and tests use Ruff with the root `ruff.toml` (88-column default, 4-space indentation, `E4`/`E7`/`E9`/`F`/`I` lint rules). Run `ruff check tools` and `ruff format tools`; CI pins `ruff==0.17.7` and runs both checks on Ubuntu.
- `.clang-format-ignore` only affects directory-recursive clang-format scans; editors (Zed/clangd) and format-on-save format an explicit buffer and may not consult it. `vendor/.clang-format` sets `DisableFormat: true`, so files under `vendor/` are left untouched even from an editor; `tools/format_c.py` additionally filters them out.
- `src/script/lua_c.h` intentionally re-exports `lauxlib.h`/`lua.h`/`lualib.h` for `build.zig` translate-c; its includes carry `// IWYU pragma: keep` so clangd's unused-include diagnostic does not remove symbols needed by the Lua host.
- `.clangd` makes clangd/Zed find `miyu.h`: it forces C11 and adds both `-Iinclude` (workspace-root working directory) and `-I../include` (clangd's per-file generic fallback). Restart the language server after changing it.

## Zig style

- Follow `zig fmt`. Separate functions with a blank line. Types are `PascalCase`, functions/methods `camelCase`, fields/locals `snake_case`; prefer domain words over abbreviations.
- Start every module with `//!` after its SPDX line: what it models, its key invariants and known approximations. Give public declarations `///` comments in complete sentences covering ownership, error conditions, units and register names.
- Inline `//` comments explain why or which hardware quirk applies, not what the code does. Keep comments in English; mention upstream source files when they aid verification, but describe current behaviour.
- Use `@branchHint(.unlikely)` only on cold device/error branches; measure hot-path work with `zig build bench -Doptimize=ReleaseFast` before changing hints or layout; record meaningful A/B results in [docs/verification.md](docs/verification.md).

## Lua style

- The Lua shims in `src/script/` expose host globals (`emu`, `callbacks`, `storage`, `system`, `util`, `console`, `on_frame`, `__miyu_*`); `.luarc.json` declares them for LuaLS. Keep that list in sync rather than silencing `lowercase-global` project-wide.

## Pull requests

- Keep each PR focused; use [Conventional Commits](https://www.conventionalcommits.org/) (for example `fix(gb): preserve the timer divider on reload`).
- Include a minimal regression test for hardware changes and cite the hardware reference or upstream behaviour where applicable; for performance claims report workload, host, build mode and alternating A/B measurements.
- Record user-visible changes under Unreleased in [CHANGELOG.md](CHANGELOG.md); keep English docs and `README.zh-CN.md` in step.
- Use `// SPDX-License-Identifier: MPL-2.0` in Zig sources; preserve notices and document external material in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Do not submit BIOS dumps, commercial ROMs, private saves or unauthorized assets. Contributions are licensed under [MPL-2.0](LICENSE).
