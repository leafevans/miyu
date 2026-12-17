// SPDX-License-Identifier: MPL-2.0
//! Rectified luminance-image scanner for e-Reader cards. A host image (one
//! byte per pixel, 0 black .. 255 white) is mapped onto the 992x40 dot grid,
//! each grid cell is decided by its dark-pixel majority, and the resulting
//! dot strip is queued straight into the emulated scanner. The implementation
//! is allocation-free and accepts arbitrary source rectangle sizes, so a
//! clean 992x40 bitmap, an integer upscale or a cropped camera frame take the
//! same path.
const std = @import("std");
const dot = @import("dot_code.zig");
const png = @import("../../format/png.zig");

/// One decoded card strip (40 rows of 992 dots).
pub const Strip = dot.Strip;

/// Grid dimensions of a complete dot strip.
pub const dot_width = 992;
pub const dot_height = 40;

/// Borrowed luminance image. `stride` is the number of bytes between row
/// starts; zero selects the packed `width`. Pixels outside `width` in a row
/// are padding and never sampled.
pub const Image = struct {
    pixels: []const u8,
    width: u32,
    height: u32,
    stride: u32 = 0,

    /// Builds a packed image after checking dimensions and length.
    pub fn init(pixels: []const u8, width: u32, height: u32) Error!Image {
        const image: Image = .{ .pixels = pixels, .width = width, .height = height };
        try image.validate();
        return image;
    }

    fn validate(self: Image) Error!void {
        if (self.width == 0 or self.height == 0) return error.InvalidImage;
        const stride: u64 = if (self.stride == 0) self.width else self.stride;
        if (stride < self.width) return error.InvalidImage;
        const needed = stride * self.height;
        if (needed > self.pixels.len) return error.InvalidImage;
    }
};

/// Pixel rectangle mapped onto the 992x40 dot grid. Coordinates are relative
/// to the image origin and must stay inside its dimensions.
pub const Region = struct {
    x: u32 = 0,
    y: u32 = 0,
    width: u32,
    height: u32,
};

/// Scanner tuning. `region` defaults to the whole image. `threshold` is the
/// luminance cutoff: strictly darker pixels are ink. A dot sets when ink covers
/// ≥`ink_percent` percent (1-100) of the cell; 50 is a plain majority and
/// tolerates antialiasing or a stray flipped pixel.
pub const Options = struct {
    region: ?Region = null,
    threshold: u8 = 128,
    ink_percent: u8 = 50,
};

pub const Error = error{ InvalidImage, InvalidRegion, ImageTooSmall, InvalidInkPercent };

/// Normalized-luminance dot bits plus the count of ink dots produced.
pub const Scan = struct {
    strip: Strip,
    ink_dots: u32,
};

/// Maximum `scale` and `margin` accepted by `encodePng`; the rendered image is
/// also capped by `Png.max_pixels`.
pub const max_png_scale: u32 = 16;
pub const max_png_margin: u32 = 4096;

/// Rendering controls for `encodePng`: integer dot upscale and white border in
/// output pixels (applied on all four sides).
pub const PngOptions = struct {
    scale: u32 = 1,
    margin: u32 = 0,
};

