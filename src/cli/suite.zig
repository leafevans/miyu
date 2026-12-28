// SPDX-License-Identifier: MPL-2.0
//! Hardware test suite runner: classify serial-text and scored-menu
//! compatibility suite results.
//!
//! Run `zig build suite -- <blargg|mooneye|mgba> ROM [frames] [gb|gbc|gbc_auto|gba]`.
//! The command prints one JSON object with status, reason, frame count and, for
//! the scored-menu suite, the scored group totals. The three suite identifiers
//! are the allowed compatibility-runner names; classification itself stays
//! behaviour-based.
const std = @import("std");
const miyu = @import("miyu");
const persistence = @import("persistence.zig");
const Suite = enum { blargg, mooneye, mgba };
const Status = enum { pass, fail, timeout, unsupported };
const Result = struct {
    status: Status = .timeout,
    reason: []const u8 = "frame limit",
    frames: u32 = 0,
    model: miyu.Model,
    groups: u16 = 0,
    passed: u32 = 0,
    total: u32 = 0,

    fn finish(self: *Result, status: Status, reason: []const u8) void {
        self.status = status;
        self.reason = reason;
    }
};

// Accumulate serial bytes until CR or LF, then classify the completed line.
const Line = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn push(self: *Line, byte: u8) ?Status {
        if (byte != 10 and byte != 13) {
            if (self.len < self.buf.len) self.buf[self.len] = byte;
            self.len += 1;
            return null;
        }
        defer self.len = 0;
        if (self.len > self.buf.len) return null;
        const text = std.mem.trim(u8, self.buf[0..self.len], " \t");
        if (std.mem.eql(u8, text, "Passed") or std.mem.eql(u8, text, "Passed all tests")) return .pass;
        if (std.mem.eql(u8, text, "Failed") or std.mem.startsWith(u8, text, "Failed #") or std.mem.startsWith(u8, text, "Failed tests:")) return .fail;
        return null;
    }
};

fn runGameBoy(m: *miyu.GameBoy, suite: Suite, limit: u32, result: *Result) !void {
    var line: Line = .{};
    var running = false;
    var failure_bytes: u8 = 0;
    while (result.frames < limit) {
        result.frames += 1;
        while (m.cycles < @as(u64, result.frames) * 70224) {
            const pc = m.cpu.pc;
            const transferring = m.bus.serial.remaining != 0;
            _ = try m.step();
            // SB shifts during transfer; the completed outgoing byte is kept
            // in `serial.outgoing` for the inspectors below.
            const byte = m.bus.serial.outgoing;
            const completed = transferring and m.bus.serial.remaining == 0 and m.bus.io[1] == 0xff;
            if (suite == .mooneye) {
                // Early serial-check failures send six $42 bytes without BC/DE/HL.
                if (completed) {
                    failure_bytes = if (byte == 0x42) failure_bytes + 1 else 0;
                    if (failure_bytes == 6) return result.finish(.fail, "Mooneye serial failure");
                }
                const cpu = &m.cpu;
                const pass = cpu.bc == 0x0305 and cpu.de == 0x080d and cpu.hl == 0x1522;
                const fail = cpu.bc == 0x4242 and cpu.de == 0x4242 and cpu.hl == 0x4242;
                if ((pass or fail) and cpu.pc == pc +% 1 and m.bus.read(pc) == 0x40)
                    return result.finish(if (pass) .pass else .fail, "Mooneye LD B,B + registers");
                continue;
            }
            // The SRAM status test writes $80 before the signature. Never accept
            // zero-filled RAM.
            const ram = m.bus.sram[0..4];
            if (m.bus.ram_size >= 4 and std.mem.eql(u8, ram[1..], "\xde\xb0\x61")) {
                if (ram[0] == 0x80) running = true;
                if (running and ram[0] < 0x80) return result.finish(if (ram[0] == 0) .pass else .fail, "Blargg SRAM status");
                if (ram[0] == 0x81) return result.finish(.unsupported, "requires reset");
            }
            if (!running and completed) {
                if (line.push(byte)) |status| return result.finish(status, "Blargg serial line");
            }
        }
    }
}

// BG1 screen block 1 stores menu text as ASCII offsets from space.
fn mgbaRow(m: *miyu.GameBoyAdvance, y: usize) [32]u8 {
    var text: [32]u8 = undefined;
    for (&text, 0..) |*ch, x| {
        const at = 0x800 + 64 * y + 2 * x;
        const tile = std.mem.readInt(u16, m.bus.vram[at..][0..2], .little) & 1023;
        ch.* = if (tile < 95) @intCast(tile + 32) else 0;
    }
    return text;
}

