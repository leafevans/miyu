// SPDX-License-Identifier: MPL-2.0
//! Measure one ROM: emit JSON with per-frame timing, audio levels and an RGB555
//! digest.
//!
//! Input events use `FRAME:KEYS` pairs with a hexadecimal key mask and must be
//! strictly increasing. Analysis stays outside the timed section.
const std = @import("std");
const miyu = @import("miyu");
const persistence = @import("persistence.zig");
const builtin = @import("builtin");

/// The core only records a trace in safe builds; ReleaseFast has no sink.
const trace_on = switch (builtin.mode) {
    .Debug, .ReleaseSafe => true,
    else => false,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (try persistence.probePath(init.io, args)) return;
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    if (args.len < 5 or args.len > 6) return error.ExpectedModelRomWarmupFrames;
    const model = std.meta.stringToEnum(miyu.Model, args[1]) orelse return error.InvalidModel;
    const rom = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], arena, .limited(32 * 1024 * 1024 + 1));
    const warmup = try std.fmt.parseInt(u32, args[3], 10);
    const frames = try std.fmt.parseInt(u32, args[4], 10);
    if (frames == 0) return error.MissingFrames;
    const core = try arena.create(miyu.Core);
    core.* = try .init(model, rom);
    var trace: miyu.TraceDigest = .{};
    if (trace_on) switch (core.*) {
        .gba => |*machine| machine.bus.trace = &trace,
        .gb => {},
    };
    var pcm: [4096][2]i16 = undefined;
    // Input changes are applied before the indexed frame, including warm-up.
    const Event = struct { frame: u64, keys: u16 };
    var events: std.ArrayList(Event) = .empty;
    if (args.len == 6) {
        var it = std.mem.tokenizeScalar(u8, args[5], ',');
        while (it.next()) |entry| {
            const sep = std.mem.indexOfScalar(u8, entry, ':') orelse return error.InvalidInput;
            const frame = try std.fmt.parseInt(u64, entry[0..sep], 10);
            if (events.items.len != 0 and events.items[events.items.len - 1].frame >= frame) return error.InvalidInput;
            try events.append(arena, .{ .frame = frame, .keys = try std.fmt.parseInt(u16, entry[sep + 1 ..], 16) });
        }
    }
    var remaining: []const Event = events.items;
    for (0..warmup) |i| {
        if (remaining.len != 0 and remaining[0].frame == i) {
            core.setKeys(remaining[0].keys);
            remaining = remaining[1..];
        }
        _ = try core.runFrame();
        _ = core.drainAudio(&pcm);
    }
    var ns: i96 = 0;
    var samples: u64 = 0;
    var power: f64 = 0;
    var peak: u16 = 0;
    for (0..frames) |i| {
        if (remaining.len != 0 and remaining[0].frame == @as(u64, warmup) + i) {
            core.setKeys(remaining[0].keys);
            remaining = remaining[1..];
        }
        const start = std.Io.Timestamp.now(init.io, .awake);
        _ = try core.runFrame();
        const n = core.drainAudio(&pcm);
        ns += start.durationTo(.now(init.io, .awake)).toNanoseconds();
        // Analysis stays outside the timed section.
        samples += n;
        for (pcm[0..n]) |pair| {
            for (pair) |v| {
                power += @floatFromInt(@as(i32, v) * v);
                peak = @max(peak, @abs(v));
            }
        }
    }
    const frame = core.frame();
    const pixels = try arena.alloc(u8, frame.pixels.len * 3);
    frame.rgb24(pixels);
    for (pixels) |*v| v.* >>= 3;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(pixels, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);
    try std.json.Stringify.value(.{
        .ns_per_frame = @divTrunc(ns, frames),
        .state_bytes = @sizeOf(miyu.Core),
        .samples = samples,
        .rate = 48000,
        .rms = @sqrt(power / @as(f64, @floatFromInt(@max(1, 2 * samples)))) / 32768,
        .peak = @as(f64, @floatFromInt(peak)) / 32768,
        .rgb5 = @as([]const u8, &hash),
        .trace = if (trace_on) trace else null,
    }, .{}, out);
    try out.writeByte(10);
    try out.flush();
}