/// Samples `image` into a dot strip. Uses the whole image unless `region` marks
/// a pre-aligned rectangle. Region must be ≥992x40 so every dot has ≥1 source
/// sample; larger rects are box-filtered by ink coverage over the whole cell.
pub fn scanDots(image: Image, options: Options) Error!Scan {
    try image.validate();
    if (options.ink_percent == 0 or options.ink_percent > 100) return error.InvalidInkPercent;
    const region = options.region orelse Region{ .width = image.width, .height = image.height };
    const x_end: u64 = @as(u64, region.x) + region.width;
    const y_end: u64 = @as(u64, region.y) + region.height;
    if (x_end > image.width or y_end > image.height) return error.InvalidRegion;
    if (region.width < dot_width or region.height < dot_height) return error.ImageTooSmall;
    const stride: usize = @intCast(if (image.stride == 0) image.width else image.stride);
    const rx: usize = region.x;
    const ry: usize = region.y;
    const rw: usize = region.width;
    const rh: usize = region.height;
    var strip: Strip = undefined;
    strip.rows = @splat(@splat(0));
    for (0..dot_height) |y| {
        const y0: usize = ry + y * rh / dot_height;
        const y1: usize = ry + (y + 1) * rh / dot_height;
        for (0..dot_width) |x| {
            const x0: usize = rx + x * rw / dot_width;
            const x1: usize = rx + (x + 1) * rw / dot_width;
            var dark: u64 = 0;
            for (y0..y1) |sy| {
                const row = image.pixels[sy * stride ..];
                for (row[x0..x1]) |pixel| dark += @intFromBool(pixel < options.threshold);
            }
            const samples: u64 = (y1 - y0) * (x1 - x0);
            if (dark * 100 >= samples * options.ink_percent) strip.mark(x, y);
        }
    }
    return .{ .strip = strip, .ink_dots = countInk(&strip) };
}

/// Convenience wrapper returning only the decoded strip.
pub fn scan(image: Image, options: Options) Error!Strip {
    return (try scanDots(image, options)).strip;
}

/// Decodes a PNG to RGBA, converts it to page luminance, scans it into a dot
/// strip. Image may be an exact 992x40 strip, an integer upscale, or a wider
/// card photo with `options.region` selecting the rectified dot block.
/// `allocator` owns only temporary decode/luminance buffers.
pub fn scanPng(allocator: std.mem.Allocator, bytes: []const u8, options: Options) !Strip {
    return (try scanPngDots(allocator, bytes, options)).strip;
}

/// Like `scanPng`, but also reports the number of ink dots found.
pub fn scanPngDots(allocator: std.mem.Allocator, bytes: []const u8, options: Options) !Scan {
    var image = try png.decode(allocator, bytes);
    defer image.deinit();
    const count = @as(usize, image.width) * image.height;
    const luma = try allocator.alloc(u8, count);
    defer allocator.free(luma);
    try image.luminance(luma);
    return scanDots(.{ .pixels = luma, .width = image.width, .height = image.height }, options);
}

/// Renders a decoded strip as a black-on-white RGB PNG ready for printing or
/// feeding back into `scanPng`. `scale` enlarges every dot and `margin` adds a
/// white border; with a non-zero margin, scan the result with `region` set to
/// `{ .x = margin, .y = margin, .width = 992 * scale, .height = 40 * scale }`.
/// Errors: `InvalidScale`, `InvalidMargin`, `ImageTooLarge`, `OutOfMemory`.
pub fn encodePng(allocator: std.mem.Allocator, strip: Strip, options: PngOptions) ![]u8 {
    if (options.scale == 0 or options.scale > max_png_scale) return error.InvalidScale;
    if (options.margin > max_png_margin) return error.InvalidMargin;
    const width64 = @as(u64, dot_width) * options.scale + 2 * @as(u64, options.margin);
    const height64 = @as(u64, dot_height) * options.scale + 2 * @as(u64, options.margin);
    if (width64 * height64 > png.max_pixels) return error.ImageTooLarge;
    const width: u32 = @intCast(width64);
    const height: u32 = @intCast(height64);
    const scale: usize = options.scale;
    const margin: usize = options.margin;
    const stride: usize = @as(usize, width) * 3;
    const pixels = try allocator.alloc(u8, stride * @as(usize, height));
    defer allocator.free(pixels);
    @memset(pixels, 255);
    for (0..dot_height) |y| {
        for (0..dot_width) |x| {
            if (strip.get(x, y) == 0) continue;
            for (0..scale) |dy| {
                const row = (margin + y * scale + dy) * stride + margin * 3;
                for (0..scale) |dx| {
                    pixels[row + (x * scale + dx) * 3 ..][0..3].* = .{ 0, 0, 0 };
                }
            }
        }
    }
    return png.encode(allocator, pixels, width, height, .rgb);
}

