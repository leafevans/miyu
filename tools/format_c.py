#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Check or apply clang-format to C/C++ sources and headers."""

import argparse
import difflib
import os
import shutil
import subprocess
import sys
from pathlib import Path

from common import ROOT

SUFFIXES = {".c", ".h", ".cc", ".cpp", ".hpp"}
SKIP_PREFIXES = ("vendor/", ".cache/", ".zig-cache/", "zig-out/")


def find_clang_format():
    configured = os.environ.get("CLANG_FORMAT")
    if configured:
        if Path(configured).is_file() or shutil.which(configured):
            return configured
        raise SystemExit(f"CLANG_FORMAT not found: {configured}")
    tool = shutil.which("clang-format")
    if not tool:
        raise SystemExit(
            "clang-format not found; install LLVM/clang-format or set CLANG_FORMAT"
        )
    return tool


def target_files(explicit):
    if explicit:
        paths = []
        for name in explicit:
            path = Path(name)
            if not path.is_absolute():
                path = (ROOT / path).resolve()
            if not path.is_file():
                raise SystemExit(f"C file not found: {name}")
            paths.append(path)
        return paths
    output = subprocess.check_output(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard"],
        cwd=ROOT,
        text=True,
        encoding="utf-8",
    )
    paths = []
    for entry in output.splitlines():
        if entry.startswith(SKIP_PREFIXES) or Path(entry).suffix not in SUFFIXES:
            continue
        path = ROOT / entry
        if path.is_file():
            paths.append(path)
    return paths


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check", action="store_true", help="fail if any C file is unformatted"
    )
    parser.add_argument(
        "files", nargs="*", help="optional C/C++ files; default: tracked files"
    )
    args = parser.parse_args()
    tool = find_clang_format()
    files = target_files(args.files)
    changed = []
    for path in files:
        relative = path.relative_to(ROOT).as_posix()
        before = path.read_text(encoding="utf-8")
        result = subprocess.run(
            [tool, "--style=file", relative],
            cwd=ROOT,
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        if result.returncode != 0:
            sys.stderr.write(result.stderr)
            raise SystemExit(f"clang-format failed for {relative}")
        after = result.stdout
        if before == after:
            continue
        changed.append(relative)
        if args.check:
            sys.stderr.write(
                "".join(
                    difflib.unified_diff(
                        before.splitlines(True),
                        after.splitlines(True),
                        fromfile=relative,
                        tofile=relative + " (clang-format)",
                    )
                )
            )
        else:
            path.write_text(after, encoding="utf-8", newline="")
            print(f"formatted: {relative}")
    if args.check and changed:
        raise SystemExit(
            f"{len(changed)} C file(s) need clang-format; run python tools/format_c.py"
        )
    print(f"C formatting: OK ({len(files)} files)")


if __name__ == "__main__":
    main()
