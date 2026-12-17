// SPDX-License-Identifier: MPL-2.0
//! Controller bindings, frame-based turbo and input movie recording. Chords
//! resolve from the original host mask in one pass, and movies store only the
//! resolved keys, so playback needs the same starting state. Movies borrow
//! their allocator and own their change list.
const std = @import("std");
const Self = @This();
const Allocator = std.mem.Allocator;

/// Borrowed bindings that must outlive this value. Each chord matches the
/// original input, never other outputs.
combos: []const Combo = &.{},
/// Active-high keys forced off during the off phase of turbo.
turbo_mask: u16 = 0,
/// Frames per on/off phase. Zero disables turbo.
turbo_frames: u16 = 1,

/// One chord binding. `trigger` and `output` use the same active-high layout as
/// Core.setKeys: A, B, Select, Start, Right, Left, Up, Down, R, L in bits 0..9.
pub const Combo = struct {
    /// Keys that must all be held for the chord; zero never matches.
    trigger: u16,
    /// Keys added to the resolved mask while the chord matches.
    output: u16,
    /// Whether the trigger keys are removed from the resolved mask.
    consume: bool = true,
};

/// Resolves one frame's active-high mask for Core.setKeys. Chords match only the
/// original input, never each other's outputs, and frame zero starts the on
/// turbo phase, so seeks need no controller state.
pub fn resolve(self: *const Self, frame: u64, keys: u16) u16 {
    var consumed: u16 = 0;
    var added: u16 = 0;
    for (self.combos) |combo| {
        if (combo.trigger == 0 or keys & combo.trigger != combo.trigger) continue;
        if (combo.consume) consumed |= combo.trigger;
        added |= combo.output;
    }
    const result = (keys & ~consumed) | added;
    if (self.turbo_frames != 0 and frame / self.turbo_frames % 2 != 0) return result & ~self.turbo_mask;
    return result;
}

/// A recorded key timeline. Playback feeds the stored masks to Core.setKeys
/// directly, without applying bindings twice; only keys are stored, so replay
/// needs the same starting state. It borrows the allocator and owns the list.
pub const Movie = struct {
    /// A resolved mask that became active at `frame` and holds until the next change.
    const Change = struct { frame: u64, keys: u16 };

    /// Borrowed for the life of the movie; must outlive it.
    allocator: Allocator,
    /// Changes in ascending frame order, each a full resolved mask.
    changes: std.ArrayList(Change) = .empty,
    /// Inclusive last frame recorded, or null while the movie is empty.
    last_frame: ?u64 = null,

    /// Creates an empty movie that borrows `allocator`; call deinit when done.
    pub fn init(allocator: Allocator) Movie {
        return .{ .allocator = allocator };
    }

    /// Frees the change list and invalidates the movie.
    pub fn deinit(self: *Movie) void {
        self.changes.deinit(self.allocator);
        self.* = undefined;
    }

    /// Records one frame's mask, replacing the entire future branch when `frame`
    /// is earlier. A repeated mask is a no-op; `error.OutOfMemory` leaves the timeline intact.
    pub fn record(self: *Movie, frame: u64, keys: u16) !void {
        const kept = if (self.last_frame != null and frame <= self.last_frame.?) self.countBefore(frame) else self.changes.items.len;
        const previous = if (kept == 0) 0 else self.changes.items[kept - 1].keys;
        const masks_changed = keys != previous;
        // Reserve before shrinking or appending so a failed branch keeps the timeline.
        if (masks_changed) try self.changes.ensureTotalCapacity(self.allocator, kept + 1);
        self.changes.shrinkRetainingCapacity(kept);
        if (masks_changed) self.changes.appendAssumeCapacity(.{ .frame = frame, .keys = keys });
        self.last_frame = frame;
    }

    /// Number of changes strictly before `frame`.
    fn countBefore(self: *const Movie, frame: u64) usize {
        return if (frame == 0) 0 else self.firstChangeAfter(frame - 1);
    }

    /// Index of the first change strictly after frame.
    fn firstChangeAfter(self: *const Movie, frame: u64) usize {
        var lo: usize = 0;
        var hi = self.changes.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.changes.items[mid].frame <= frame) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Returns the active-high mask for `frame`. Gaps hold the preceding mask;
    /// frames before the first change and after the recording are all keys up.
    pub fn keysAt(self: *const Movie, frame: u64) u16 {
        if (frame > (self.last_frame orelse return 0)) return 0;
        const after = self.firstChangeAfter(frame);
        return if (after == 0) 0 else self.changes.items[after - 1].keys;
    }

    /// Drops every change at or after `frame`. A frame past the recording is a
    /// no-op, and truncating at frame zero clears the movie.
    pub fn truncateFrom(self: *Movie, frame: u64) void {
        if (frame > (self.last_frame orelse return)) return;
        self.last_frame = if (frame == 0) null else frame - 1;
        self.changes.shrinkRetainingCapacity(self.countBefore(frame));
    }

    // Movies serialize little-endian as MYM1: magic, u64 change count, then for
    // nonempty movies a u64 inclusive last frame and (u64 frame, u16 mask) changes.
    const magic = "MYM1";

    /// Returns a caller-owned MYM1 encoding; `error.OutOfMemory` when allocation
    /// fails.
    pub fn serialize(self: *const Movie, allocator: Allocator) ![]u8 {
        const count = self.changes.items.len;
        const bytes = try allocator.alloc(u8, if (self.last_frame == null) 12 else 20 + 10 * count);
        @memcpy(bytes[0..4], magic);
        std.mem.writeInt(u64, bytes[4..12], count, .little);
        const last = self.last_frame orelse return bytes;
        std.mem.writeInt(u64, bytes[12..20], last, .little);
        for (self.changes.items, 0..) |change, i| {
            const entry = bytes[20 + 10 * i ..];
            std.mem.writeInt(u64, entry[0..8], change.frame, .little);
            std.mem.writeInt(u16, entry[8..10], change.keys, .little);
        }
        return bytes;
    }

    /// Rebuilds a movie from MYM1 bytes; `bytes` is borrowed only for the call, and the
    /// result owns its change list. Returns `error.InvalidMovie` on bad magic, truncated
    /// records, out-of-range/out-of-order frames, or a count mismatch; `error.OutOfMemory`
    /// if allocation fails.
    pub fn deserialize(allocator: Allocator, bytes: []const u8) !Movie {
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], magic)) return error.InvalidMovie;
        const count = std.mem.readInt(u64, bytes[4..12], .little);
        var movie = Movie.init(allocator);
        errdefer movie.deinit();
        if (bytes.len == 12 and count == 0) return movie;
        if (bytes.len < 20 or (bytes.len - 20) % 10 != 0 or count != (bytes.len - 20) / 10) return error.InvalidMovie;
        const last = std.mem.readInt(u64, bytes[12..20], .little);
        var entries = bytes[20..];
        while (entries.len != 0) : (entries = entries[10..]) {
            const frame = std.mem.readInt(u64, entries[0..8], .little);
            const keys = std.mem.readInt(u16, entries[8..10], .little);
            if (frame > last) return error.InvalidMovie;
            if (movie.last_frame) |previous| {
                if (previous >= frame) return error.InvalidMovie;
            }
            try movie.record(frame, keys);
        }
        if (movie.changes.items.len != count) return error.InvalidMovie;
        movie.last_frame = last;
        return movie;
    }
};

