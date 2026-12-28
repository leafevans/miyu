// SPDX-License-Identifier: MPL-2.0
//! Small zero-dependency PNG codec for host-side images: screenshots, e-Reader
//! card scans, future Lua image APIs. Decodes non-interlaced 8-bit PNGs
//! (grayscale, RGB, palette, gray+alpha, RGBA) to RGBA8; encodes RGB/RGBA8
//! with standard zlib-compressed IDAT chunks.
const std = @import("std");
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;

/// The eight-byte PNG signature.
pub const signature = [8]u8{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a };
/// Upper bound for decoded pixels, protecting callers from absurd IHDR sizes.
pub const max_pixels: u64 = 16 * 1024 * 1024;

/// Pixel layout accepted by `encode`.
pub const Color = enum { rgb, rgba };

/// A decoded RGBA8 image. `pixels` is row-major, four bytes per pixel.
pub const Image = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    pixels: []u8,

    /// Releases the decoded pixel buffer and invalidates the image.
    pub fn deinit(self: *Image) void {
        self.allocator.free(self.pixels);
        self.* = undefined;
    }

    /// Expands the image to packed RGB24 (`Frame.rgb24`-compatible ordering).
    pub fn rgb24(self: *const Image, out: []u8) !void {
        const count = @as(usize, self.width) * self.height;
        if (out.len != count * 3) return error.InvalidImage;
        for (0..count) |i| {
            out[i * 3] = self.pixels[i * 4];
            out[i * 3 + 1] = self.pixels[i * 4 + 1];
            out[i * 3 + 2] = self.pixels[i * 4 + 2];
        }
    }

    /// Converts to one luminance byte per pixel (0 black .. 255 white),
    /// compositing alpha over a white page. e-Reader scans are printed dots on
    /// paper, so transparent pixels become white, not black.
    pub fn luminance(self: *const Image, out: []u8) !void {
        const count = @as(usize, self.width) * self.height;
        if (out.len != count) return error.InvalidImage;
        for (0..count) |i| {
            const r: u32 = self.pixels[i * 4];
            const g: u32 = self.pixels[i * 4 + 1];
            const b: u32 = self.pixels[i * 4 + 2];
            const a: u32 = self.pixels[i * 4 + 3];
            const luma: u32 = (r * 77 + g * 150 + b * 29 + 128) >> 8;
            out[i] = @intCast((luma * a + 255 * (255 - a) + 127) / 255);
        }
    }
};

/// Returns whether `data` starts with the PNG signature.
pub fn isPng(data: []const u8) bool {
    return data.len >= signature.len and std.mem.eql(u8, data[0..signature.len], &signature);
}

const Header = struct {
    width: u32,
    height: u32,
    color_type: u8,
};

