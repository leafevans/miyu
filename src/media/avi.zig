// SPDX-License-Identifier: MPL-2.0
//! Uncompressed 24-bit BGR video recording in a standard RIFF/AVI container.
//! Frames are stored bottom-up as BI_RGB DIB rows with DWORD stride padding.
const std = @import("std");
const Frame = @import("../core.zig").Frame;

/// Frame rate written into AVI headers (60 fps).
pub const default_rate: u32 = 60;

/// Expands a 5-bit BGR555 channel to 8 bits by repeating its high bits.
fn expand5(pixel: u16) u8 {
    const channel = pixel & 31;
    return @intCast((channel << 3) | (channel >> 2));
}

/// Uncompressed 24-bit BGR AVI recorder owning its raw frame buffer.
pub const AviRecorder = struct {
    allocator: std.mem.Allocator,
    width: u16 = 0,
    height: u16 = 0,
    stride: u32 = 0,
    frame_size: u32 = 0,
    frame_count: u32 = 0,
    data: std.ArrayList(u8) = .empty,

    /// Creates an empty recorder; the allocator must outlive it.
    pub fn init(allocator: std.mem.Allocator) AviRecorder {
        return .{ .allocator = allocator };
    }

    /// Releases the recorded frame bytes and invalidates the recorder.
    pub fn deinit(self: *AviRecorder) void {
        self.data.deinit(self.allocator);
        self.* = undefined;
    }

    /// Drops all recorded frames and resets the derived frame layout.
    pub fn clear(self: *AviRecorder) void {
        self.data.clearRetainingCapacity();
        self.frame_count = 0;
        // Dimensions are derived from the first recorded frame, so clearing the
        // recording also unlocks the layout for a different frame size.
        self.width = 0;
        self.height = 0;
        self.stride = 0;
        self.frame_size = 0;
    }

    // DIB layout for one frame: rows padded to a DWORD boundary and the frame
    // size checked so a large API frame cannot overflow the 32-bit AVI fields.
    const Layout = struct { stride: u32, frame_size: u32 };

    fn layoutFor(width: u16, height: u16) !Layout {
        const stride: u32 = (@as(u32, width) * 3 + 3) & ~@as(u32, 3);
        const frame_size = std.math.mul(u32, stride, height) catch return error.FrameTooLarge;
        return .{ .stride = stride, .frame_size = frame_size };
    }

    /// Appends one BGR555 frame. Dimensions must stay consistent across calls
    /// until `clear`.
    pub fn append(self: *AviRecorder, frame: Frame) !void {
        if (frame.width == 0 or frame.height == 0 or frame.pixels.len != @as(usize, frame.width) * frame.height) return error.InvalidFrame;
        const first = self.frame_count == 0;
        if (!first and (self.width != frame.width or self.height != frame.height)) return error.FrameSizeMismatch;
        // Compute the layout in locals so a rejected first append (too large or
        // out of memory) leaves the recorder unconfigured.
        const layout: Layout = if (first) try layoutFor(frame.width, frame.height) else .{ .stride = self.stride, .frame_size = self.frame_size };
        try self.data.ensureUnusedCapacity(self.allocator, layout.frame_size);
        const width: usize = frame.width;
        const height: usize = frame.height;
        for (0..height) |stored_row| {
            const source_y: usize = height - 1 - stored_row;
            for (0..width) |x| {
                const pixel = frame.pixels[source_y * width + x];
                const r = expand5(pixel);
                const g = expand5(pixel >> 5);
                const b = expand5(pixel >> 10);
                self.data.appendAssumeCapacity(b);
                self.data.appendAssumeCapacity(g);
                self.data.appendAssumeCapacity(r);
            }
            self.data.appendNTimesAssumeCapacity(0, layout.stride - @as(u32, @intCast(width)) * 3);
        }
        if (first) {
            self.width = frame.width;
            self.height = frame.height;
            self.stride = layout.stride;
            self.frame_size = layout.frame_size;
        }
        self.frame_count += 1;
    }

    fn putU16(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u16) !void {
        var bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &bytes, value, .little);
        try out.appendSlice(allocator, &bytes);
    }

    fn putU32(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u32) !void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        try out.appendSlice(allocator, &bytes);
    }

    fn patchU32(out: *std.ArrayList(u8), offset: usize, value: u32) void {
        std.mem.writeInt(u32, out.items[offset..][0..4], value, .little);
    }

    // dwMaxBytesPerSec is advisory; large frames saturate the 32-bit field
    // instead of overflowing.
    fn byteRate(frame_size: u32) u32 {
        const rate = @as(u64, frame_size) * default_rate;
        return @intCast(@min(rate, std.math.maxInt(u32)));
    }

    // A RIFF/AVI file has 32-bit chunk sizes, offsets and an idx1 whose size is
    // 16 bytes per frame. Cap the payload conservatively below 4 GiB.
    fn riffFits(frame_count: u32, frame_size: u32) bool {
        const movi = std.math.mul(u64, frame_count, 8 + @as(u64, frame_size)) catch return false;
        const index = std.math.mul(u64, frame_count, 16) catch return false;
        const total = std.math.add(u64, movi, index) catch return false;
        return total <= std.math.maxInt(u32) - 1024;
    }

    /// Serializes all recorded frames into a standalone video-only AVI file.
    /// Errors: `NoFrames`, `RecordingTooLong` when the RIFF/idx1 fields would
    /// overflow 32 bits, plus `OutOfMemory`.
    pub fn encode(self: *const AviRecorder, allocator: std.mem.Allocator) ![]u8 {
        if (self.frame_count == 0) return error.NoFrames;
        if (!riffFits(self.frame_count, self.frame_size)) return error.RecordingTooLong;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "RIFF");
        try putU32(&out, allocator, 0);
        try out.appendSlice(allocator, "AVI ");
        // hdrl LIST
        try out.appendSlice(allocator, "LIST");
        const hdrl_size_at = out.items.len;
        try putU32(&out, allocator, 0);
        try out.appendSlice(allocator, "hdrl");
        try out.appendSlice(allocator, "avih");
        try putU32(&out, allocator, 56);
        try putU32(&out, allocator, 1_000_000 / default_rate);
        try putU32(&out, allocator, byteRate(self.frame_size));
        try putU32(&out, allocator, 0);
        try putU32(&out, allocator, 0x10); // AVIF_HASINDEX
        try putU32(&out, allocator, self.frame_count);
        try putU32(&out, allocator, 0);
        try putU32(&out, allocator, 1); // one stream
        try putU32(&out, allocator, self.frame_size);
        try putU32(&out, allocator, self.width);
        try putU32(&out, allocator, self.height);
        for (0..4) |_| try putU32(&out, allocator, 0);
        // video stream list
        try out.appendSlice(allocator, "LIST");
        const strl_size_at = out.items.len;
        try putU32(&out, allocator, 0);
        try out.appendSlice(allocator, "strl");
        try out.appendSlice(allocator, "strh");
        try putU32(&out, allocator, 56);
        try out.appendSlice(allocator, "vids");
        try out.appendSlice(allocator, "DIB ");
        try putU32(&out, allocator, 0);
        try putU16(&out, allocator, 0);
        try putU16(&out, allocator, 0);
        try putU32(&out, allocator, 0);
        try putU32(&out, allocator, 1); // dwScale
        try putU32(&out, allocator, default_rate); // dwRate
        try putU32(&out, allocator, 0); // dwStart
        try putU32(&out, allocator, self.frame_count);
        try putU32(&out, allocator, self.frame_size);
        try putU32(&out, allocator, 0xffffffff);
        try putU32(&out, allocator, 0);
        try putU16(&out, allocator, 0);
        try putU16(&out, allocator, 0);
        try putU16(&out, allocator, self.width);
        try putU16(&out, allocator, self.height);
        try out.appendSlice(allocator, "strf");
        try putU32(&out, allocator, 40);
        try putU32(&out, allocator, 40);
        try putU32(&out, allocator, self.width);
        try putU32(&out, allocator, self.height);
        try putU16(&out, allocator, 1);
        try putU16(&out, allocator, 24);
        try putU32(&out, allocator, 0); // BI_RGB
        try putU32(&out, allocator, self.frame_size);
        for (0..4) |_| try putU32(&out, allocator, 0);
        patchU32(&out, strl_size_at, @intCast(out.items.len - strl_size_at - 4));
        patchU32(&out, hdrl_size_at, @intCast(out.items.len - hdrl_size_at - 4));
        // movi LIST with one 00db chunk per frame
        try out.appendSlice(allocator, "LIST");
        const movi_size_at = out.items.len;
        try putU32(&out, allocator, 0);
        const movi_fourcc_at = out.items.len;
        try out.appendSlice(allocator, "movi");
        try out.ensureUnusedCapacity(allocator, @as(usize, self.frame_count) * (8 + self.frame_size));
        for (0..self.frame_count) |frame_index| {
            try out.appendSlice(allocator, "00db");
            try putU32(&out, allocator, self.frame_size);
            const frame_bytes: usize = self.frame_size;
            const start: usize = frame_index * frame_bytes;
            try out.appendSlice(allocator, self.data.items[start..][0..frame_bytes]);
        }
        patchU32(&out, movi_size_at, @intCast(out.items.len - movi_size_at - 4));
        // idx1 index (all uncompressed frames are keyframes)
        try out.appendSlice(allocator, "idx1");
        try putU32(&out, allocator, self.frame_count * 16);
        var chunk_at: usize = movi_fourcc_at + 4;
        for (0..self.frame_count) |_| {
            try out.appendSlice(allocator, "00db");
            try putU32(&out, allocator, 0x10); // AVIIF_KEYFRAME
            try putU32(&out, allocator, @intCast(chunk_at - movi_fourcc_at));
            try putU32(&out, allocator, self.frame_size);
            chunk_at += 8 + self.frame_size;
        }
        patchU32(&out, 4, @intCast(out.items.len - 8));
        return out.toOwnedSlice(allocator);
    }
};

