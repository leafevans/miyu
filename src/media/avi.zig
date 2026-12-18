// SPDX-License-Identifier: MPL-2.0
//! Uncompressed 24-bit BGR video recording in a standard RIFF/AVI container.
//! Frames are stored bottom-up as BI_RGB DIB rows with DWORD stride padding.
const std = @import("std");
const Frame = @import("../core.zig").Frame;

pub const default_rate: u32 = 60;

/// Expands a 5-bit BGR555 channel to 8 bits by repeating its high bits.
fn expand5(pixel: u16) u8 {
    const channel = pixel & 31;
    return @intCast((channel << 3) | (channel >> 2));
}

pub const AviRecorder = struct {
    allocator: std.mem.Allocator,
    width: u16 = 0,
    height: u16 = 0,
    stride: u32 = 0,
    frame_size: u32 = 0,
    frame_count: u32 = 0,
    data: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) AviRecorder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *AviRecorder) void {
        self.data.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *AviRecorder) void {
        self.data.clearRetainingCapacity();
        self.frame_count = 0;
    }

    /// Appends one BGR555 frame. Dimensions must stay consistent across calls.
    pub fn append(self: *AviRecorder, frame: Frame) !void {
        if (frame.width == 0 or frame.height == 0 or frame.pixels.len != @as(usize, frame.width) * frame.height) return error.InvalidFrame;
        if (self.width == 0) {
            self.width = frame.width;
            self.height = frame.height;
            self.stride = (@as(u32, frame.width) * 3 + 3) & ~@as(u32, 3);
            self.frame_size = self.stride * frame.height;
        } else if (self.width != frame.width or self.height != frame.height) return error.FrameSizeMismatch;
        try self.data.ensureUnusedCapacity(self.allocator, self.frame_size);
        for (0..self.height) |stored_row| {
            const source_y: usize = self.height - 1 - stored_row;
            for (0..self.width) |x| {
                const pixel = frame.pixels[source_y * self.width + x];
                const r = expand5(pixel);
                const g = expand5(pixel >> 5);
                const b = expand5(pixel >> 10);
                self.data.appendAssumeCapacity(b);
                self.data.appendAssumeCapacity(g);
                self.data.appendAssumeCapacity(r);
            }
            self.data.appendNTimesAssumeCapacity(0, self.stride - @as(u32, self.width) * 3);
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

    /// Serializes all recorded frames into a standalone video-only AVI file.
    pub fn encode(self: *const AviRecorder, allocator: std.mem.Allocator) ![]u8 {
        if (self.frame_count == 0) return error.NoFrames;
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
        try putU32(&out, allocator, self.frame_size * default_rate);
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