fn countInk(strip: *const Strip) u32 {
    var total: u32 = 0;
    for (0..dot_height) |y| {
        for (strip.rows[y]) |byte| total += @popCount(byte);
    }
    return total;
}

test "rectified scan recovers a decoded strip and handles an integer upscale" {
    var input: [1308]u8 = undefined;
    for (&input, 0..) |*b, i| b.* = @truncate(i * 73 + i / 11);
    var expected: Strip = undefined;
    expected.load(&input);

    var small: [dot_width * dot_height]u8 = undefined;
    for (0..dot_height) |y| {
        for (0..dot_width) |x| small[y * dot_width + x] = if (expected.get(x, y) != 0) 0 else 255;
    }
    const exact = try Image.init(&small, dot_width, dot_height);
    try std.testing.expectEqualDeep(expected, try scan(exact, .{}));

    // Three-times upscale with an antialiased ink gradient and white margin.
    const scale = 3;
    const margin_x = 11;
    const margin_y = 7;
    const width = dot_width * scale + 2 * margin_x;
    const height = dot_height * scale + 2 * margin_y;
    const pixels = try std.testing.allocator.alloc(u8, width * height);
    defer std.testing.allocator.free(pixels);
    for (0..height) |y| {
        for (0..width) |x| pixels[y * width + x] = 210 + @as(u8, @intCast((x * 3 + y) % 40));
    }
    for (0..dot_height) |y| {
        for (0..dot_width) |x| {
            if (expected.get(x, y) == 0) continue;
            for (0..scale) |dy| {
                for (0..scale) |dx| {
                    const px = margin_x + x * scale + dx;
                    const py = margin_y + y * scale + dy;
                    pixels[py * width + px] = 30 + @as(u8, @intCast((dx * 17 + dy * 23) % 70));
                }
            }
        }
    }
    const large: Image = .{ .pixels = pixels, .width = @intCast(width), .height = @intCast(height) };
    const region: Region = .{ .x = margin_x, .y = margin_y, .width = dot_width * scale, .height = dot_height * scale };
    const got = try scanDots(large, .{ .region = region, .threshold = 160 });
    // The white margin and background are above the threshold and never ink.
    try std.testing.expectEqualDeep(expected, got.strip);
    try std.testing.expect(got.ink_dots > 0);
}

test "majority sampling tolerates a stray pixel and rejects bad regions" {
    var input: [2076]u8 = undefined;
    for (&input, 0..) |*b, i| b.* = @truncate(i * 29 + 5);
    var expected: Strip = undefined;
    expected.load(&input);
    const scale = 3;
    const width = dot_width * scale;
    const height = dot_height * scale;
    const pixels = try std.testing.allocator.alloc(u8, width * height);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, 255);
    for (0..dot_height) |y| {
        for (0..dot_width) |x| {
            if (expected.get(x, y) == 0) continue;
            for (0..scale) |dy| @memset(pixels[(y * scale + dy) * width + x * scale ..][0..scale], 0);
        }
    }
    // Flip one source pixel inside the first ink dot: 8/9 still wins.
    var flipped = false;
    for (0..dot_height) |y| {
        for (0..dot_width) |x| {
            if (!flipped and expected.get(x, y) != 0) {
                pixels[(y * scale + 1) * width + x * scale + 1] = 255;
                flipped = true;
            }
        }
    }
    const image: Image = .{ .pixels = pixels, .width = width, .height = height };
    try std.testing.expectEqualDeep(expected, try scan(image, .{}));
    try std.testing.expectError(error.ImageTooSmall, scan(image, .{ .region = .{ .width = 500, .height = 40 } }));
    try std.testing.expectError(error.InvalidRegion, scan(image, .{ .region = .{ .x = 5, .width = width, .height = height } }));
    try std.testing.expectError(error.InvalidInkPercent, scan(image, .{ .ink_percent = 0 }));
    try std.testing.expectError(error.InvalidImage, Image.init(pixels[0..99], 10, 10));
    const bad_stride: Image = .{ .pixels = pixels, .width = 100, .height = 2, .stride = 50 };
    try std.testing.expectError(error.InvalidImage, scan(bad_stride, .{}));
}

