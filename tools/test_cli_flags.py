# SPDX-License-Identifier: MPL-2.0
"""Check CLI --version, logger flags, --frameskip, portable config-directory INI defaults and snapshot v3."""

import argparse
import os
import struct
import subprocess
from pathlib import Path

from common import MIYU, workspace_tempdir


def gba_red_rom():
    # Clear forced blank and set palette[0] to red, then loop.
    code = [
        0xE3A00301,
        0xE3A03000,
        0xE1C030B0,
        0xE3A01405,
        0xE3A0201F,
        0xE1C120B0,
        0xEAFFFFFE,
    ]
    body = b"".join(struct.pack("<I", word) for word in code)
    return body + bytes(0x200 - len(body))


_BASE_ENV = None


def run(miyu, args, **kwargs):
    if kwargs.get("env") is None:
        kwargs.pop("env", None)
        if _BASE_ENV is not None:
            kwargs["env"] = _BASE_ENV
    return subprocess.run(
        [miyu, *args],
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
        **kwargs,
    )


def main():
    global _BASE_ENV
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--miyu", type=Path, default=MIYU)
    args = parser.parse_args()
    miyu = str(args.miyu.resolve())
    with workspace_tempdir("cli-flags-") as root:
        # Keep tests independent of any real user/portable miyu.ini.
        base_env = dict(os.environ)
        for key in ("MIYU_HOME", "MIYU_CONFIG_DIR", "MIYU_DATA_DIR", "MIYU_CACHE_DIR"):
            base_env.pop(key, None)
        empty_cfg = root / "empty-config"
        empty_cfg.mkdir()
        base_env["MIYU_CONFIG_DIR"] = str(empty_cfg)
        _BASE_ENV = base_env
        rom = root / "red.gba"
        rom.write_bytes(gba_red_rom())
        rom_arg = str(rom)

        # --version is standalone, writes stdout, needs no ROM and creates no log noise.
        version = run(miyu, ["--version"])
        assert version.returncode == 0, version.stderr
        assert version.stdout.startswith("miyu ") and version.stdout.endswith("\n"), (
            repr(version.stdout)
        )
        assert len(version.stdout.strip().split()) == 2, repr(version.stdout)
        assert version.stderr == "", repr(version.stderr)
        extra = run(miyu, ["--version", "gba", rom_arg])
        assert extra.returncode != 0 and "InvalidArguments" in extra.stderr, (
            extra.stderr
        )
        print("CLI --version: OK")

        # Default logger level is info; error/warn suppress info; debug adds diagnostics; trace is accepted.
        default = run(miyu, ["gba", rom_arg, "1"])
        assert default.returncode == 0, default.stderr
        assert "info: cli: gba 240x160 frames=1" in default.stderr, repr(default.stderr)
        for level in ("error", "warn", "err", "warning"):
            quiet = run(miyu, ["--log-level", level, "gba", rom_arg, "1"])
            assert quiet.returncode == 0, quiet.stderr
            assert "frames=" not in quiet.stderr and "info:" not in quiet.stderr, repr(
                quiet.stderr
            )
            assert quiet.stderr == "", repr(quiet.stderr)
        debug = run(miyu, ["--debug", "gba", rom_arg, "1"])
        assert debug.returncode == 0, debug.stderr
        assert "debug: cli: run: model=gba" in debug.stderr, repr(debug.stderr)
        assert "info: cli: gba 240x160 frames=1" in debug.stderr, repr(debug.stderr)
        trace = run(miyu, ["--log-level", "trace", "gba", rom_arg, "1"])
        assert trace.returncode == 0 and "debug: cli: run:" in trace.stderr, (
            trace.stderr
        )
        bad_level = run(miyu, ["--log-level", "loud", "gba", rom_arg, "1"])
        assert bad_level.returncode != 0 and "InvalidLogLevel" in bad_level.stderr, (
            bad_level.stderr
        )
        conflict = run(miyu, ["--debug", "--log-level", "info", "gba", rom_arg, "1"])
        assert conflict.returncode != 0 and "ConflictingLogLevels" in conflict.stderr, (
            conflict.stderr
        )
        print("CLI logger levels and --debug: OK")

        # --frameskip advances warmup frames outside input/capture/script callbacks; frameCounter shifts by N.
        script = root / "count.lua"
        script.write_text(
            "local n = 0\n"
            "function on_frame()\n"
            "  n = n + 1\n"
            "  print('FRAME', n, emu:frameCounter())\n"
            "end\n",
            encoding="utf-8",
        )

        def counters(skip, *extra, env=None):
            cmd = ["--script", str(script)]
            if skip:
                cmd += ["--frameskip", str(skip)]
            cmd += list(extra) + ["gba", rom_arg, "2"]
            result = run(miyu, cmd, env=env)
            assert result.returncode == 0, result.stderr
            frames = []
            for line in result.stdout.splitlines():
                parts = line.split()
                if parts and parts[0] == "FRAME":
                    assert len(parts) == 3, line
                    frames.append((int(parts[1]), int(parts[2])))
            assert [n for n, _ in frames] == [1, 2], result.stdout
            return [counter for _, counter in frames], result

        plain, _ = counters(0)
        skipped, debug_skip = counters(3, "--debug")
        assert [b - a for a, b in zip(plain, skipped)] == [3, 3], (plain, skipped)
        assert skipped[1] - skipped[0] == 1 and plain[1] - plain[0] == 1, (
            plain,
            skipped,
        )
        assert (
            "debug: cli: frameskip: advancing 3 warmup frames" in debug_skip.stderr
        ), debug_skip.stderr
        bad_skip = run(miyu, ["--frameskip", "nope", "gba", rom_arg, "1"])
        assert bad_skip.returncode != 0 and "InvalidFrameskip" in bad_skip.stderr, (
            bad_skip.stderr
        )
        print("CLI --frameskip warmup and validation: OK")

        # Portable directories: MIYU_CONFIG_DIR/miyu.ini and MIYU_HOME/config/miyu.ini.
        cfg_dir = root / "cfg"
        cfg_dir.mkdir()
        (cfg_dir / "miyu.ini").write_text(
            "[miyu]\nlog_level = error\nframeskip = 2\n", encoding="utf-8"
        )
        cfg_env = dict(base_env, MIYU_CONFIG_DIR=str(cfg_dir))
        configured, cfg_result = counters(0, env=cfg_env)
        assert [b - a for a, b in zip(plain, configured)] == [2, 2], (
            plain,
            configured,
        )
        assert cfg_result.stderr == "", repr(cfg_result.stderr)
        # Explicit CLI flags win over INI defaults.
        explicit_log, explicit_log_result = counters(
            0, "--log-level", "info", env=cfg_env
        )
        assert [b - a for a, b in zip(plain, explicit_log)] == [2, 2]
        assert "info: cli: gba 240x160 frames=2" in explicit_log_result.stderr, (
            explicit_log_result.stderr
        )
        no_skip, _ = counters(0, "--frameskip", "0", env=cfg_env)
        assert no_skip == plain, (plain, no_skip)
        debug_override, debug_override_result = counters(0, "--debug", env=cfg_env)
        assert [b - a for a, b in zip(plain, debug_override)] == [2, 2]
        assert (
            "debug: cli: frameskip: advancing 2 warmup frames"
            in debug_override_result.stderr
        ), debug_override_result.stderr
        # Explicit --config FILE beats directory discovery.
        explicit_cfg = root / "explicit.ini"
        explicit_cfg.write_text(
            "[miyu]\nframeskip = 1\nlog_level = error\n", encoding="utf-8"
        )
        explicit_file, explicit_file_result = counters(
            0, "--config", str(explicit_cfg), env=cfg_env
        )
        assert [b - a for a, b in zip(plain, explicit_file)] == [1, 1], (
            plain,
            explicit_file,
        )
        assert explicit_file_result.stderr == "", repr(explicit_file_result.stderr)
        # MIYU_HOME uses <root>/config/miyu.ini when MIYU_CONFIG_DIR is absent.
        portable = root / "portable"
        (portable / "config").mkdir(parents=True)
        (portable / "config" / "miyu.ini").write_text(
            "[miyu]\nlog_level = error\nframeskip = 1\n", encoding="utf-8"
        )
        home_env = dict(base_env)
        home_env.pop("MIYU_CONFIG_DIR", None)
        home_env["MIYU_HOME"] = str(portable)
        home_frames, home_result = counters(0, env=home_env)
        assert [b - a for a, b in zip(plain, home_frames)] == [1, 1], (
            plain,
            home_frames,
        )
        assert home_result.stderr == "", repr(home_result.stderr)
        # Invalid discovered INI fails clearly.
        bad_dir = root / "bad-config"
        bad_dir.mkdir()
        (bad_dir / "miyu.ini").write_text(
            "[miyu]\nlog_level = loud\n", encoding="utf-8"
        )
        bad_cfg = run(
            miyu,
            ["gba", rom_arg, "1"],
            env=dict(base_env, MIYU_CONFIG_DIR=str(bad_dir)),
        )
        assert bad_cfg.returncode != 0 and "InvalidConfigValue" in bad_cfg.stderr, (
            bad_cfg.stderr
        )
        print("Config directories and [miyu] INI defaults: OK")

        # Snapshot files use MIYU format v3; unsupported (v0) versions are rejected.
        state_path = root / "state.bin"
        saved = run(miyu, ["--state-out", str(state_path), "gba", rom_arg, "2"])
        assert saved.returncode == 0 and state_path.exists(), saved.stderr
        payload = state_path.read_bytes()
        assert payload[:4] == b"MIYU" and int.from_bytes(payload[4:6], "little") == 3
        restored = run(miyu, ["--state-in", str(state_path), "gba", rom_arg, "1"])
        assert restored.returncode == 0, restored.stderr
        old_state = bytearray(payload)
        old_state[4:6] = (0).to_bytes(2, "little")
        old_path = root / "old-state.bin"
        old_path.write_bytes(old_state)
        rejected = run(miyu, ["--state-in", str(old_path), "gba", rom_arg, "1"])
        assert (
            rejected.returncode != 0 and "UnsupportedStateVersion" in rejected.stderr
        ), rejected.stderr
        print("CLI snapshot v3 round trip and old-version rejection: OK")

        # Explicit save sources suppress competing ROM-adjacent sidecars, so a
        # stale rom.sav cannot break --state-in and a rom.state cannot override
        # an explicit --save battery image.
        bad_save = root / "red.sav"
        bad_save.write_bytes(b"\x00" * 100)  # wrong battery size if auto-loaded
        with_sav = run(miyu, ["--state-in", str(state_path), "gba", rom_arg, "1"])
        assert with_sav.returncode == 0, with_sav.stderr
        bad_state = root / "red.state"
        bad_state.write_bytes(b"not a snapshot")
        explicit_save = run(
            miyu, ["--save", str(root / "explicit.sav"), "gba", rom_arg, "1"]
        )
        assert explicit_save.returncode == 0, explicit_save.stderr
        assert (root / "explicit.sav").exists()
        bad_save.unlink()
        bad_state.unlink()
        print("CLI sidecars do not override explicit save sources: OK")

        # GBA --input steps to the event's preceding VBlank, but must still
        # record/callback every earlier full frame (AVI frame count regression).
        def avi_total_frames(path):
            data = Path(path).read_bytes()
            at = data.index(b"avih")
            return struct.unpack_from("<I", data, at + 8 + 16)[0]

        plain_avi = root / "plain.avi"
        input_avi = root / "input.avi"
        plain_result = run(miyu, ["--avi", str(plain_avi), "gba", rom_arg, "5"])
        assert plain_result.returncode == 0, plain_result.stderr
        input_result = run(
            miyu,
            ["--avi", str(input_avi), "--input", "3:1", "gba", rom_arg, "5"],
        )
        assert input_result.returncode == 0, input_result.stderr
        assert avi_total_frames(plain_avi) == 5, avi_total_frames(plain_avi)
        assert avi_total_frames(input_avi) == 5, avi_total_frames(input_avi)
        print("CLI GBA --input keeps all captured frames: OK")


if __name__ == "__main__":
    main()