const testing = std.testing;

test "AVI recorder clear resets dimensions and rejects overflowing frame sizes" {
    const pixels = [_]u16{ 0x001f, 0x7c00, 0x03e0, 0x7fff };
    var rec = AviRecorder.init(testing.allocator);
    defer rec.deinit();
    // 240x160 GBA and 160x144 GB frames: pad rows and fit the 32-bit fields.
    try testing.expectEqual(@as(u32, 720), (try AviRecorder.layoutFor(240, 160)).stride);
    try testing.expectEqual(@as(u32, 115200), (try AviRecorder.layoutFor(240, 160)).frame_size);
    try testing.expectEqual(@as(u32, 480), (try AviRecorder.layoutFor(160, 144)).stride);
    try testing.expectEqual(@as(u32, 69120), (try AviRecorder.layoutFor(160, 144)).frame_size);
    // 65535 * 196608 does not fit in u32 and used to overflow in append.
    try testing.expectError(error.FrameTooLarge, AviRecorder.layoutFor(65535, 65535));
    try testing.expectError(error.FrameTooLarge, AviRecorder.layoutFor(65535, 21846));
    // AVI byte-rate and RIFF/idx1 size fields are 32-bit; huge frames or long
    // recordings must be rejected/limited instead of overflowing in encode.
    try testing.expectEqual(@as(u32, 6_912_000), AviRecorder.byteRate(115200));
    try testing.expectEqual(std.math.maxInt(u32), AviRecorder.byteRate(0xffffffff));
    try testing.expect(AviRecorder.riffFits(1000, 115200));
    try testing.expect(!AviRecorder.riffFits(40000, 115200));
    try testing.expect(!AviRecorder.riffFits(0xffffffff, 100));
    try testing.expect(!AviRecorder.riffFits(1, 0xffffffff));

    // Invalid frames do not lock in dimensions for a recording that never began.
    try testing.expectError(error.InvalidFrame, rec.append(.{ .width = 2, .height = 2, .pixels = pixels[0..1] }));
    try testing.expectError(error.InvalidFrame, rec.append(.{ .width = 0, .height = 2, .pixels = &pixels }));
    try testing.expectEqual(@as(u16, 0), rec.width);

    try rec.append(.{ .width = 2, .height = 2, .pixels = &pixels });
    try testing.expectError(error.FrameSizeMismatch, rec.append(.{ .width = 1, .height = 1, .pixels = pixels[0..1] }));
    rec.clear();
    try testing.expectEqual(@as(u32, 0), rec.frame_count);
    try testing.expectEqual(@as(u16, 0), rec.width);
    try testing.expectEqual(@as(u32, 0), rec.frame_size);
    // After clear the same recorder can start over with other dimensions.
    const small = [_]u16{0x7fff};
    try rec.append(.{ .width = 1, .height = 1, .pixels = &small });
    try testing.expectEqual(@as(u16, 1), rec.width);
    try testing.expectEqual(@as(u32, 4), rec.frame_size);
    const bytes = try rec.encode(testing.allocator);
    defer testing.allocator.free(bytes);
    const movi = std.mem.indexOf(u8, bytes, "movi").?;
    try testing.expectEqualSlices(u8, "00db", bytes[movi + 4 ..][0..4]);
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, bytes[movi + 8 ..][0..4], .little));
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0 }, bytes[movi + 12 ..][0..4]);
}

