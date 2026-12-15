# Contributing

Use Zig 0.17.1. Run these checks from the repository root:

```sh
zig fmt --check build.zig build.zig.zon src
zig build
zig build test-core
zig build test
zig build test -Doptimize=ReleaseFast
```

## Module boundaries

- `src/core.zig`, `src/state.zig` and `src/root.zig` are the public machine API, snapshot format and package exports. `miyu-core` (root `src/core.zig`) must stay independent of host features.
- `src/gb.zig` is the GB/GBC bus facade; its peripheral state lives in `src/gb/` and its bus tests in `src/gb/tests.zig`. `src/gba.zig` is the GBA bus facade; its blocks live in `src/gba/`, with GBA-only cartridges under `src/gba/cartridge/` and regression tests in `src/gba/tests.zig`.
- `src/cpu/` holds the SM83 and ARM7TDMI cores. `src/audio.zig` is the shared PSG/APU engine used by the GB APU and GBA PSG/Direct Sound.
- `src/cartridge/` holds cartridge mappers and devices shared by GB/GBA; `src/format/` holds file formats such as ROM patches and battery-save exchange containers.
- `src/debugger/` groups debugging tools (`debug.zig`, `gdb.zig`, `symbols.zig`). `src/media/` groups recorders (`wav.zig`, `avi.zig`). `src/script/` holds the optional Lua host, its memory-domain adapter, callback shim and translated C header. `src/features/` contains the remaining host-facing feature managers.
- `src/cli/` contains argument parsing (`options.zig`), runners and benchmark anchors (`bench.zig`), and small command-line helpers. `src/tests/` holds cross-module regression tests that use the package entry.
- The `miyu` module is the only one that links vendored Lua (`vendor/lua` via `src/script/lua_c.h` and `build.zig` translate-c). Do not import Lua or `src/script/` from `src/core.zig`, machine hardware, or `src/debugger/`/`src/media/` modules.
- `src/root.zig` exports the full package. Keep host I/O in `src/cli/` and cross-module tests in `src/tests/`. See [docs/architecture.md](docs/architecture.md) for the dependency map and feature checklist.
- `tools/` contains Python validation scripts: CI battery/save/exchange checks, ROM-suite runners, and optional Pillow/mGBA reference comparisons. The index and dependency notes live in [tools/README.md](tools/README.md); scripts share paths through `tools/common.py`.

## Zig style

- Follow `zig fmt`. Separate functions with a blank line.
- Use `PascalCase` for types, `camelCase` for functions and `snake_case` for fields and variables. Prefer a domain word over an abbreviation when the domain word is clearer (`state`, `tableKey`, `saveInfo`).
- Start every module with `//!` after its SPDX line: what it models, its key invariant and any known approximation.
- Give public declarations `///` comments in complete sentences. State ownership, error conditions, units and register names.
- Use inline `//` comments to explain why or which hardware quirk applies, not to restate the code. Keep comments in English. Mention upstream source files when they aid verification, but describe current behavior rather than promising parity.
- Use `@branchHint(.unlikely)` only on cold device/error branches; measure hot-path work with the anchors in [docs/performance.md](docs/performance.md) before changing inline hints or layout.
## Zig style

- Follow `zig fmt`. Separate functions with a blank line.
- Use `PascalCase` for types, `camelCase` for functions and `snake_case` for fields and variables.
- Start every module with `//!` after its SPDX line: what it models, its key invariant and any known approximation.
- Give public declarations `///` comments in complete sentences. State ownership, error conditions, units and register names.
- Use inline `//` comments to explain why or which hardware quirk applies, not to restate the code. Keep comments in English.
- Use `@branchHint(.unlikely)` only on cold device/error branches; measure hot-path work with the anchors in [docs/performance.md](docs/performance.md) before changing inline hints or layout.

## Pull requests

- Keep each PR focused. Use [Conventional Commits](https://www.conventionalcommits.org/), e.g. `fix(gb): preserve the timer divider on reload`.
- Include a minimal regression test for hardware changes. Cite the hardware reference or upstream behavior, including known approximations.
- For performance claims, report the workload, host, build mode and alternating A/B measurements against the anchors in [docs/performance.md](docs/performance.md).
- Record user-visible changes under Unreleased in [CHANGELOG.md](CHANGELOG.md).
- Use `// SPDX-License-Identifier: MPL-2.0` in Zig sources. Preserve applicable notices and document external material in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- Do not submit BIOS dumps, commercial ROMs, private saves or unauthorized assets. Contributions are licensed under [MPL-2.0](LICENSE).
