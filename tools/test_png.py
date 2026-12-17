# SPDX-License-Identifier: MPL-2.0
"""Check CLI PNG screenshots and the Lua image API using only the standard library."""

import argparse
import binascii
import struct
import subprocess
import zlib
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


def ereader_rom():
    rom = bytearray(0x200)
    struct.pack_into("<I", rom, 0, 0xEAFFFFFE)  # B self
    rom[0xAC:0xB0] = b"PEAJ"  # e-Reader cartridge ID
    return bytes(rom)


def decode_png(data):
    """Decode a non-interlaced 8-bit RGB/RGBA PNG; checks CRC, zlib and filters."""
    assert data[:8] == b"\x89PNG\r\n\x1a\n", "not a PNG"
    pos = 8
    idat = bytearray()
    width = height = channels = 0
    color_type = -1
    palette = None
    while pos < len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        kind = data[pos + 4 : pos + 8]
        body = data[pos + 8 : pos + 8 + length]
        crc = struct.unpack(">I", data[pos + 8 + length : pos + 12 + length])[0]
        assert crc == (binascii.crc32(kind + body) & 0xFFFFFFFF), f"bad CRC in {kind!r}"
        if kind == b"IHDR":
            width, height, depth, color, comp, filt, interlace = struct.unpack(
                ">IIBBBBB", body
            )
            assert depth == 8 and interlace == 0 and comp == 0 and filt == 0
            channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[color]
            color_type = color
        elif kind == b"PLTE":
            palette = [tuple(body[i : i + 3]) for i in range(0, len(body), 3)]
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
        pos += 12 + length
    assert width and height and channels, "missing IHDR/IDAT"
    raw = zlib.decompress(bytes(idat))
    stride = width * channels
    expected = height * (stride + 1)
    assert len(raw) == expected, (len(raw), expected)
    rows = []
    prev = bytes(stride)
    for y in range(height):
        base = y * (stride + 1)
        filter_type = raw[base]
        row = bytearray(raw[base + 1 : base + 1 + stride])
        for i in range(stride):
            left = row[i - channels] if i >= channels else 0
            up = prev[i]
            up_left = prev[i - channels] if i >= channels else 0
            if filter_type == 0:
                pred = 0
            elif filter_type == 1:
                pred = left
            elif filter_type == 2:
                pred = up
            elif filter_type == 3:
                pred = (left + up) // 2
            elif filter_type == 4:
                p = left + up - up_left
                pa, pb, pc = abs(p - left), abs(p - up), abs(p - up_left)
                pred = (
                    left if (pa <= pb and pa <= pc) else (up if pb <= pc else up_left)
                )
            else:
                raise AssertionError(f"bad filter {filter_type}")
            row[i] = (row[i] + pred) & 0xFF
        rows.append(bytes(row))
        prev = bytes(row)
    pixels = b"".join(rows)
    if color_type == 2:
        return width, height, "rgb", pixels
    if color_type == 6:
        return width, height, "rgba", pixels
    if color_type == 0:
        rgb = bytearray()
        for value in pixels:
            rgb += bytes((value, value, value))
        return width, height, "rgb", bytes(rgb)
    if color_type == 3:
        assert palette is not None, "palette PNG missing PLTE"
        rgb = bytearray()
        for index in pixels:
            rgb += bytes(palette[index])
        return width, height, "rgb", bytes(rgb)
    assert color_type == 4
    rgb = bytearray()
    for i in range(0, len(pixels), 2):
        rgb += bytes((pixels[i], pixels[i], pixels[i]))
    return width, height, "rgb", bytes(rgb)


def parse_ppm(data):
    assert data.startswith(b"P6\n")
    header, rest = data.split(b"\n255\n", 1)
    width, height = map(int, header[3:].split())
    assert len(rest) == width * height * 3
    return width, height, rest