fn mgbaScore(text: []const u8) ?u32 {
    const digits = std.mem.trim(u8, text, " ");
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

fn runAdvance(core: *miyu.Core, limit: u32, result: *Result) !void {
    const m = &core.gba;
    var index: usize = 0;
    var name: [32]u8 = undefined;
    var active = false;
    var previous: [32]u8 = @splat(0);
    var key: u16 = 0;
    while (result.frames < limit) {
        result.frames += 1;
        core.setKeys(key);
        _ = try core.runFrame();
        if (key != 0) {
            key = 0;
            continue;
        }
        if (!std.mem.startsWith(u8, &mgbaRow(m, 0), "  Game Boy Advance Test Suite")) continue;
        const header = mgbaRow(m, 1);
        defer previous = header;
        if (!std.mem.eql(u8, &previous, &header)) continue;
        if (!active) {
            if (!std.mem.startsWith(u8, &header, "Select suite")) continue;
            if (index >= 16) return result.finish(.unsupported, "unknown menu layout");
            if (index > 0 and mgbaRow(m, index + 2)[0] == 62) {
                key = 128; // Down
                continue;
            }
            name = mgbaRow(m, index + 3);
            if (name[0] != 62) continue;
            // The last group is visual and has no automated total.
            if (std.mem.eql(u8, std.mem.trim(u8, &name, " "), ">Video tests")) {
                if (index == 0) return result.finish(.unsupported, "no scored groups");
                return result.finish(if (result.passed == result.total) .pass else .fail, "mGBA scored groups only; excludes Video tests");
            }
            active = true;
            key = 1; // A
        } else {
            if (!std.mem.eql(u8, header[0..21], name[1..22]) or header[25] != 47 or mgbaRow(m, 3)[0] != 62) continue;
            const passed = mgbaScore(header[21..25]) orelse continue;
            const total = mgbaScore(header[26..30]) orelse continue;
            if (total == 0 or passed > total) continue;
            std.debug.print("{s} {d} {d}\n", .{ name[1..22], passed, total });
            result.passed += passed;
            result.total += total;
            result.groups += 1;
            index += 1;
            active = false;
            key = 2; // B
        }
    }
}

fn run(init: std.process.Init, suite: Suite, path: []const u8, limit: u32, result: *Result) !void {
    const arena = init.arena.allocator();
    const rom = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(32 * 1024 * 1024));
    if ((suite == .mgba) != (result.model == .gba)) return error.ModelMismatch;
    if (suite == .mgba and std.mem.find(u8, rom, "Game Boy Advance Test Suite") == null) return error.UnknownSuite;
    const core = try arena.create(miyu.Core);
    core.* = try .init(result.model, rom);
    if (suite == .mgba) {
        // Suite logs per-case PASS/FAIL via the debug console; report only
        // failures so stdout's JSON summary stays machine-readable and failing
        // case names reach stderr.
        core.gba.bus.debug_sink = debugFailSink;
        core.gba.bus.debug_sink_ctx = null;
        return runAdvance(core, limit, result);
    }
    return runGameBoy(&core.gb, suite, limit, result);
}

fn debugFailSink(_: ?*anyopaque, _: u8, text: []const u8) void {
    // The suite's savprintf lines end in ": FAIL"; report only those.
    if (std.mem.indexOf(u8, text, "FAIL") != null) std.debug.print("{s}\n", .{text});
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (try persistence.probePath(init.io, args)) return;
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buf);
    const out = &stdout.interface;
    if (args.len < 3 or args.len > 5) return error.ExpectedSuiteRomFramesModel;
    const suite = std.meta.stringToEnum(Suite, args[1]) orelse return error.InvalidSuite;
    const limit = if (args.len >= 4) try std.fmt.parseInt(u32, args[3], 10) else 3600;
    var result: Result = .{ .model = if (args.len == 5) std.meta.stringToEnum(miyu.Model, args[4]) orelse return error.InvalidModel else if (suite == .mgba) .gba else if (std.ascii.endsWithIgnoreCase(args[2], ".gbc")) .gbc else .gb };
    run(init, suite, args[2], limit, &result) catch |err| result.finish(.unsupported, @errorName(err));
    try std.json.Stringify.value(result, .{}, out);
    try out.writeByte(10);
    try out.flush();
}

test "Blargg requires complete terminal lines" {
    var line: Line = .{};
    for ("Not Passed\nPassed?\nPassed") |byte| try std.testing.expect(line.push(byte) == null);
    try std.testing.expect(line.push(10) == .pass);
    for ("Failed #2") |byte| try std.testing.expect(line.push(byte) == null);
    try std.testing.expect(line.push(10) == .fail);
}

test "mGBA score must be numeric" {
    try std.testing.expect(mgbaScore("  25") == 25);
    try std.testing.expect(mgbaScore("4321") == 4321);
    try std.testing.expect(mgbaScore("    ") == null);
    try std.testing.expect(mgbaScore("1_00") == null);
}