/// Decodes `data` into RGBA8. Supported: non-interlaced 8-bit grayscale, RGB,
/// palette, gray+alpha, RGBA. Errors: `InvalidPng` (malformed data/CRC/
/// decompression/filter), `UnsupportedPng` (valid but unsupported features),
/// `OutOfMemory`. Caller owns the image.
pub fn decode(allocator: std.mem.Allocator, data: []const u8) !Image {
    if (!isPng(data)) return error.InvalidPng;
    var pos: usize = signature.len;
    var header: ?Header = null;
    var have_palette = false;
    var palette: [256][3]u8 = undefined;
    var palette_len: usize = 0;
    var alpha: [256]u8 = @splat(255);
    var alpha_len: usize = 0;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);
    var seen_iend = false;
    var seen_idat = false;
    while (pos < data.len) {
        if (data.len - pos < 12) return error.InvalidPng;
        const chunk_len = std.mem.readInt(u32, data[pos..][0..4], .big);
        if (chunk_len > data.len - pos - 12) return error.InvalidPng;
        const ctype = data[pos + 4 ..][0..4];
        const body = data[pos + 8 ..][0..chunk_len];
        const stored_crc = std.mem.readInt(u32, data[pos + 8 + chunk_len ..][0..4], .big);
        var crc = Crc32.init();
        crc.update(ctype);
        crc.update(body);
        if (crc.final() != stored_crc) return error.InvalidPng;
        pos += 12 + chunk_len;
        if (std.mem.eql(u8, ctype, "IHDR")) {
            if (header != null or seen_idat or chunk_len != 13) return error.InvalidPng;
            const w = std.mem.readInt(u32, body[0..4], .big);
            const h = std.mem.readInt(u32, body[4..8], .big);
            if (w == 0 or h == 0 or @as(u64, w) * h > max_pixels) return error.InvalidPng;
            const color_type = body[9];
            // Color types 1 and 5 do not exist in the PNG specification, so they
            // are malformed rather than merely unsupported.
            const supported = switch (color_type) {
                0, 2, 3, 4, 6 => true,
                else => false,
            };
            if (!supported) return error.InvalidPng;
            if (body[8] != 8) return error.UnsupportedPng;
            if (body[10] != 0 or body[11] != 0) return error.InvalidPng;
            if (body[12] == 1) return error.UnsupportedPng;
            if (body[12] != 0) return error.InvalidPng;
            header = .{ .width = w, .height = h, .color_type = color_type };
        } else if (std.mem.eql(u8, ctype, "PLTE")) {
            if (header == null or seen_idat or have_palette or chunk_len == 0 or chunk_len > 768 or chunk_len % 3 != 0)
                return error.InvalidPng;
            palette_len = chunk_len / 3;
            for (0..palette_len) |i| {
                palette[i] = .{ body[i * 3], body[i * 3 + 1], body[i * 3 + 2] };
            }
            have_palette = true;
        } else if (std.mem.eql(u8, ctype, "tRNS")) {
            const trns_header = header orelse return error.InvalidPng;
            if (seen_idat) return error.InvalidPng;
            switch (trns_header.color_type) {
                3 => {
                    if (!have_palette or chunk_len > palette_len) return error.InvalidPng;
                    alpha_len = chunk_len;
                    @memcpy(alpha[0..alpha_len], body);
                },
                // A transparent color key is valid for grayscale (2 bytes) and
                // truecolor (6 bytes) images, but this decoder does not compose
                // it. Wrong lengths are malformed; valid ones are unsupported.
                0 => {
                    if (chunk_len != 2) return error.InvalidPng;
                    return error.UnsupportedPng;
                },
                2 => {
                    if (chunk_len != 6) return error.InvalidPng;
                    return error.UnsupportedPng;
                },
                // tRNS is prohibited for gray+alpha and RGBA.
                else => return error.InvalidPng,
            }
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            if (header == null) return error.InvalidPng;
            try idat.appendSlice(allocator, body);
            seen_idat = true;
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            if (chunk_len != 0) return error.InvalidPng;
            seen_iend = true;
            break;
        } else if (ctype[0] & 0x20 == 0) {
            // Unknown critical chunks cannot be safely ignored.
            return error.UnsupportedPng;
        }
    }
    const hdr = header orelse return error.InvalidPng;
    if (!seen_iend or !seen_idat or idat.items.len == 0) return error.InvalidPng;
    const channels: usize = switch (hdr.color_type) {
        0, 3 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => unreachable,
    };
    if (hdr.color_type == 3 and !have_palette) return error.InvalidPng;
    const row_bytes: usize = @as(usize, hdr.width) * channels;
    const stride: usize = row_bytes + 1;
    const expected: usize = @as(usize, hdr.height) * stride;
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var input: std.Io.Reader = .fixed(idat.items);
    var inflater = flate.Decompress.init(&input, .zlib, window);
    const raw = inflater.reader.allocRemaining(allocator, .limited(expected)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPng,
    };
    defer allocator.free(raw);
    if (raw.len != expected) return error.InvalidPng;
    // The inflater reads the trailing Adler-32 but does not verify it, so a
    // corrupted zlib checksum would otherwise pass as a valid image.
    const consumed = idat.items.len - input.bufferedLen();
    if (consumed < 6 or consumed > idat.items.len) return error.InvalidPng;
    const stored_adler = std.mem.readInt(u32, idat.items[consumed - 4 ..][0..4], .big);
    if (std.hash.Adler32.hash(raw) != stored_adler) return error.InvalidPng;

    const zero = try allocator.alloc(u8, row_bytes);
    defer allocator.free(zero);
    @memset(zero, 0);
    for (0..hdr.height) |y| {
        const row = raw[y * stride ..][0..stride];
        const filter = row[0];
        const cur = row[1..];
        const up: []const u8 = if (y == 0) zero else raw[(y - 1) * stride + 1 ..][0..row_bytes];
        switch (filter) {
            0 => {},
            1 => {
                for (cur, 0..) |*b, i| {
                    const left: u8 = if (i >= channels) cur[i - channels] else 0;
                    b.* +%= left;
                }
            },
            2 => {
                for (cur, 0..) |*b, i| b.* +%= up[i];
            },
            3 => {
                for (cur, 0..) |*b, i| {
                    const left: u8 = if (i >= channels) cur[i - channels] else 0;
                    b.* +%= @intCast((@as(u16, left) + up[i]) >> 1);
                }
            },
            4 => {
                for (cur, 0..) |*b, i| {
                    const left: u8 = if (i >= channels) cur[i - channels] else 0;
                    const up_left: u8 = if (i >= channels and y != 0) raw[(y - 1) * stride + 1 + i - channels] else 0;
                    b.* +%= paeth(left, up[i], up_left);
                }
            },
            else => return error.InvalidPng,
        }
    }

    const count: usize = @as(usize, hdr.width) * hdr.height;
    const rgba = try allocator.alloc(u8, count * 4);
    errdefer allocator.free(rgba);
    for (0..hdr.height) |y| {
        const src = raw[y * stride + 1 ..][0..row_bytes];
        const dst = rgba[y * @as(usize, hdr.width) * 4 ..];
        switch (hdr.color_type) {
            0 => for (0..hdr.width) |x| {
                const v = src[x];
                dst[x * 4 ..][0..4].* = .{ v, v, v, 255 };
            },
            2 => for (0..hdr.width) |x| {
                dst[x * 4 ..][0..4].* = .{ src[x * 3], src[x * 3 + 1], src[x * 3 + 2], 255 };
            },
            3 => for (0..hdr.width) |x| {
                const index = src[x];
                if (index >= palette_len) return error.InvalidPng;
                const a: u8 = if (index < alpha_len) alpha[index] else 255;
                dst[x * 4 ..][0..4].* = .{ palette[index][0], palette[index][1], palette[index][2], a };
            },
            4 => for (0..hdr.width) |x| {
                const v = src[x * 2];
                dst[x * 4 ..][0..4].* = .{ v, v, v, src[x * 2 + 1] };
            },
            6 => for (0..hdr.width) |x| {
                dst[x * 4 ..][0..4].* = .{ src[x * 4], src[x * 4 + 1], src[x * 4 + 2], src[x * 4 + 3] };
            },
            else => unreachable,
        }
    }
    return .{ .allocator = allocator, .width = hdr.width, .height = hdr.height, .pixels = rgba };
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i32 = @as(i32, a) + @as(i32, b) - @as(i32, c);
    const pa = @abs(p - @as(i32, a));
    const pb = @abs(p - @as(i32, b));
    const pc = @abs(p - @as(i32, c));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// Encodes packed RGB24 or RGBA8 pixels as a PNG. Caller owns the returned
