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

- `src/core.zig`, `src/state.zig` and `src/root.zig` are the public machine API, snapshot format and package exports.
- `src/gb.zig` is the GB/GBC bus facade; its peripheral state lives in `src/gb/` (`timer`, `serial`, `dma`, `io`, `rtc`, `video`, `sgb`) and its bus tests in `src/gb/tests.zig`. `src/gba.zig` is the GBA bus facade; its hardware blocks live in `src/gba/`, with bus/PPU regression tests in `src/gba/tests.zig`.
- `src/cpu/` holds the SM83 and ARM7TDMI cores. `src/audio.zig` is the shared PSG/APU engine used by the GB APU and GBA PSG/Direct Sound.
- `src/cartridge/` holds cartridge mappers and devices (camera, clock mapper, GBC MBC7, Printer, shared GBA GPIO). `src/format/` holds file formats: ROM patches and battery-save exchange containers.
- `src/features/` contains host-facing features, `src/cli/` argument parsing (`options.zig`), runners and benchmark anchors (`bench.zig`), and `src/tests/` cross-module regression tests.
- `tools/` contains Python validation scripts: CI battery/save/exchange checks, ROM-suite runners, and optional Pillow/mGBA reference comparisons. The index and dependency notes live in [tools/README.md](tools/README.md); scripts share paths through `tools/common.py`.
- `src/core.zig` owns the machine API. Hardware, CPU and state code must not import `features/` or the CLI.
- `src/features/` builds on the machine API. Import siblings directly, not through `src/root.zig`.
- `src/root.zig` exports the full package. Keep host I/O in `src/cli/` and cross-module tests in `src/tests/`.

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