def lua_path(path):
    return str(path.resolve()).replace("\\", "/")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--miyu", type=Path, default=MIYU)
    args = parser.parse_args()
    miyu = str(args.miyu.resolve())
    with workspace_tempdir("png-") as root:
        gba_rom = root / "red.gba"
        gba_rom.write_bytes(gba_red_rom())
        gb_rom = root / "loop.gb"
        gb_rom.write_bytes(gb_loop_rom())

        # CLI: .png positional output is a lossless RGB screenshot; PPM is unchanged.
        png_out = root / "frame.png"
        ppm_out = root / "frame.ppm"
        subprocess.run(
            [miyu, "gba", str(gba_rom), "2", str(png_out)], check=True, timeout=60
        )
        subprocess.run(
            [miyu, "gba", str(gba_rom), "2", str(ppm_out)], check=True, timeout=60
        )
        width, height, mode, rgb = decode_png(png_out.read_bytes())
        assert (width, height, mode) == (240, 160, "rgb"), (width, height, mode)
        assert rgb[0] > 200 and rgb[1] < 40 and rgb[2] < 40, tuple(rgb[:3])
        assert parse_ppm(ppm_out.read_bytes()) == (width, height, rgb)
        gb_png = root / "gb.png"
        subprocess.run(
            [miyu, "gb", str(gb_rom), "1", str(gb_png)], check=True, timeout=60
        )
        gw, gh, _, _ = decode_png(gb_png.read_bytes())
        assert (gw, gh) == (160, 144), (gw, gh)
        print("CLI PNG screenshots (GBA/GB, lossless vs PPM): OK")

        # e-Reader packaging: raw card -> PNG -> scan back -> PNG, plus scale/margin.
        ereader = root / "ereader.gba"
        ereader.write_bytes(ereader_rom())
        raw_card = root / "card.bin"
        raw_card.write_bytes(bytes((i * 41 + i // 3 + 7) & 0xFF for i in range(1308)))
        card_png = root / "card.png"
        card_back = root / "card-back.png"
        subprocess.run(
            [
                miyu,
                "--card",
                str(raw_card),
                "--card-out",
                str(card_png),
                "gba",
                str(ereader),
                "1",
            ],
            check=True,
            timeout=60,
        )
        cw, ch, cmode, crgb = decode_png(card_png.read_bytes())
        assert (cw, ch, cmode) == (992, 40, "rgb"), (cw, ch, cmode)
        assert set(crgb) <= {0, 255}, "card PNG is not strictly black/white"
        ink = sum(1 for value in crgb if value == 0)
        assert 0 < ink < cw * ch, ink
        subprocess.run(
            [
                miyu,
                "--card",
                str(card_png),
                "--card-out",
                str(card_back),
                "gba",
                str(ereader),
                "1",
            ],
            check=True,
            timeout=60,
        )
        assert decode_png(card_back.read_bytes())[3] == crgb, (
            "PNG card scan changed the dot pattern"
        )
        big_png = root / "card-big.png"
        subprocess.run(
            [
                miyu,
                "--card",
                str(raw_card),
                "--card-scale",
                "2",
                "--card-margin",
                "5",
                "--card-out",
                str(big_png),
                "gba",
                str(ereader),
                "1",
            ],
            check=True,
            timeout=60,
        )
        bw, bh, bmode, brgb = decode_png(big_png.read_bytes())
        assert (bw, bh, bmode) == (992 * 2 + 10, 40 * 2 + 10, "rgb"), (bw, bh, bmode)
        assert brgb[0:3] == b"\xff\xff\xff"  # white margin
        for y in range(40):
            for x in range(992):
                src = (y * 992 + x) * 3
                dst = ((5 + y * 2) * bw + 5 + x * 2) * 3
                assert brgb[dst : dst + 3] == crgb[src : src + 3], (x, y)
        no_card = subprocess.run(
            [miyu, "--card-out", str(root / "none.png"), "gba", str(ereader), "1"],
            check=False,
            capture_output=True,
            text=True,
            timeout=60,
        )
        assert no_card.returncode != 0 and "CardOutRequiresCard" in no_card.stderr, (
            no_card.stderr
        )
        print(
            "e-Reader PNG packaging (raw/PNG round trip, scale/margin, option guard): OK"
        )

        # Lua image API: construct/edit/crop/copy, raw and PNG round trips, save and screenshot.
        lua_saved = root / "lua-image.png"
        lua_shot = root / "lua-shot.png"
        lua_frame = root / "lua-frame.png"
        script = root / "image_test.lua"
        script.write_text(
            "".join(
                [
                    (
                        "local img = image.new(3, 2, 10, 20, 30, 40)\n"
                        "assert(img.width == 3 and img.height == 2)\n"
                        "local r, g, b, a = img:getPixel(1, 1)\n"
                        "assert(r == 10 and g == 20 and b == 30 and a == 40)\n"
                        "img:setPixel(1, 1, 200, 150, 100)\n"
                        "r, g, b, a = img:getPixel(1, 1)\n"
                        "assert(r == 200 and g == 150 and b == 100 and a == 255)\n"
                        "local rgba = img:toRgba()\n"
                        "assert(#rgba == 24 and string.byte(rgba, 1) == 10 and string.byte(rgba, 17) == 200 and string.byte(rgba, 20) == 255)\n"
                        "local rgb = img:toRgb24()\n"
                        "assert(#rgb == 18 and string.byte(rgb, 13) == 200)\n"
                        "local copy = img:copy()\n"
                        "copy:setPixel(0, 0, 1, 2, 3, 4)\n"
                        "assert(select(1, img:getPixel(0, 0)) == 10 and select(1, copy:getPixel(0, 0)) == 1)\n"
                        "local crop = img:crop(1, 0, 2, 2)\n"
                        "assert(crop.width == 2 and crop.height == 2)\n"
                        "r, g, b, a = crop:getPixel(0, 1)\n"
                        "assert(r == 200 and g == 150 and b == 100 and a == 255)\n"
                        "local png = img:toPng()\n"
                        "local back = image.fromPng(png)\n"
                        "assert(back.width == 3 and back.height == 2)\n"
                        "r, g, b, a = back:getPixel(1, 1)\n"
                        "assert(r == 200 and g == 150 and b == 100 and a == 255)\n"
                        "local raw = image.fromRgba(1, 1, string.char(9, 8, 7, 6))\n"
                        "r, g, b, a = raw:getPixel(0, 0)\n"
                        "assert(r == 9 and g == 8 and b == 7 and a == 6)\n"
                        "local rgb_img = image.fromRgb24(1, 1, string.char(4, 5, 6))\n"
                        "rgb_img:fill(33, 44, 55)\n"
                        "r, g, b, a = rgb_img:getPixel(0, 0)\n"
                        "assert(r == 33 and g == 44 and b == 55 and a == 255)\n"
                        f"assert(img:savePng('{lua_path(lua_saved)}'))\n"
                    ),
                    (
                        "emu:runFrame()\n"
                        "local shot = emu:screenshot()\n"
                        "assert(shot.width == 240 and shot.height == 160)\n"
                        "r, g, b, a = shot:getPixel(0, 0)\n"
                        "assert(r > 200 and g < 40 and b < 40 and a == 255)\n"
                        "local shot_png = shot:toPng()\n"
                        "local shot_back = image.fromPng(shot_png)\n"
                        "assert(shot_back.width == 240 and shot_back.height == 160)\n"
                        f"assert(shot:savePng('{lua_path(lua_shot)}'))\n"
                    ),
                    (
                        "assert(not pcall(function() img:getPixel(3, 0) end))\n"
                        "assert(not pcall(function() img:crop(2, 1, 2, 1) end))\n"
                        "assert(not pcall(image.fromPng, 'not png'))\n"
                        "assert(not pcall(image.new, 0, 4))\n"
                        "assert(not pcall(function() img:setPixel(0, 0, 300, 0, 0) end))\n"
                        "assert(not pcall(function() image.fromRgba(1, 1, 'bad') end))\n"
                        "print('LUA_IMAGE_OK')\n"
                    ),
                ]
            ),
            encoding="utf-8",
        )
        result = subprocess.run(
            [miyu, "--script", str(script), "gba", str(gba_rom), "1", str(lua_frame)],
            check=True,
            timeout=60,
            capture_output=True,
            text=True,
        )
        assert "LUA_IMAGE_OK" in result.stdout, result.stdout + result.stderr
        lw, lh, lmode, lrgba = decode_png(lua_saved.read_bytes())
        assert (lw, lh, lmode) == (3, 2, "rgba"), (lw, lh, lmode)
        assert lrgba == bytes((10, 20, 30, 40)) * 4 + bytes(
            (200, 150, 100, 255)
        ) + bytes((10, 20, 30, 40)), tuple(lrgba)
        sw, sh, smode, srgba = decode_png(lua_shot.read_bytes())
        assert (sw, sh, smode) == (240, 160, "rgba"), (sw, sh, smode)
        srgb = bytes(srgba[i] for i in range(len(srgba)) if i % 4 != 3)
        assert srgb[0] > 200 and srgb[1] < 40 and srgb[2] < 40, tuple(srgb[:3])
        fw, fh, fmode, frgb = decode_png(lua_frame.read_bytes())
        assert (fw, fh, fmode) == (240, 160, "rgb"), (fw, fh, fmode)
        assert frgb == srgb, "Lua screenshot differs from CLI PNG of the same frame"
        print(
            "Lua image API (construct/edit/crop/copy/raw/PNG/save/emu:screenshot): OK"
        )


if __name__ == "__main__":
    main()