/// buffer; encoder uses filter 0 with zlib-compressed IDAT chunks.
pub fn encode(allocator: std.mem.Allocator, pixels: []const u8, width: u32, height: u32, color: Color) ![]u8 {
    const channels: usize = if (color == .rgb) 3 else 4;
    if (width == 0 or height == 0) return error.InvalidImage;
    const count = @as(u64, width) * height;
    if (count > max_pixels or pixels.len != @as(usize, @intCast(count)) * channels) return error.InvalidImage;
    const row_bytes = @as(usize, width) * channels;
    const raw = try allocator.alloc(u8, @as(usize, height) * (row_bytes + 1));
    defer allocator.free(raw);
    for (0..height) |y| {
        const dst = raw[y * (row_bytes + 1) ..];
        dst[0] = 0;
        @memcpy(dst[1..][0..row_bytes], pixels[y * row_bytes ..][0..row_bytes]);
    }
    return encodeRaw(allocator, width, height, if (color == .rgb) 2 else 6, raw, null, null);
}

fn encodeRaw(allocator: std.mem.Allocator, width: u32, height: u32, color_type: u8, raw: []const u8, palette: ?[]const u8, transparency: ?[]const u8) ![]u8 {
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var compressed: std.Io.Writer.Allocating = try .initCapacity(allocator, raw.len / 2 + 64);
    defer compressed.deinit();
    var deflater = try flate.Compress.init(&compressed.writer, window, .zlib, .fastest);
    try deflater.writer.writeAll(raw);
    try deflater.finish();
    const zdata = try compressed.toOwnedSlice();
    defer allocator.free(zdata);

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    try result.appendSlice(allocator, &signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = color_type;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendChunk(&result, allocator, "IHDR", &ihdr);
    if (palette) |p| try appendChunk(&result, allocator, "PLTE", p);
    if (transparency) |t| try appendChunk(&result, allocator, "tRNS", t);
    try appendChunk(&result, allocator, "IDAT", zdata);
    try appendChunk(&result, allocator, "IEND", &.{});
    return result.toOwnedSlice(allocator);
}

fn appendChunk(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ctype: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(allocator, &len);
    try out.appendSlice(allocator, ctype);
    try out.appendSlice(allocator, data);
    var crc = Crc32.init();
    crc.update(ctype);
    crc.update(data);
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, crc.final(), .big);
    try out.appendSlice(allocator, &sum);
}

