# SPDX-License-Identifier: MPL-2.0
"""Check optional WebM recording through the CLI; skips when no external encoder is available."""

import argparse
import os
import shutil
import subprocess
from pathlib import Path

from common import MIYU, workspace_tempdir
from test_mp4 import gba_red_rom


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--miyu", type=Path, default=MIYU)
    parser.add_argument("--encoder", type=Path, default=None)
    args = parser.parse_args()
    encoder = args.encoder or os.environ.get("MIYU_ENCODER") or shutil.which("ffmpeg")
    if not encoder:
        print("SKIP: set MIYU_ENCODER or put an ffmpeg-compatible encoder on PATH")
        return
    encoder = str(Path(encoder).resolve())
    miyu = str(args.miyu.resolve())

    with workspace_tempdir("webm-") as root:
        rom = root / "rom.gba"
        rom.write_bytes(gba_red_rom())
        clip = root / "clip.webm"
        env = dict(os.environ, MIYU_ENCODER=encoder)
        subprocess.run(
            [
                miyu,
                "--webm",
                str(clip),
                "--webm-crf",
                "36",
                "--webm-cpu-used",
                "4",
                "--webm-audio-bitrate",
                "128",
                "gba",
                str(rom),
                "2",
            ],
            env=env,
            check=True,
            timeout=120,
        )
        data = clip.read_bytes()
        if data[:4] != b"\x1a\x45\xdf\xa3":
            raise AssertionError("output is not an EBML/WebM file")

        info = subprocess.run(
            [encoder, "-hide_banner", "-i", str(clip)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        joined = "\n".join(
            line
            for line in info.stderr.splitlines()
            if "Video:" in line or "Audio:" in line
        )
        for needle in ("vp9", "opus", "240x160", "48000 Hz", "stereo"):
            if needle not in joined:
                raise AssertionError(f"missing {needle!r} in stream info:\n{joined}")

        video = subprocess.run(
            [
                encoder,
                "-v",
                "error",
                "-i",
                str(clip),
                "-map",
                "0:v:0",
                "-vsync",
                "0",
                "-f",
                "rawvideo",
                "-pix_fmt",
                "rgb24",
                "-",
            ],
            capture_output=True,
            timeout=60,
            check=False,
        ).stdout
        if len(video) != 2 * 240 * 160 * 3:
            raise AssertionError(
                f"expected two decoded 240x160 RGB24 frames, got {len(video)} bytes"
            )
        if not (video[0] > 200 and video[1] < 40 and video[2] < 40):
            raise AssertionError(f"decoded frame is not red: {tuple(video[:3])}")

        audio = subprocess.run(
            [
                encoder,
                "-v",
                "error",
                "-i",
                str(clip),
                "-map",
                "0:a:0",
                "-f",
                "s16le",
                "-ac",
                "2",
                "-ar",
                "48000",
                "-",
            ],
            capture_output=True,
            timeout=60,
            check=False,
        ).stdout
        if len(audio) == 0 or len(audio) % 4 != 0:
            raise AssertionError(
                f"decoded audio is not stereo s16le: {len(audio)} bytes"
            )

        missing = root / "missing.webm"
        bad_env = dict(os.environ, MIYU_ENCODER="miyu-no-such-encoder-xyz")
        failed = subprocess.run(
            [miyu, "--webm", str(missing), "gba", str(rom), "1"],
            env=bad_env,
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        if failed.returncode == 0 or "WebM encoder not found" not in failed.stderr:
            raise AssertionError(
                f"missing encoder was not reported clearly: {failed.stderr.strip()}"
            )
        if list(root.glob("missing.webm*")):
            raise AssertionError("temp/output files left after missing-encoder failure")
        print("WebM VP9/Opus recording with audio, tuning flags and fallback: OK")


if __name__ == "__main__":
    main()
