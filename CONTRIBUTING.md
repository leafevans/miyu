# Contributing

Use Zig 0.17.1. Run these checks from the repository root:

```sh
zig fmt --check build.zig build.zig.zon src
zig build
zig build test
zig build test -Doptimize=ReleaseFast
```

## Zig style

- Follow `zig fmt`. Separate functions with a blank line.
- Use `PascalCase` for types, `camelCase` for functions and `snake_case` for fields and variables.
- Document ownership and errors on public APIs. Keep comments in English and explain hardware quirks.

## Pull requests

- Keep each PR focused. Use [Conventional Commits](https://www.conventionalcommits.org/), e.g. `fix(gb): preserve the timer divider on reload`.
- Include a minimal regression test for hardware changes. Cite the hardware reference or upstream behavior, including known approximations.
- For performance claims, report the workload, host, build mode and before/after measurements.
- Record user-visible changes under Unreleased in [CHANGELOG.md](CHANGELOG.md).
- Use `// SPDX-License-Identifier: MPL-2.0` in Zig sources. Preserve applicable notices and document external material in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- Do not submit BIOS dumps, commercial ROMs, private saves or unauthorized assets. Contributions are licensed under [MPL-2.0](LICENSE).