test "strip raw packing round trips full and short scanner bitmaps" {
    for ([_]usize{ 5456, 3520 }) |size| {
        var raw: [5456]u8 = undefined;
        for (raw[0..size], 0..) |*b, i| b.* = @truncate(i * 13 + 7);
        var strip: Strip = undefined;
        strip.load(raw[0..size]);
        var raw_copy: [5456]u8 = undefined;
        try std.testing.expect(strip.writeRaw(raw_copy[0..size]));
        // The two blank top rows and bottom rows are regenerated; retained
        // dot rows match the source after its unused final-byte bits are masked.
        const width = size / 44;
        try std.testing.expect(std.mem.allEqual(u8, raw_copy[0 .. 2 * width], 0));
        try std.testing.expect(std.mem.allEqual(u8, raw_copy[42 * width .. size], 0));
        for (2..42) |y| {
            try std.testing.expectEqualSlices(u8, raw[y * width ..][0..if (width == 124) 123 else width], raw_copy[y * width ..][0..if (width == 124) 123 else width]);
            if (width == 124) {
                try std.testing.expectEqual(raw[y * width + 123] & 0xe0, raw_copy[y * width + 123]);
            }
        }
        var again: Strip = undefined;
        again.load(raw_copy[0..size]);
        try std.testing.expectEqualDeep(strip, again);
        try std.testing.expect(!strip.writeRaw(raw_copy[0..100]));
    }
}

test "PNG card scan recovers a strip from RGB and scaled RGBA images" {
    const a = std.testing.allocator;
    var input: [1308]u8 = undefined;
    for (&input, 0..) |*b, i| b.* = @truncate(i * 57 + i / 7);
    var expected: Strip = undefined;
    expected.load(&input);

    var rgb: [dot_width * dot_height * 3]u8 = undefined;
    for (0..dot_height) |y| {
        for (0..dot_width) |x| {
            const v: u8 = if (expected.get(x, y) != 0) 20 else 235;
            const i = (y * dot_width + x) * 3;
            rgb[i] = v;
            rgb[i + 1] = v;
            rgb[i + 2] = v;
        }
    }
    const png_bytes = try png.encode(a, &rgb, dot_width, dot_height, .rgb);
    defer a.free(png_bytes);
    try std.testing.expectEqualDeep(expected, try scanPng(a, png_bytes, .{}));

    // 2x upscale with a white margin and RGBA input; region selects the dots.
    const scale = 2;
    const margin_x = 13;
    const margin_y = 9;
    const width = dot_width * scale + 2 * margin_x;
    const height = dot_height * scale + 2 * margin_y;
    const rgba = try a.alloc(u8, width * height * 4);
    defer a.free(rgba);
    @memset(rgba, 255);
    for (0..dot_height) |y| {
        for (0..dot_width) |x| {
            if (expected.get(x, y) == 0) continue;
            for (0..scale) |dy| {
                for (0..scale) |dx| {
                    const i = ((margin_y + y * scale + dy) * width + margin_x + x * scale + dx) * 4;
                    rgba[i..][0..4].* = .{ 0, 0, 0, 255 };
                }
            }
        }
    }
    const scaled_png = try png.encode(a, rgba, @intCast(width), @intCast(height), .rgba);
    defer a.free(scaled_png);
    const got = try scanPngDots(a, scaled_png, .{ .region = .{ .x = margin_x, .y = margin_y, .width = dot_width * scale, .height = dot_height * scale } });
    try std.testing.expectEqualDeep(expected, got.strip);
    try std.testing.expect(got.ink_dots > 0);

    // A non-PNG or too-small PNG reports the sniff/scan error instead of panicking.
    try std.testing.expectError(error.InvalidPng, scanPng(a, "not png", .{}));
    const tiny = try png.encode(a, &[_]u8{ 0, 0, 0 }, 1, 1, .rgb);
    defer a.free(tiny);
    try std.testing.expectError(error.ImageTooSmall, scanPng(a, tiny, .{}));
}