test "AVI recorder writes RIFF headers, bottom-up BGR rows and index entries" {
    const pixels = [_]u16{ 0x001f, 0x7c00, 0x03e0, 0x7fff }; // R, B, G, W
    const frame: Frame = .{ .width = 2, .height = 2, .pixels = &pixels };
    var rec = AviRecorder.init(testing.allocator);
    defer rec.deinit();
    try rec.append(frame);
    try rec.append(frame);
    try testing.expectEqual(@as(u32, 2), rec.frame_count);
    const bytes = try rec.encode(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, "RIFF", bytes[0..4]);
    try testing.expectEqual(@as(u32, @intCast(bytes.len - 8)), std.mem.readInt(u32, bytes[4..8], .little));
    try testing.expectEqualSlices(u8, "AVI ", bytes[8..12]);
    const avih = std.mem.indexOf(u8, bytes, "avih").?;
    try testing.expectEqual(@as(u32, 16666), std.mem.readInt(u32, bytes[avih + 8 ..][0..4], .little));
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, bytes[avih + 8 + 16 ..][0..4], .little));
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, bytes[avih + 8 + 32 ..][0..4], .little));
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, bytes[avih + 8 + 36 ..][0..4], .little));
    const movi = std.mem.indexOf(u8, bytes, "movi").?;
    try testing.expectEqualSlices(u8, "00db", bytes[movi + 4 ..][0..4]);
    try testing.expectEqual(@as(u32, 16), std.mem.readInt(u32, bytes[movi + 8 ..][0..4], .little));
    // Bottom row first: green, white. Top row: red, blue. BGR order.
    try testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255, 255, 255, 0, 0, 0, 0, 255, 255, 0, 0, 0, 0 }, bytes[movi + 12 ..][0..16]);
    const idx1 = std.mem.lastIndexOf(u8, bytes, "idx1").?;
    try testing.expectEqual(@as(u32, 32), std.mem.readInt(u32, bytes[idx1 + 4 ..][0..4], .little));
    try testing.expectEqualSlices(u8, "00db", bytes[idx1 + 8 ..][0..4]);
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, bytes[idx1 + 8 + 8 ..][0..4], .little));
    try testing.expectEqual(@as(u32, 16), std.mem.readInt(u32, bytes[idx1 + 8 + 12 ..][0..4], .little));
}