test "failed branch retains the original duration" {
    var movie = Movie.init(std.testing.failing_allocator);
    defer movie.deinit();
    try movie.record(9, 0);
    try std.testing.expectError(error.OutOfMemory, movie.record(3, 1));
    try std.testing.expectEqual(9, movie.last_frame.?);
}

test "chord expansion precedes frame-based turbo" {
    var input: Self = .{
        .combos = &.{
            .{ .trigger = 0xc00, .output = 3 },
            .{ .trigger = 1, .output = 4, .consume = false },
        },
        .turbo_mask = 1,
        .turbo_frames = 2,
    };
    try std.testing.expectEqual(0x410, input.resolve(0, 0x410));
    try std.testing.expectEqual(0x13, input.resolve(1, 0xc10));
    try std.testing.expectEqual(0x12, input.resolve(2, 0xc10));
    try std.testing.expectEqual(5, input.resolve(4, 1));
    input.turbo_frames = 0;
    try std.testing.expectEqual(3, input.resolve(3, 0xc00));
}

test "sparse replay, branching and malformed movies" {
    const a = std.testing.allocator;
    var movie = Movie.init(a);
    defer movie.deinit();
    try movie.record(2, 1);
    try movie.record(4, 2);
    try movie.record(8, 2);
    const bytes = try movie.serialize(a);
    defer a.free(bytes);
    var copy = try Movie.deserialize(a, bytes);
    defer copy.deinit();
    try std.testing.expectEqual(0, copy.keysAt(9));
    try std.testing.expectEqual(2, copy.keysAt(8));
    try std.testing.expectEqual(1, copy.keysAt(3));
    try std.testing.expectEqual(0, copy.keysAt(1));
    try copy.record(4, 3);
    try std.testing.expectEqual(3, copy.keysAt(4));
    try std.testing.expectEqual(0, copy.keysAt(5));
    copy.truncateFrom(4);
    try std.testing.expectEqual(0, copy.keysAt(4));
    try std.testing.expectEqual(1, copy.keysAt(3));
    copy.truncateFrom(0);
    try std.testing.expectEqual(null, copy.last_frame);
    try std.testing.expectError(error.InvalidMovie, Movie.deserialize(a, bytes[0..30]));
    bytes[30] = 2;
    try std.testing.expectError(error.InvalidMovie, Movie.deserialize(a, bytes));
}