// Builds a raw scanline stream for tests: filter byte followed by filtered data.
fn testRow(out: *std.ArrayList(u8), allocator: std.mem.Allocator, filter: u8, cur: []const u8, prev: ?[]const u8, bpp: usize) !void {
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(allocator);
    try row.append(allocator, filter);
    for (cur, 0..) |value, i| {
        const left: u8 = if (i >= bpp) cur[i - bpp] else 0;
        const up: u8 = if (prev) |p| p[i] else 0;
        const up_left: u8 = if (prev) |p| (if (i >= bpp) p[i - bpp] else 0) else 0;
        const predictor: u8 = switch (filter) {
            0 => 0,
            1 => left,
            2 => up,
            3 => @intCast((@as(u16, left) + up) >> 1),
            4 => paeth(left, up, up_left),
            else => 0,
        };
        try row.append(allocator, value -% predictor);
    }
    try out.appendSlice(allocator, row.items);
}

test "PNG RGB and RGBA round trips recover pixels" {
    const a = std.testing.allocator;
    const rgb = [_]u8{ 10, 20, 30, 40, 50, 60, 200, 100, 0, 0, 255, 255 };
    const rgb_png = try encode(a, &rgb, 2, 2, .rgb);
    defer a.free(rgb_png);
    try std.testing.expect(isPng(rgb_png));
    var rgb_img = try decode(a, rgb_png);
    defer rgb_img.deinit();
    try std.testing.expectEqual(@as(u32, 2), rgb_img.width);
    try std.testing.expectEqual(@as(u32, 2), rgb_img.height);
    const rgb_expected = [_]u8{ 10, 20, 30, 255, 40, 50, 60, 255, 200, 100, 0, 255, 0, 255, 255, 255 };
    try std.testing.expectEqualSlices(u8, &rgb_expected, rgb_img.pixels);
    var rgb_out: [12]u8 = undefined;
    try rgb_img.rgb24(&rgb_out);
    try std.testing.expectEqualSlices(u8, &rgb, &rgb_out);

    const rgba = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    const rgba_png = try encode(a, &rgba, 3, 1, .rgba);
    defer a.free(rgba_png);
    var rgba_img = try decode(a, rgba_png);
    defer rgba_img.deinit();
    try std.testing.expectEqualSlices(u8, &rgba, rgba_img.pixels);
}