test "PNG card packaging round trips a strip with scale and margin" {
    const a = std.testing.allocator;
    var input: [1308]u8 = undefined;
    for (&input, 0..) |*b, i| b.* = @truncate(i * 41 + i / 3);
    var strip: Strip = undefined;
    strip.load(&input);

    const plain_png = try encodePng(a, strip, .{});
    defer a.free(plain_png);
    var plain = try png.decode(a, plain_png);
    defer plain.deinit();
    try std.testing.expectEqual(@as(u32, dot_width), plain.width);
    try std.testing.expectEqual(@as(u32, dot_height), plain.height);
    for (0..dot_height) |y| {
        for (0..dot_width) |x| {
            const p = plain.pixels[(y * dot_width + x) * 4 ..][0..4];
            const expected: u8 = if (strip.get(x, y) != 0) 0 else 255;
            try std.testing.expectEqual(expected, p[0]);
            try std.testing.expectEqual(expected, p[1]);
            try std.testing.expectEqual(expected, p[2]);
            try std.testing.expectEqual(@as(u8, 255), p[3]);
        }
    }
    try std.testing.expectEqualDeep(strip, try scanPng(a, plain_png, .{}));

    const scale: u32 = 2;
    const margin: u32 = 5;
    const scaled_png = try encodePng(a, strip, .{ .scale = scale, .margin = margin });
    defer a.free(scaled_png);
    var scaled = try png.decode(a, scaled_png);
    defer scaled.deinit();
    const expected_width = dot_width * scale + 2 * margin;
    const expected_height = dot_height * scale + 2 * margin;
    try std.testing.expectEqual(expected_width, scaled.width);
    try std.testing.expectEqual(expected_height, scaled.height);
    // White border, and every dot cell is uniformly black or white.
    for (0..scaled.height) |y| {
        for (0..scaled.width) |x| {
            const p = scaled.pixels[(@as(usize, y) * scaled.width + x) * 4 ..][0..4];
            try std.testing.expectEqual(@as(u8, 255), p[3]);
            if (x < margin or y < margin or x >= expected_width - margin or y >= expected_height - margin) {
                try std.testing.expectEqual([3]u8{ 255, 255, 255 }, p[0..3].*);
                continue;
            }
            const dx = (x - margin) / scale;
            const dy = (y - margin) / scale;
            const expected: u8 = if (strip.get(dx, dy) != 0) 0 else 255;
            try std.testing.expectEqual([3]u8{ expected, expected, expected }, p[0..3].*);
        }
    }
    const back = try scanPng(a, scaled_png, .{ .region = .{
        .x = margin,
        .y = margin,
        .width = dot_width * scale,
        .height = dot_height * scale,
    } });
    try std.testing.expectEqualDeep(strip, back);

    try std.testing.expectError(error.InvalidScale, encodePng(a, strip, .{ .scale = 0 }));
    try std.testing.expectError(error.InvalidScale, encodePng(a, strip, .{ .scale = max_png_scale + 1 }));
    try std.testing.expectError(error.InvalidMargin, encodePng(a, strip, .{ .margin = max_png_margin + 1 }));
    try std.testing.expectError(error.ImageTooLarge, encodePng(a, strip, .{ .scale = max_png_scale, .margin = max_png_margin }));
}
