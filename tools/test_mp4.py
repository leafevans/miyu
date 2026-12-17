# SPDX-License-Identifier: MPL-2.0
"""Check optional MP4 recording through the CLI; skips when no external encoder is available."""

import argparse
import os
import shutil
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


def gb_loop_rom():
    rom = bytearray(0x8000)
    rom[0x100:0x102] = b"\x18\xfe"  # JR $
    return bytes(rom)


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

    with workspace_tempdir("mp4-") as root:
        rom = root / "rom.gba"
        rom.write_bytes(gba_red_rom())
        clip = root / "clip.mp4"
        env = dict(os.environ, MIYU_ENCODER=encoder)
        subprocess.run(
            [
                miyu,
                "--mp4",
                str(clip),
                "--mp4-preset",
                "fast",
                "--mp4-crf",
                "24",
                "--mp4-audio-bitrate",
                "160",
                "gba",
                str(rom),
                "2",
            ],
            env=env,
            check=True,
            timeout=120,
        )
        data = clip.read_bytes()
        if data[4:8] != b"ftyp" or b"avc1" not in data or b"mp4a" not in data:
            raise AssertionError("output is not an H.264/AAC MP4")

        info = subprocess.run(
            [encoder, "-hide_banner", "-i", str(clip)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        stream_lines = [
            line
            for line in info.stderr.splitlines()
            if "Video:" in line or "Audio:" in line
        ]
        joined = "\n".join(stream_lines)
        for needle in ("h264", "aac", "240x160", "48000 Hz", "stereo"):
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

        for model, width, height in (
            ("gb", 160, 144),
            ("gbc", 160, 144),
            ("sgb", 256, 224),
        ):
            family_rom = root / f"{model}.gb"
            family_rom.write_bytes(gb_loop_rom())
            family_clip = root / f"{model}.mp4"
            subprocess.run(
                [miyu, "--mp4", str(family_clip), model, str(family_rom), "2"],
                env=env,
                check=True,
                timeout=120,
            )
            frames = subprocess.run(
                [
                    encoder,
                    "-v",
                    "error",
                    "-i",
                    str(family_clip),
                    "-map",
                    "0:v:0",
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
            if len(frames) != 2 * width * height * 3:
                raise AssertionError(
                    f"{model}: expected two {width}x{height} RGB24 frames, got {len(frames)} bytes"
                )

        missing = root / "missing.mp4"
        bad_env = dict(os.environ, MIYU_ENCODER="miyu-no-such-encoder-xyz")
        failed = subprocess.run(
            [miyu, "--mp4", str(missing), "gba", str(rom), "1"],
            env=bad_env,
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        if failed.returncode == 0 or "MP4 encoder not found" not in failed.stderr:
            raise AssertionError(
                f"missing encoder was not reported clearly: {failed.stderr.strip()}"
            )
        if list(root.glob("missing.mp4*")):
            raise AssertionError("temp/output files left after missing-encoder failure")
        print(
            "MP4 H.264/AAC recording, tuning flags, GB/GBC/SGB sizes and fallback: OK"
        )


if __name__ == "__main__":
    main()