test "PNG decodes an independently generated zlib/filter stream" {
    // 2x2 RGB PNG made with Python's zlib and Up-filtered rows; guards against
    // accidentally only decoding our own encoder's output.
    const external = [_]u8{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02, 0x08, 0x02, 0x00, 0x00, 0x00, 0xfd, 0xd4, 0x9a, 0x73, 0x00, 0x00, 0x00, 0x12, 0x49, 0x44, 0x41, 0x54, 0x78, 0xda, 0x63, 0xe2, 0x12, 0x91, 0xd3, 0x30, 0xb2, 0x61, 0xb2, 0x01, 0x03, 0x00, 0x0d, 0x12, 0x02, 0x3f, 0x34, 0x4d, 0xbf, 0x2b, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    };
    var img = try decode(std.testing.allocator, &external);
    defer img.deinit();
    const expected = [_]u8{
        10, 20, 30, 255, 40,  50,  60,  255,
        70, 80, 90, 255, 100, 110, 120, 255,
    };
    try std.testing.expectEqualSlices(u8, &expected, img.pixels);
}

test "PNG decodes grayscale, palette+alpha and grayscale+alpha" {
    const a = std.testing.allocator;
    const gray_raw = [_]u8{ 0, 0, 255 }; // 2x1: black, white
    const gray_png = try encodeRaw(a, 2, 1, 0, &gray_raw, null, null);
    defer a.free(gray_png);
    var gray = try decode(a, gray_png);
    defer gray.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255, 255, 255, 255, 255 }, gray.pixels);

    const pal = [_]u8{ 255, 0, 0, 0, 255, 0 };
    const trns = [_]u8{128};
    const pal_raw = [_]u8{ 0, 0, 1 }; // 2x1: palette[0], palette[1]
    const pal_png = try encodeRaw(a, 2, 1, 3, &pal_raw, &pal, &trns);
    defer a.free(pal_png);
    var pal_img = try decode(a, pal_png);
    defer pal_img.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 128, 0, 255, 0, 255 }, pal_img.pixels);

    const ga_raw = [_]u8{ 0, 90, 200 };
    const ga_png = try encodeRaw(a, 1, 1, 4, &ga_raw, null, null);
    defer a.free(ga_png);
    var ga = try decode(a, ga_png);
    defer ga.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 90, 90, 90, 200 }, ga.pixels);
}

test "PNG unfilters all five filter types" {
    const a = std.testing.allocator;
    const rows = [_][9]u8{
        .{ 10, 20, 30, 40, 50, 60, 70, 80, 90 },
        .{ 11, 25, 35, 45, 55, 65, 75, 85, 95 },
        .{ 15, 30, 40, 50, 60, 70, 80, 90, 100 },
        .{ 20, 35, 45, 55, 65, 75, 85, 95, 105 },
        .{ 25, 40, 50, 60, 70, 80, 90, 100, 110 },
    };
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    for (rows, 0..) |row, y| try testRow(&raw, a, @intCast(y), &row, if (y == 0) null else &rows[y - 1], 3);
    const png_bytes = try encodeRaw(a, 3, 5, 2, raw.items, null, null);
    defer a.free(png_bytes);
    var img = try decode(a, png_bytes);
    defer img.deinit();
    for (rows, 0..) |row, y| {
        for (0..3) |x| {
            const p = img.pixels[(y * 3 + x) * 4 ..][0..4];
            try std.testing.expectEqual(row[x * 3], p[0]);
            try std.testing.expectEqual(row[x * 3 + 1], p[1]);
            try std.testing.expectEqual(row[x * 3 + 2], p[2]);
            try std.testing.expectEqual(@as(u8, 255), p[3]);
        }
    }
}

