// SPDX-License-Identifier: MPL-2.0
//! 48 kHz stereo i16 PCM recording and canonical RIFF/WAVE encoding. The
//! recorder owns its sample buffer; `take`/`encode` return caller-owned bytes.
const std = @import("std");

pub const default_sample_rate: u32 = 48000;
/// Backwards-compatible default rate constant for the WAV recorder.
pub const sample_rate = default_sample_rate;

pub const WavRecorder = struct {
    allocator: std.mem.Allocator,
    /// Rate written into the WAV fmt/data headers. Defaults to 48,000 Hz.
    rate: u32 = default_sample_rate,
    samples: std.ArrayList(i16) = .empty,

    pub fn init(allocator: std.mem.Allocator) WavRecorder {
        return .{ .allocator = allocator };
    }

    /// Creates a recorder for a non-default Core audio sample rate.
    pub fn initWithSampleRate(allocator: std.mem.Allocator, rate: u32) WavRecorder {
        return .{ .allocator = allocator, .rate = rate };
    }

    pub fn deinit(self: *WavRecorder) void {
        self.samples.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *WavRecorder) void {
        self.samples.clearRetainingCapacity();
    }

    /// Appends stereo frames in the same layout returned by `Core.drainAudio`.
    pub fn append(self: *WavRecorder, frames: []const [2]i16) !void {
        for (frames) |frame| {
            try self.samples.append(self.allocator, frame[0]);
            try self.samples.append(self.allocator, frame[1]);
        }
    }

    /// Number of interleaved i16 samples currently stored.
    pub fn sampleCount(self: *const WavRecorder) usize {
        return self.samples.items.len;
    }

    pub fn frameCount(self: *const WavRecorder) usize {
        return self.samples.items.len / 2;
    }

    /// Returns a canonical 16-bit stereo PCM WAV file. The caller owns the
    /// returned slice and frees it with `allocator`.
    pub fn encode(self: *const WavRecorder, allocator: std.mem.Allocator) ![]u8 {
        const data_bytes = self.samples.items.len * @sizeOf(i16);
        const out = try allocator.alloc(u8, 44 + data_bytes);
        errdefer allocator.free(out);
        @memcpy(out[0..4], "RIFF");
        std.mem.writeInt(u32, out[4..8], @intCast(36 + data_bytes), .little);
        @memcpy(out[8..12], "WAVE");
        @memcpy(out[12..16], "fmt ");
        std.mem.writeInt(u32, out[16..20], 16, .little);
        std.mem.writeInt(u16, out[20..22], 1, .little); // PCM
        std.mem.writeInt(u16, out[22..24], 2, .little); // stereo
        std.mem.writeInt(u32, out[24..28], self.rate, .little);
        std.mem.writeInt(u32, out[28..32], self.rate * 4, .little);
        std.mem.writeInt(u16, out[32..34], 4, .little);
        std.mem.writeInt(u16, out[34..36], 16, .little);
        @memcpy(out[36..40], "data");
        std.mem.writeInt(u32, out[40..44], @intCast(data_bytes), .little);
        for (self.samples.items, 0..) |sample, i| {
            std.mem.writeInt(i16, out[44 + i * 2 ..][0..2], sample, .little);
        }
        return out;
    }
};

const testing = std.testing;

test "WAV recorder writes a canonical stereo 48 kHz PCM header and samples" {
    var rec = WavRecorder.init(testing.allocator);
    defer rec.deinit();
    try rec.append(&.{ .{ 100, -100 }, .{ 32767, -32768 }, .{ 0, 1 } });
    try testing.expectEqual(@as(usize, 3), rec.frameCount());
    const bytes = try rec.encode(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, "RIFF", bytes[0..4]);
    try testing.expectEqual(@as(u32, 36 + 12), std.mem.readInt(u32, bytes[4..8], .little));
    try testing.expectEqualSlices(u8, "WAVE", bytes[8..12]);
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[20..22], .little));
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, bytes[22..24], .little));
    try testing.expectEqual(@as(u32, 48000), std.mem.readInt(u32, bytes[24..28], .little));
    try testing.expectEqual(@as(u16, 16), std.mem.readInt(u16, bytes[34..36], .little));
    try testing.expectEqual(@as(u32, 12), std.mem.readInt(u32, bytes[40..44], .little));
    try testing.expectEqual(@as(i16, 100), std.mem.readInt(i16, bytes[44..46], .little));
    try testing.expectEqual(@as(i16, -32768), std.mem.readInt(i16, bytes[50..52], .little));
    try testing.expectEqual(@as(usize, 56), bytes.len);
    rec.clear();
    try testing.expectEqual(@as(usize, 0), rec.frameCount());
}

test "WAV recorder can write a custom 24 kHz sample rate" {
    var rec = WavRecorder.initWithSampleRate(testing.allocator, 24000);
    defer rec.deinit();
    try rec.append(&.{.{ 1, -1 }});
    const bytes = try rec.encode(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(u32, 24000), std.mem.readInt(u32, bytes[24..28], .little));
    try testing.expectEqual(@as(u32, 96000), std.mem.readInt(u32, bytes[28..32], .little));
}