test "PNG luminance maps RGB and alpha to page luminance" {
    const a = std.testing.allocator;
    const pixels = [_]u8{
        0, 0, 0, 255, // black -> 0
        255, 255, 255, 255, // white -> 255
        0, 0, 0, 0, // transparent black -> white page
        0, 0, 0, 128, // half-transparent black -> ~127
    };
    const bytes = try encode(a, &pixels, 4, 1, .rgba);
    defer a.free(bytes);
    var img = try decode(a, bytes);
    defer img.deinit();
    var luma: [4]u8 = undefined;
    try img.luminance(&luma);
    try std.testing.expect(luma[0] <= 1);
    try std.testing.expect(luma[1] >= 254);
    try std.testing.expect(luma[2] >= 254);
    try std.testing.expect(luma[3] >= 125 and luma[3] <= 129);
    var bad_luma: [1]u8 = .{0};
    try std.testing.expectError(error.InvalidImage, img.luminance(&bad_luma));
}

test "PNG rejects malformed streams and unsupported features" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidPng, decode(a, "not a png"));
    var pixels: [27]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @truncate(i * 7 + 1);
    const good = try encode(a, &pixels, 3, 3, .rgb);
    defer a.free(good);
    // Flip an IDAT payload byte: the chunk CRC catches it.
    const corrupt = try a.dupe(u8, good);
    defer a.free(corrupt);
    corrupt[corrupt.len - 20] ^= 1;
    try std.testing.expectError(error.InvalidPng, decode(a, corrupt));
    try std.testing.expectError(error.InvalidPng, decode(a, good[0 .. good.len - 5]));
    // Palette data without PLTE and an out-of-range palette index.
    const pal_raw = [_]u8{ 0, 1 };
    const no_palette = try encodeRaw(a, 1, 1, 3, &pal_raw, null, null);
    defer a.free(no_palette);
    try std.testing.expectError(error.InvalidPng, decode(a, no_palette));
    const one_entry = [_]u8{ 1, 2, 3 };
    const bad_index = try encodeRaw(a, 1, 1, 3, &pal_raw, &one_entry, null);
    defer a.free(bad_index);
    try std.testing.expectError(error.InvalidPng, decode(a, bad_index));
    // Invalid filter byte.
    const bad_filter = try encodeRaw(a, 1, 1, 2, &.{ 5, 1, 2, 3 }, null, null);
    defer a.free(bad_filter);
    try std.testing.expectError(error.InvalidPng, decode(a, bad_filter));
    // Interlaced and non-8-bit headers are valid PNG features we do not support.
    const interlace = try makeHeaderVariant(a, good, 8, 2, 1);
    defer a.free(interlace);
    try std.testing.expectError(error.UnsupportedPng, decode(a, interlace));
    const low_depth = try makeHeaderVariant(a, good, 4, 2, 0);
    defer a.free(low_depth);
    try std.testing.expectError(error.UnsupportedPng, decode(a, low_depth));
    try std.testing.expectError(error.InvalidImage, encode(a, pixels[0..8], 3, 3, .rgb));
    try std.testing.expectError(error.InvalidImage, encode(a, &pixels, 0, 3, .rgb));
}

test "PNG verifies zlib Adler-32 and classifies tRNS and header errors" {
    const a = std.testing.allocator;
    var pixels: [27]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @truncate(i * 7 + 1);
    const good = try encode(a, &pixels, 3, 3, .rgb);
    defer a.free(good);
    // Corrupt only the zlib Adler-32 trailer of IDAT (chunk CRC is repaired), so
    // decompression succeeds but the checksum no longer matches the pixels.
    const idat = findChunk(good, "IDAT").?;
    const corrupt = try a.dupe(u8, good);
    defer a.free(corrupt);
    corrupt[idat.body_start + idat.body_len - 1] ^= 1;
    fixChunkCrc(corrupt, idat);
    try std.testing.expectError(error.InvalidPng, decode(a, corrupt));

    // Valid tRNS chunks for grayscale/RGB are unsupported features, not invalid
    // data; wrong lengths and tRNS on RGBA are malformed.
    const gray_trns = try encodeRaw(a, 1, 1, 0, &.{ 0, 5 }, null, &.{ 0, 5 });
    defer a.free(gray_trns);
    try std.testing.expectError(error.UnsupportedPng, decode(a, gray_trns));
    const gray_trns_bad = try encodeRaw(a, 1, 1, 0, &.{ 0, 5 }, null, &.{ 0, 5, 6 });
    defer a.free(gray_trns_bad);
    try std.testing.expectError(error.InvalidPng, decode(a, gray_trns_bad));
    const rgb_trns = try encodeRaw(a, 1, 1, 2, &.{ 0, 1, 2, 3 }, null, &.{ 0, 1, 2, 3, 4, 5 });
    defer a.free(rgb_trns);
    try std.testing.expectError(error.UnsupportedPng, decode(a, rgb_trns));
    const rgb_trns_bad = try encodeRaw(a, 1, 1, 2, &.{ 0, 1, 2, 3 }, null, &.{ 0, 1, 2 });
    defer a.free(rgb_trns_bad);
    try std.testing.expectError(error.InvalidPng, decode(a, rgb_trns_bad));
    const rgba_trns = try encodeRaw(a, 1, 1, 6, &.{ 0, 1, 2, 3, 4 }, null, &.{ 0, 1 });
    defer a.free(rgba_trns);
    try std.testing.expectError(error.InvalidPng, decode(a, rgba_trns));

    // Nonexistent color types and interlace methods are malformed; only
    // interlace method 1 (Adam7) is a valid unsupported feature.
    const bad_color = try makeHeaderVariant(a, good, 8, 5, 0);
    defer a.free(bad_color);
    try std.testing.expectError(error.InvalidPng, decode(a, bad_color));
    const bad_interlace = try makeHeaderVariant(a, good, 8, 2, 2);
    defer a.free(bad_interlace);
    try std.testing.expectError(error.InvalidPng, decode(a, bad_interlace));
}

const ChunkSpan = struct { body_start: usize, body_len: usize, crc_start: usize };

fn findChunk(png_bytes: []const u8, name: *const [4]u8) ?ChunkSpan {
    var pos: usize = signature.len;
    while (pos + 12 <= png_bytes.len) {
        const len: usize = std.mem.readInt(u32, png_bytes[pos..][0..4], .big);
        if (pos + 12 + len > png_bytes.len) return null;
        if (std.mem.eql(u8, png_bytes[pos + 4 ..][0..4], name)) return .{
            .body_start = pos + 8,
            .body_len = len,
            .crc_start = pos + 8 + len,
        };
        pos += 12 + len;
    }
    return null;
}

fn fixChunkCrc(png_bytes: []u8, span: ChunkSpan) void {
    var crc = Crc32.init();
    crc.update(png_bytes[span.body_start - 4 .. span.body_start + span.body_len]);
    std.mem.writeInt(u32, png_bytes[span.crc_start..][0..4], crc.final(), .big);
}

// Rewrites bit depth and interlace in IHDR, fixing the IHDR chunk CRC.
fn makeHeaderVariant(allocator: std.mem.Allocator, png_bytes: []const u8, depth: u8, color_type: u8, interlace: u8) ![]u8 {
    const out = try allocator.dupe(u8, png_bytes);
    errdefer allocator.free(out);
    out[24] = depth;
    out[25] = color_type;
    out[28] = interlace;
    const body = out[12..29]; // "IHDR" + 13 data bytes
    var crc = Crc32.init();
    crc.update(body);
    std.mem.writeInt(u32, out[29..33], crc.final(), .big);
    return out;
}
