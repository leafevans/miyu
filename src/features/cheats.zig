// SPDX-License-Identifier: MPL-2.0
//! GameShark, Game Genie, CodeBreaker and Action Replay cheat sets for GB/GBC
//! and GBA. One platform per set; static patches reach a caller-owned ROM copy
//! via `patchRom` before `Core.init`, and GBA static IO writes go through the IO
//! bus. GBA PC-hit codes (CodeBreaker type 1, GameShark 0xF, PARv3 0xC4) install
//! a host-only exact `hook_pc` instead of a runtime operation; the host drives
//! it with a Core step hook so the set is applied only at a matching PC. A
//! second conflicting hook fails with `error.MultipleHooks`. Unsupported: PAR
//! slowdown, disable-type conditional actions, game ID checks, and conditional
//! ROM patches whose operands are not readable from the ROM mirror during
//! `patchRom` (those conditional bodies are skipped).
const crypto = @import("cheat_crypto.zig");
const std = @import("std");
const Core = @import("../core.zig").Core;
const Self = @This();

/// Cheat text syntax, one format per line. `gb_*` formats decode GB; `_raw`
/// variants skip TEA decryption; `vba` is the GBA `AAAAAAAA:VV...` line shape.
pub const HookRange = struct { start: u32, end: u32 };

pub const Format = enum { gb_gameshark, game_genie, codebreaker, gameshark, gameshark_raw, action_replay, action_replay_raw, vba, gb_vba, gb_codebreaker };
const Op = enum { write, add, bit_or, bit_and, eq, ne, gt, lt, le, ge, signed_lt, signed_gt, bits, keys, never, jump, pointer, patch, bank };
const Code = struct {
    address: u32,
    value: u32,
    width: u8 = 1,
    op: Op = .write,
    compare: ?u8 = null,
    repeat: u32 = 1,
    step: u32 = 0,
    increment: u32 = 0,
    button: bool = false,
    continuation: bool = false,
    block_span: bool = false,
    /// Static PAR v3 IO-register write (address in 0x04000000..0x04000400).
    io: bool = false,
};
const Pending = struct {
    format: Format,
    kind: enum { list, addresses, slide, button, patch },
    code: Code,
    remaining: u32 = 1,
    first: bool = true,
};

/// Decoded operations in load order; only `codes[0..len]` are live.
codes: [256]Code = undefined,
len: usize = 0,
/// True once any line selected a GB format; mixing GB and GBA is rejected.
gb: bool = false,
/// Host activator state for button-activated codes (see setButton).
button: bool = false,
/// Current GBA GameShark key; replaced by a DEADFACE master code.
gsa: crypto.Key = crypto.gsa,
/// Current GBA Action Replay key; replaced by a DEADFACE master code.
par: crypto.Key = crypto.par,
/// CodeBreaker cipher state, installed by a type-9 master code.
breaker: ?crypto.Breaker = null,
/// A multi-line code awaiting its remaining lines.
pending: ?Pending = null,
/// Index of the open conditional block, or null outside one.
block: ?usize = null,
/// Cipher format chosen by `addAuto` (or a file directive); null lets the next
/// 32-bit GBA line probe GameShark, Action Replay and their raw variants.
auto_format: ?Format = null,
/// Optional PC hook: apply this set only when the pre-step PC equals this
/// address (or lies in `hook_pc..hook_end`), instead of once per frame. Native
/// PC-hit cheat codes install an exact hook here; a host directive may widen it
/// to an inclusive range. See `addNativeHook` and `setHookRange`.
hook_pc: ?u32 = null,
/// Optional inclusive end PC for a hook range; null means exact `hook_pc`.
hook_end: ?u32 = null,
/// Additional merged hook ranges beyond the primary `hook_pc`/`hook_end` pair,
/// appended by `appendSet` for distinct hooks in other enabled sets.
extra_hooks: [7]HookRange = undefined,
extra_hook_len: usize = 0,

/// Gates button-activated codes; they run only while the activator is held.
pub fn setButton(self: *Self, pressed: bool) void {
    self.button = pressed;
}

/// Installs an exact native PC-hit hook. Repeating an address covered by the
/// existing hook (or range) is accepted; a different existing hook fails with
/// `error.MultipleHooks`.
fn addNativeHook(self: *Self, address: u32) !void {
    if (self.hook_pc) |first| {
        const last = self.hook_end orelse first;
        if (address >= first and address <= last) return;
        return error.MultipleHooks;
    }
    self.hook_pc = address;
    self.hook_end = null;
}

/// Installs a host PC hook range (inclusive; null `end` means exact). An exact
/// duplicate is accepted; any other existing hook fails with
/// `error.MultipleHooks`.
pub fn setHookRange(self: *Self, first: u32, last: ?u32) !void {
    if (self.hook_pc) |existing| {
        if (existing == first and (self.hook_end orelse existing) == (last orelse first)) return;
        return error.MultipleHooks;
    }
    self.hook_pc = first;
    self.hook_end = last;
}

/// Replaces the set atomically. Blank lines and `#` comments are skipped; any
/// malformed, unsupported or unfinished line returns its decode error (or
/// `error.IncompleteCode`) and keeps the previous set live.
pub fn load(self: *Self, format: Format, text: []const u8) !void {
    var next: Self = .{};
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const code = std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len], " \t");
        if (code.len != 0) try next.add(format, code);
    }
    if (next.pending != null or next.block != null) return error.IncompleteCode;
    self.* = next;
}

/// Appends one physical line, keeping earlier accepted lines. A multi-line code
/// stays pending/inactive until closed; mixing platforms or starting another
/// format while pending errors (`MixedPlatforms`/`IncompleteCode`), and other
/// decode errors keep earlier lines.
pub fn add(self: *Self, format: Format, text: []const u8) !void {
    const line = std.mem.trim(u8, text, " \t\r\n");
    const gb = switch (format) {
        .gb_gameshark, .game_genie, .gb_vba, .gb_codebreaker => true,
        else => false,
    };
    if ((self.len != 0 or self.pending != null or self.breaker != null) and self.gb != gb) return error.MixedPlatforms;
    if (self.pending) |p| if (p.format != format) return error.IncompleteCode;
    if (format == .vba) return self.addVba(line);
    if (gb) {
        if (self.len == self.codes.len) return error.TooManyCodes;
        self.codes[self.len] = try decodeGb(format, line);
        self.len += 1;
        self.gb = true;
        return;
    }
    if (line.len < 8) return error.InvalidCode;
    var a = try hex(line[0..8]);
    const operand = std.mem.trimStart(u8, line[8..], " \t");
    const digits: usize = if (format == .codebreaker) 4 else 8;
    if (operand.len != digits) return error.InvalidCode;
    var b = try hex(operand);
    const is_par = format == .action_replay or format == .action_replay_raw;
    switch (format) {
        .gameshark => crypto.tea(&a, &b, self.gsa),
        .action_replay => crypto.tea(&a, &b, self.par),
        .codebreaker => if (self.breaker) |*key| key.decrypt(&a, &b),
        else => {},
    }
    if (self.pending) |p| return self.finish(p, a, b);
    if (format == .codebreaker) return self.cb(a, b);
    // DEADFACE is the master-code hook: the low half of the value reseeds the key.
    if (a == 0xdeadface) {
        const key = crypto.reseed(is_par, @truncate(b));
        if (is_par) self.par = key else self.gsa = key;
        return;
    }
    if (is_par) return self.replay(format, a, b);
    const address = a & 0xfffffff;
    switch (a >> 28) {
        3 => try self.start(.{ .format = format, .kind = .addresses, .remaining = a & 0xffff, .code = .{ .address = 0, .value = b, .width = 4 } }),
        6 => try self.romPatch(a, b),
        8 => {
            const width = (a >> 20) & 15;
            if (width != 1 and width != 2) return error.UnsupportedCode;
            try self.push(.{ .button = true, .address = a & 0x0f0fffff, .width = @intCast(width), .value = b });
        },
        14 => try self.push(.{ .op = .eq, .width = 2, .address = b & 0xfffffff, .value = a & 0xffff, .repeat = (a >> 16) & 255 }),
        15 => try self.addNativeHook(0x08000000 | (a & 0x01ffffff)),
        else => try self.push(switch (a >> 28) {
            0...2 => .{ .address = address, .width = @as(u8, 1) << @intCast(a >> 28), .value = b },
            13 => .{ .address = address, .width = 2, .value = b & 0xffff, .op = switch (b >> 20) {
                0 => .eq,
                1 => .ne,
                2 => .le,
                3 => .ge,
                else => return error.UnsupportedCode,
            } },
            else => return error.UnsupportedCode,
        }),
    }
}

/// Decode one GBA VBA `AAAAAAAA:VV...` line (1/2/4 value bytes). ROM addrs
/// in 0x08000000..0x0DFFFFFF become static patches; other addrs use the
/// normal write path. Three-byte values are rejected.
fn addVba(self: *Self, line: []const u8) !void {
    if (line.len < 11 or line[8] != ':') return error.InvalidCode;
    const address = try hex(line[0..8]);
    const digits = line[9..];
    if (digits.len != 2 and digits.len != 4 and digits.len != 8) return error.InvalidCode;
    const width: u8 = @intCast(digits.len / 2);
    const value = try hex(digits);
    if (address >= 0x08000000 and address < 0x0e000000) {
        if (self.block != null) return error.UnsupportedCode;
        // ROM mirrors repeat every 32 MiB; patchRom takes file offsets.
        return self.push(.{ .address = (address - 0x08000000) & 0x01ffffff, .width = width, .value = value, .op = .patch });
    }
    // VBA can also write the GBA IO page directly; the engine's static IO
    // path supports 1/2/4-byte writes within 0x04000000..0x040003FF.
    const io = address >= 0x04000000 and address < 0x04000400;
    try self.push(.{ .address = address, .width = width, .value = value, .io = io });
}

/// Parse one undirected GBA code line. VBA (`AAAAAAAA:VV`) and CodeBreaker
/// (4-digit operand) shapes match first; 32-bit lines use the selected/
/// detected cipher, or probe GameShark, Action Replay + both raw variants,
/// scoring by a probability heuristic. First 32-bit decode locks the format.
pub fn addAuto(self: *Self, text: []const u8) !void {
    const line = std.mem.trim(u8, text, " \t\r\n");
    if (line.len == 0) return error.InvalidCode;
    // GB lines: Game Genie AAA-BBB-CCC / AAA-BBB, CodeBreaker AAAAAA-VV,
    // VBA AAA:VV, classic 8-hex GameShark. Disjoint from GBA VBA/CodeBreaker
    // shapes, so text + libretro files mix sets free-form.
    if (line.len == 7 and line[3] == '-') return self.add(.game_genie, line);
    if (line.len == 11 and line[3] == '-' and line[7] == '-') return self.add(.game_genie, line);
    if (line.len == 9 and line[6] == '-') return self.add(.gb_codebreaker, line);
    if (line.len == 7 and line[4] == ':') return self.add(.gb_vba, line);
    var all_hex = true;
    for (line) |c| if (!isHexDigit(c)) {
        all_hex = false;
        break;
    };
    if (all_hex and line.len == 8) return self.add(.gb_gameshark, line);
    if (line.len > 8 and line[8] == ':') return self.add(.vba, line);
    if (line.len < 8) return error.InvalidCode;
    _ = try hex(line[0..8]);
    const rest = std.mem.trimStart(u8, line[8..], " \t");
    if (rest.len == 0) return error.InvalidCode;
    var digits: usize = 0;
    while (digits < rest.len and isHexDigit(rest[digits])) : (digits += 1) {}
    if (digits != rest.len) return error.InvalidCode;
    if (digits == 4) return self.add(.codebreaker, line);
    if (digits != 8) return error.InvalidCode;
    if (self.auto_format) |format| switch (format) {
        .gameshark, .gameshark_raw, .action_replay, .action_replay_raw => return self.add(format, line),
        else => {},
    };
    const a = try hex(line[0..8]);
    const b = try hex(rest);
    var best: Format = .gameshark;
    var best_score: i32 = std.math.minInt(i32);
    var o1 = a;
    var o2 = b;
    crypto.tea(&o1, &o2, crypto.gsa);
    var score = gamesharkScore(o1, o2);
    if (score > best_score) {
        best_score = score;
        best = .gameshark;
    }
    o1 = a;
    o2 = b;
    crypto.tea(&o1, &o2, crypto.par);
    score = actionReplayScore(o1, o2);
    if (score > best_score) {
        best_score = score;
        best = .action_replay;
    }
    score = gamesharkScore(a, b);
    if (score > best_score) {
        best_score = score;
        best = .gameshark_raw;
    }
    score = actionReplayScore(a, b);
    if (score > best_score) {
        best_score = score;
        best = .action_replay_raw;
    }
    try self.add(best, line);
    self.auto_format = best;
}

fn isHexDigit(c: u8) bool {
    return switch (c) {
        '0'...'9', 'a'...'f', 'A'...'F' => true,
        else => false,
    };
}

/// Address heuristic: how plausible a decoded GBA address looks as a cheat
/// target.
fn addressScore(address: u32) i32 {
    const offset = address & 0x00ffffff;
    return switch (address >> 24) {
        0 => -0x80,
        2 => if (offset > 0x40000) -0x40 else 0x20,
        3 => if (offset > 0x8000) -0x40 else 0x20,
        4 => if (offset > 0x400) -0x80 else 0x10,
        5, 6, 7 => -0x8,
        8...13 => -0x8,
        14, 15 => if (offset > 0x20000) -0x80 else -0x8,
        else => -0xc0,
    };
}

/// Scores a GameShark candidate; higher values are more plausible.
fn gamesharkScore(op1: u32, op2: u32) i32 {
    if (op2 == 0x001dc0de) return 0x100;
    var p: i32 = 0;
    const address = op1 & 0x0fffffff;
    switch (op1 >> 28) {
        0 => {
            p += 0x20;
            if (op2 & 0xffffff00 != 0) p -= 0x10;
            p += addressScore(address);
        },
        1 => {
            p += 0x20;
            if (op2 & 0xffff0000 != 0) p -= 0x10;
            p += addressScore(address);
        },
        2 => {
            p += 0x20;
            p += addressScore(address);
        },
        3 => {
            p += 0x20;
            if (op2 & 0xcfff0000 != 0) p -= 0x10;
        },
        6 => {
            p += 0x20;
            if (op2 & 0xcfff0000 != 0) p -= 0x10;
        },
        8 => p += 0x10,
        13 => {
            p += 0x20;
            if (op2 & 0xffcf0000 != 0) p -= 0x10;
            p += addressScore(address);
        },
        14 => {
            p += 0x20;
            p += addressScore(op2);
            if (op1 & 0x0f000000 != 0) p -= 0x10;
        },
        15 => {
            p += 0x20;
            if (op2 & 0xffff0000 != 0) p -= 0x10;
        },
        else => p -= 0x40,
    }
    return p;
}

/// Scores a Pro Action Replay candidate; higher values are more plausible.
fn actionReplayScore(op1: u32, op2: u32) i32 {
    if (op2 == 0x001dc0de) return 0x100;
    if (op1 == 0xdeadface and (op2 & 0xffff0000) == 0) return 0x100;
    var p: i32 = 0;
    if (op1 == 0) {
        p += 0x40;
        const address = parAddr(op2);
        switch (op2 & 0xfe000000) {
            0x80000000, 0x82000000, 0x84000000 => p += addressScore(address),
            0x18000000, 0x1a000000, 0x1c000000, 0x1e000000 => {},
            0x00000000, 0x08000000, 0x10000000, 0x12000000, 0x14000000, 0x40000000, 0x60000000 => {
                if (op2 & 0x01000000 != 0) p -= 0x40;
            },
            else => p -= 0x40,
        }
        return p;
    }
    const width: u5 = @intCast((op1 & 0x06000000) >> 22);
    const mask: u32 = if (width == 0) 0 else (@as(u32, 1) << width) - 1;
    if (op1 & 0x38000000 != 0) {
        p += 0x20;
        if (width >= 24) return 0;
        if (op2 & ~mask != 0) p -= 0x10;
    } else {
        const address = parAddr(op1);
        p += 0x20;
        switch (op1 & 0xc0000000) {
            0x80000000 => {
                if (op2 & ~mask != 0) p -= 0x10;
                p += addressScore(address);
                if (op1 & 0x01000000 != 0) return 0;
            },
            0x00000000, 0x40000000 => {
                p += addressScore(address);
                if (op1 & 0x01000000 != 0) return 0;
            },
            0xc0000000 => {},
            else => unreachable,
        }
    }
    return p;
}

/// True when the set holds no unfinished multi-line code or open block.
pub fn complete(self: *const Self) bool {
    return self.pending == null and self.block == null;
}

fn check(addr: u32, width: u8) !void {
    // Only GBA RAM and video memory are writable; ROM, IO and save registers are rejected.
    switch (addr >> 24) {
        2, 3, 5, 6, 7 => {},
        else => return error.UnsupportedAddress,
    }
    if (addr % width != 0) return error.UnalignedAddress;
}

fn push(self: *Self, c: Code) !void {
    if (self.len == self.codes.len) return error.TooManyCodes;
    switch (c.op) {
        .patch, .jump, .keys, .never => {},
        .pointer => try check(c.address, 4),
        else => {
            if (c.io) {
                if (c.address < 0x04000000 or c.address >= 0x04000400) return error.UnsupportedAddress;
                if (c.address % c.width != 0) return error.UnalignedAddress;
            } else try check(c.address, c.width);
            if (c.op == .write) {
                if (c.repeat == 0 or c.repeat > 65536 or c.step % c.width != 0) return error.InvalidRange;
                const last = @as(u64, c.address) + @as(u64, c.step) * (c.repeat - 1) + c.width - 1;
                if (last >> 24 != c.address >> 24) return error.InvalidRange;
            }
        },
    }
    self.codes[self.len] = c;
    self.len += 1;
}

fn start(self: *Self, p: Pending) !void {
    if (p.remaining == 0) return error.InvalidRange;
    if (p.remaining > self.codes.len - self.len) return error.TooManyCodes;
    if (p.kind == .list and (p.code.address & 0xffffff) + 2 * p.remaining > 0x1000000) return error.InvalidRange;
    self.pending = p;
}

fn finish(self: *Self, pending: Pending, a: u32, b: u32) !void {
    const len = self.len;
    errdefer self.len = len;
    var p = pending;
    var c = p.code;
    switch (p.kind) {
        .list, .addresses => {
            const values = if (p.kind == .list) [3]u32{ a >> 16, a & 65535, b } else [3]u32{ a, b, 0 };
            for (values[0..if (p.kind == .list) @as(usize, 3) else 2]) |v| {
                if (p.kind == .list) {
                    c.address = p.code.address;
                    c.value = @byteSwap(@as(u16, @truncate(v)));
                    p.code.address += 2;
                } else c.address = v;
                c.continuation = !p.first;
                try self.push(c);
                p.first = false;
                p.remaining -= 1;
                if (p.remaining == 0) break;
            }
            if (p.remaining != 0) {
                self.pending = p;
                return;
            }
        },
        .patch => try self.romPatch(c.address, a),
        .button => {
            c.value = a;
            c.button = true;
            try self.push(c);
        },
        .slide => {
            if (p.format == .codebreaker) {
                c.repeat = a & 65535;
                c.increment = a >> 16;
                c.step = b;
            } else {
                c.value = a;
                c.repeat = (b >> 16) & 255;
                c.increment = b >> 24;
                c.step = (b & 65535) * c.width;
            }
            try self.push(c);
        },
    }
    self.pending = null;
}

fn romPatch(self: *Self, a: u32, b: u32) !void {
    if (self.block != null) return error.UnsupportedCode;
    try self.push(.{ .address = (a & 0xffffff) << 1, .width = 2, .value = b, .op = .patch });
}

fn cb(self: *Self, a: u32, b: u32) !void {
    const address = a & 0xfffffff;
    switch (a >> 28) {
        1 => {
            // Executable hook: exact host hook at the decoded ROM address.
            try self.addNativeHook(0x08000000 | (a & 0x01ffffff));
            return;
        },
        4, 5 => return self.start(.{ .format = .codebreaker, .kind = if (a >> 28 == 4) .slide else .list, .remaining = if (a >> 28 == 4) 1 else b, .code = .{ .address = address, .value = b, .width = 2 } }),
        9 => {
            self.breaker = crypto.Breaker.init(a, b);
            return;
        },
        13 => {
            if (address != 0x20) return error.UnsupportedCode;
            return self.push(.{ .address = 0x04000130, .value = b, .op = .keys, .width = 2 });
        },
        else => {},
    }
    const op: Op = switch (a >> 28) {
        2 => .bit_or,
        3, 8 => .write,
        6 => .bit_and,
        7 => .eq,
        10 => .ne,
        11 => .gt,
        12 => .lt,
        14 => .add,
        15 => .bits,
        else => return error.UnsupportedCode,
    };
    try self.push(.{ .op = op, .address = a & 0xfffffff, .width = if (a >> 28 == 3) 1 else 2, .value = b });
}

fn parAddr(a: u32) u32 {
    return (a & 0xfffff) | ((a << 4) & 0xf000000);
}

fn replay(self: *Self, format: Format, a: u32, b: u32) !void {
    if (a == 0) {
        const tag = b >> 24;
        switch (tag) {
            0x40, 0x60 => {
                const i = self.block orelse return error.InvalidCode;
                const parent = self.codes[i].step;
                if (tag == 0x60) {
                    if (self.codes[i].op == .jump) return error.InvalidCode;
                    try self.push(.{ .op = .jump, .address = 0, .value = 0, .step = parent });
                    self.block = self.len - 1;
                } else self.block = if (parent == 0) null else parent - 1;
                self.codes[i].repeat = @intCast(self.len - i - 1);
                return;
            },
            0x18, 0x1a, 0x1c, 0x1e => return self.start(.{ .format = format, .kind = .patch, .code = .{ .address = b, .value = 0 } }),
            0x10, 0x12, 0x14, 0x80, 0x82, 0x84 => return self.start(.{ .format = format, .kind = if (tag < 0x80) .button else .slide, .code = .{ .address = parAddr(b), .value = 0, .width = @as(u8, 1) << @as(u2, @truncate(tag >> 1)) } }),
            else => return error.UnsupportedCode,
        }
    }
    if (a >> 24 == 0xC4) {
        // PARv3 hook master: exact host hook at the masked ROM address.
        try self.addNativeHook(0x08000000 | (a & 0x01fffffe));
        return;
    }
    if (a & 0x01000000 != 0 and (a & 0xfe000000) != 0xc6000000) return error.UnsupportedCode;
    if (b == 0x001dc0de) return error.UnsupportedCode;
    const action = a >> 30;
    const width = @as(u8, 1) << @as(u2, @truncate(a >> 25));
    const value = b & switch (width) {
        1 => @as(u32, 255),
        2 => @as(u32, 65535),
        else => @as(u32, 0xffffffff),
    };
    var c: Code = .{ .address = parAddr(a), .width = width, .value = value };
    const cond = (a >> 27) & 7;
    if (cond != 0) {
        if (action == 3) return error.UnsupportedCode;
        const ops = [_]Op{ .never, .eq, .ne, .signed_lt, .signed_gt, .lt, .gt, .bits };
        c.op = if (width > 4) .never else ops[cond];
        c.repeat = action + 1;
        if (action == 2) {
            c.block_span = true;
            c.step = if (self.block) |i| @intCast(i + 1) else 0;
            try self.push(c);
            self.block = self.len - 1;
            return;
        }
    } else {
        if (action != 3 and width > 4) return error.UnsupportedCode;
        const extra = if (action != 3 and width < 4) b >> @intCast(width * 8) else 0;
        switch (action) {
            0 => {
                c.repeat = extra + 1;
                c.step = width;
            },
            1 => {
                c.op = .pointer;
                c.step = extra * width;
            },
            2 => c.op = .add,
            3 => {
                // PAR3_BASE_OTHER: static GBA IO write. 0xC6/0xC7 select a
                // one- or two-byte operand and the low 24 bits are the offset.
                c.io = true;
                c.op = .write;
                c.address = 0x04000000 | (a & 0x00ffffff);
                c.width = @intCast(((a >> 24) & 1) + 1);
                c.value = b & switch (c.width) {
                    1 => @as(u32, 0xff),
                    else => @as(u32, 0xffff),
                };
                c.repeat = 1;
                c.step = 0;
            },
            else => unreachable,
        }
    }
    try self.push(c);
}

fn hex(s: []const u8) !u32 {
    var n: u32 = 0;
    for (s) |c| {
        const digit = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.InvalidCode,
        };
        n = n << 4 | digit;
    }
    return n;
}

fn decodeGb(format: Format, line: []const u8) !Code {
    if (format == .gb_vba or format == .gb_codebreaker) {
        const n: usize = if (format == .gb_vba) 4 else 6;
        if (line.len != n + 3 or line[n] != (if (n == 4) @as(u8, ':') else '-')) return error.InvalidCode;
        const address = (try hex(line[0..n])) & 65535;
        if (address < 0x8000) return error.UnsupportedAddress;
        return .{ .address = address, .value = try hex(line[n + 1 ..]) };
    }
    if (format == .game_genie) {
        if ((line.len != 7 and line.len != 11) or line[3] != '-') return error.InvalidCode;
        const x = try hex(line[0..3]);
        const y = try hex(line[4..7]);
        const address = ((y ^ 15) & 15) << 12 | (x & 15) << 8 | (y >> 4);
        if (address >= 0x8000) return error.UnsupportedAddress;
        var code: Code = .{ .op = .patch, .address = address, .value = x >> 4 };
        if (line.len == 11) {
            if (line[7] != '-') return error.InvalidCode;
            const z = try hex(line[8..]);
            const byte: u8 = @intCast(((z >> 4) & 0xf0) | (z & 15));
            code.compare = ((byte >> 2) | (byte << 6)) ^ 0xba;
        }
        return code;
    }
    if (line.len != 8) return error.InvalidCode;
    const a = try hex(line);
    const address = @byteSwap(@as(u16, @truncate(a)));
    const bank = a >> 24;
    if (bank >= 0x90 and bank <= 0x97 and address >= 0xd000 and address < 0xe000) return .{ .op = .bank, .address = address, .value = (a >> 16) & 255, .step = @max(bank & 7, 1) };
    if (bank != 1) return error.UnsupportedCode;
    if (address < 0x8000) return error.UnsupportedAddress;
    return .{ .address = address, .value = (a >> 16) & 255 };
}

/// True when at least one decoded operation is a static ROM patch. Hooks and
/// runtime writes do not count.
pub fn hasRomPatches(self: *const Self) bool {
    for (self.codes[0..self.len]) |code| if (code.op == .patch) return true;
    return false;
}

/// Applies static patch codes to a caller-owned writable ROM before Core.init.
/// GBA patches write a little-endian halfword at the code's doubled address
/// when it fits; GB patches write one byte per 16 KiB bank, below 0x4000 bank 0
/// only, honoring the optional Game Genie compare byte. Does nothing while a
/// set is incomplete.
fn romCondition(code: Code, rom: []const u8) ?bool {
    if (code.address < 0x08000000 or code.address >= 0x0e000000) return null;
    const offset = @as(usize, code.address - 0x08000000) & 0x1ffffff;
    if (offset + code.width > rom.len) return null;
    const old: u32 = switch (code.width) {
        1 => rom[offset],
        2 => std.mem.readInt(u16, rom[offset..][0..2], .little),
        4 => std.mem.readInt(u32, rom[offset..][0..4], .little),
        else => return null,
    };
    const v = code.value;
    return switch (code.op) {
        .eq => old == v,
        .ne => old != v,
        .gt => old > v,
        .lt => old < v,
        .ge => old >= v,
        .le => old <= v,
        .bits => old & v != 0,
        .signed_lt => signed(old, code.width) < signed(v, code.width),
        .signed_gt => signed(old, code.width) > signed(v, code.width),
        else => null,
    };
}

fn isCondition(op: Op) bool {
    return switch (op) {
        .eq, .ne, .gt, .lt, .le, .ge, .signed_lt, .signed_gt, .bits, .keys, .never => true,
        else => false,
    };
}

pub fn patchRom(self: *const Self, rom: []u8) void {
    if (self.pending != null or self.block != null) return;
    if (self.gb) {
        for (self.codes[0..self.len]) |code| {
            if (code.op != .patch) continue;
            var pos: usize = code.address;
            while (pos < rom.len) : (pos += 0x4000) {
                if (code.compare == null or code.compare.? == rom[pos]) rom[pos] = @truncate(code.value);
                if (code.address < 0x4000) break;
            }
        }
        return;
    }
    // GBA: evaluate condition blocks statically when they read the ROM mirror.
    // Conditions on RAM/IO/keys are runtime state and conservatively skip the
    // whole conditional body instead of applying its patches unconditionally.
    var pc: usize = 0;
    while (pc < self.len) {
        const code = self.codes[pc];
        pc += 1;
        if (isCondition(code.op)) {
            const pass = romCondition(code, rom) orelse false;
            if (code.block_span) {
                if (!pass) pc += code.repeat;
            } else if (!pass) {
                for (0..code.repeat) |_| {
                    while (pc < self.len and self.codes[pc].continuation) pc += 1;
                    pc += 1;
                }
            }
            continue;
        }
        if (code.op == .jump) {
            pc += code.repeat;
            continue;
        }
        if (code.op != .patch) continue;
        const pos: usize = code.address;
        if (pos + @as(usize, code.width) > rom.len) continue;
        switch (code.width) {
            1 => rom[pos] = @truncate(code.value),
            2 => std.mem.writeInt(u16, rom[pos..][0..2], @truncate(code.value), .little),
            4 => std.mem.writeInt(u32, rom[pos..][0..4], code.value, .little),
            else => {},
        }
    }
}

/// Appends every decoded operation and the cipher state of `other` to this
/// set. Used by the cheat-file library to merge enabled named sets into one
/// bounded `Cheats`; both sets must be complete and on the same platform.
/// Hook-only sets are retained: a distinct hook from another set lands in
/// `extra_hooks` (up to eight distinct ranges), while a set with neither
/// operations nor a hook is a no-op.
pub fn appendSet(self: *Self, other: *const Self) !void {
    if (self.pending != null or self.block != null or other.pending != null or other.block != null) return error.IncompleteCode;
    if (other.len == 0 and other.hook_pc == null) return;
    if (self.len != 0 and self.gb != other.gb) return error.MixedPlatforms;
    if (self.len + other.len > self.codes.len) return error.TooManyCodes;
    @memcpy(self.codes[self.len..][0..other.len], other.codes[0..other.len]);
    self.len += other.len;
    self.gb = other.gb;
    self.gsa = other.gsa;
    self.par = other.par;
    self.breaker = other.breaker;
    self.auto_format = other.auto_format;
    if (other.hook_pc) |pc| {
        const range: HookRange = .{ .start = pc, .end = other.hook_end orelse pc };
        const same = self.hook_pc != null and self.hook_pc.? == pc and (self.hook_end orelse pc) == range.end;
        if (self.hook_pc == null) {
            self.hook_pc = pc;
            self.hook_end = other.hook_end;
        } else if (!same) {
            if (self.extra_hook_len >= self.extra_hooks.len) return error.TooManyHooks;
            self.extra_hooks[self.extra_hook_len] = range;
            self.extra_hook_len += 1;
        }
        for (other.extra_hooks[0..other.extra_hook_len]) |extra| {
            if (self.extra_hook_len >= self.extra_hooks.len) return error.TooManyHooks;
            self.extra_hooks[self.extra_hook_len] = extra;
            self.extra_hook_len += 1;
        }
    }
}

fn signed(v: u32, width: u8) i32 {
    const shift: u5 = @intCast((4 - width) * 8);
    return @as(i32, @bitCast(v << shift)) >> shift;
}

/// Applies every active code to the machine through its bus. Does nothing while
/// a set is incomplete or its platform differs from `core`. Patches are already
/// in the ROM, and every other GBA address is checked against RAM and video
/// memory, so GBA writes reach only EWRAM, IWRAM, palette, VRAM and OAM.
pub fn apply(self: *const Self, core: *Core) void {
    if (self.pending != null or self.block != null) return;
    // Keep the GB and GBA loops in separate non-inline helpers: in Debug builds
    // the inlined bus accessors for both platforms in one frame can exhaust the
    // CLI thread stack. Compare the union tag first so no Core value is copied.
    if (core.* == .gb) {
        if (self.gb) applyGb(self, &core.gb.bus);
        return;
    }
    if (!self.gb) applyGba(self, &core.gba.bus);
}

noinline fn applyGb(self: *const Self, bus: anytype) void {
    var pc: usize = 0;
    while (pc < self.len) {
        const code = self.codes[pc];
        pc += 1;
        if (code.op == .patch or (code.button and !self.button)) continue;
        const addr = code.address;
        const v = code.value;
        if (code.op == .bank) {
            // CGB bank codes select WRAM bank 1-7 directly; DMG has only bank 0.
            if (bus.video.cgb) bus.wram[code.step * 4096 + (addr & 4095)] = @truncate(v);
        } else bus.write(@intCast(addr), @truncate(v));
    }
}

noinline fn applyGba(self: *const Self, bus: anytype) void {
    var pc: usize = 0;
    while (pc < self.len) {
        const code = self.codes[pc];
        pc += 1;
        if (code.op == .patch or (code.button and !self.button)) continue;
        const addr = code.address;
        const v = code.value;
        if (code.op == .jump) {
            pc += code.repeat;
            continue;
        }
        var dest = addr;
        if (code.op == .pointer) {
            dest = std.math.add(u32, bus.read32(addr), code.step) catch continue;
            check(dest, code.width) catch continue;
        }
        const old: u32 = if (code.op == .write or code.op == .pointer or code.op == .never) 0 else switch (code.width) {
            1 => bus.read8(addr),
            2 => bus.read16(addr),
            else => bus.read32(addr),
        };
        var result = switch (code.op) {
            .write, .pointer => v,
            .add => old +% v,
            .bit_or => old | v,
            .bit_and => old & v,
            else => {
                const pass = switch (code.op) {
                    .eq => old == v,
                    .ne => old != v,
                    .gt => old > v,
                    .ge => old >= v,
                    .lt => old < v,
                    .le => old <= v,
                    .signed_lt => signed(old, code.width) < signed(v, code.width),
                    .signed_gt => signed(old, code.width) > signed(v, code.width),
                    .bits => old & v != 0,
                    .keys => old & v == 0,
                    .never => false,
                    else => unreachable,
                };
                if (!pass) {
                    // A failed condition skips the rest of its block or continuation chain.
                    if (code.block_span) {
                        pc += code.repeat;
                    } else {
                        for (0..code.repeat) |_| {
                            pc += 1;
                            while (pc < self.len and self.codes[pc].continuation) pc += 1;
                        }
                    }
                }
                continue;
            },
        };
        for (0..code.repeat) |_| {
            switch (code.width) {
                1 => bus.write8(dest, @truncate(result)),
                2 => bus.write16(dest, @truncate(result)),
                else => bus.write32(dest, result),
            }
            dest +%= code.step;
            result +%= code.increment;
        }
    }
}

test "GBA conditional ROM patches evaluate ROM conditions and skip runtime-dependent ones" {
    var rom: [0x200]u8 = @splat(0);
    rom[0x100] = 0xaa;
    var set: Self = .{};
    set.codes[0] = .{ .op = .eq, .address = 0x08000100, .value = 0xaa, .width = 1, .repeat = 1 };
    set.codes[1] = .{ .op = .patch, .address = 0x100, .value = 0x42, .width = 1 };
    set.codes[2] = .{ .op = .eq, .address = 0x02000000, .value = 0, .width = 1, .repeat = 1 };
    set.codes[3] = .{ .op = .patch, .address = 0x101, .value = 0x99, .width = 1 };
    set.len = 4;
    set.patchRom(&rom);
    try std.testing.expectEqual(@as(u8, 0x42), rom[0x100]);
    try std.testing.expectEqual(@as(u8, 0x00), rom[0x101]); // RAM condition skipped its patch
    rom[0x100] = 0xbb;
    set.patchRom(&rom);
    try std.testing.expectEqual(@as(u8, 0xbb), rom[0x100]); // condition false keeps byte
}

test "GB byte order and conditional bank patches" {
    var rom: [0xc000]u8 = @splat(0);
    rom[0x4001] = 0xba;
    var set: Self = .{};
    try set.load(.game_genie, "aa0-01b-000\nBB1-50F");
    set.patchRom(&rom);
    try std.testing.expect(rom[0x4001] == 0xaa and rom[0x8001] == 0 and rom[0x150] == 0xbb);
    try set.add(.gb_gameshark, "015A34C1");
    var core = try Core.init(.gb, &rom);
    set.apply(&core);
    try std.testing.expect(core.gb.bus.read(0xc134) == 0x5a);
}

test "encrypted GSA and PAR writes, CB condition and rollback" {
    var core = try Core.init(.gba, "test");
    var set: Self = .{};
    try set.load(.gameshark, "19e3e574 0c5d7b68");
    try set.add(.action_replay, "77ca6aee 30b086cf");
    try set.add(.codebreaker, "72000004 ABCD");
    try set.add(.codebreaker, "82000008 FFFF");
    try set.add(.codebreaker, "72000004 0000");
    try set.add(.codebreaker, "32000008 0000");
    try std.testing.expectError(error.UnsupportedCode, set.load(.codebreaker, "32000000 1234\r\n02000000 0000"));
    try std.testing.expectError(error.InvalidCode, set.add(.codebreaker, "G2000000 0000"));
    set.apply(&core);
    const bus = &core.gba.bus;
    try std.testing.expect(bus.read32(0x02000000) == 0x12345678);
    try std.testing.expect(bus.read32(0x02000004) == 0xabcdabcd);
    try std.testing.expect(bus.read16(0x02000008) == 0xffff);
}

test "CB encryption, key combo, list and slide" {
    var core = try Core.init(.gba, "test");
    var set: Self = .{};
    const bus = &core.gba.bus;
    try set.load(.codebreaker, "9300abcd 1234\n474721cdae2d");
    set.apply(&core);
    try std.testing.expectEqual(0xbeef, bus.read16(0x02000050));
    try set.load(.codebreaker, "D0000020 0003\n52000000 0004\n11223344 5566\n77880000 0000\n42000010 1234\n00020003 0004");
    core.setKeys(1);
    set.apply(&core);
    try std.testing.expectEqual(0, bus.read32(0x02000004));
    core.setKeys(3);
    set.apply(&core);
    try std.testing.expectEqual(0x44332211, bus.read32(0x02000000));
    try std.testing.expectEqual(0x88776655, bus.read32(0x02000004));
    try std.testing.expectEqual(0x1238, bus.read16(0x02000018));
    try std.testing.expectError(error.IncompleteCode, set.load(.codebreaker, "42000000 1234"));
    try std.testing.expectError(error.InvalidRange, set.load(.codebreaker, "42fffffe 0001\n00000002 0002"));
}

test "PAR signed blocks, slides, pointer and button" {
    var core = try Core.init(.gba, "test");
    const bus = &core.gba.bus;
    var set: Self = .{};
    try set.load(.action_replay_raw, "98200000 00000000\n00000000 82200010\n00001234 01030001\n00000000 60000000\n42200004 0002abcd\n00000000 40000000\n00000000 14200030\n12345678 00000000");
    bus.write32(0x02000004, 0x02000020);
    set.apply(&core);
    try std.testing.expectEqual(0xabcd, bus.read16(0x02000024));
    try std.testing.expectEqual(0, bus.read32(0x02000030));
    set.setButton(true);
    bus.write8(0x02000000, 0xff);
    set.apply(&core);
    try std.testing.expectEqual(0x1236, bus.read16(0x02000014));
    try std.testing.expectEqual(0x12345678, bus.read32(0x02000030));
    try set.load(.action_replay_raw, "42200004 0002abcd");
    bus.write32(0x02000004, 0x03fffffc);
    const old = bus.read16(0x04000000);
    set.apply(&core);
    try std.testing.expectEqual(old, bus.read16(0x04000000));
}

test "lists, static patch bounds and GB formats" {
    var set: Self = .{};
    var core = try Core.init(.gba, "test");
    try set.load(.gameshark_raw, "30000003 aabbccdd\n02000000 02000004\n02000008 00000000\n60000001 0000cafe\n60000002 0000aaaa");
    set.apply(&core);
    try std.testing.expectEqual(0xaabbccdd, core.gba.bus.read32(0x02000008));
    var rom: [5]u8 = @splat(0);
    set.patchRom(&rom);
    try std.testing.expectEqualSlices(u8, "\x00\x00\xfe\xca\x00", &rom);
    try set.load(.gb_vba, "C123:AF");
    try set.add(.gb_codebreaker, "00C124-12");
    try std.testing.expectEqual(0xc124, set.codes[1].address);
}

test "DEADFACE wraps both tables and keeps device keys independent" {
    var set: Self = .{};
    try set.add(.gameshark_raw, "deadface 0000ffff");
    try set.add(.action_replay_raw, "deadface 0000ffff");
    try std.testing.expectEqual(crypto.Key{ 0xdcbda8af, 0x2809f4fb, 0xb5968188, 0x54352027 }, set.gsa);
    try std.testing.expectEqual(crypto.Key{ 0xfc9ccb86, 0xda7aa964, 0xdf7fae69, 0x20c0efaa }, set.par);
    try std.testing.expectError(error.InvalidRange, set.load(.codebreaker, "52fffffe 0002"));
}

test "PAR v3 static IO opcodes write the GBA IO page and reject out-of-page offsets" {
    var set: Self = .{};
    var core = try Core.init(.gba, "test");
    // 0xC7 selects a two-byte IO write at 0x04000204 (WAITCNT).
    try set.load(.action_replay_raw, "C7000204 00004018");
    set.apply(&core);
    try std.testing.expectEqual(@as(u16, 0x4018), core.gba.bus.read16(0x04000204));
    try std.testing.expectError(error.UnsupportedAddress, set.load(.action_replay_raw, "C6FFFFFC 00000001"));
}

fn teaEncrypt(a: *u32, b: *u32, k: crypto.Key) void {
    var sum: u32 = 0;
    for (0..32) |_| {
        sum +%= 0x9e3779b9;
        a.* +%= ((b.* << 4) +% k[0]) ^ (b.* +% sum) ^ ((b.* >> 5) +% k[1]);
        b.* +%= ((a.* << 4) +% k[2]) ^ (a.* +% sum) ^ ((a.* >> 5) +% k[3]);
    }
}

test "native PC-hit codes install an exact host hook without adding operations" {
    var set: Self = .{};

    // CodeBreaker type 1: exact hook in the ROM0 window.
    try set.load(.codebreaker, "10000100 0000");
    try std.testing.expectEqual(@as(?u32, 0x08000100), set.hook_pc);
    try std.testing.expectEqual(@as(?u32, null), set.hook_end);
    try std.testing.expectEqual(@as(usize, 0), set.len);
    // Bits above the 25-bit window are masked; ordinary codes still load.
    try set.load(.codebreaker, "12ab0100 0000\n82000000 FFFF");
    try std.testing.expectEqual(@as(?u32, 0x08ab0100), set.hook_pc);
    try std.testing.expectEqual(@as(usize, 1), set.len);

    // GameShark 0xF: raw hook line, then an encrypted one through the cipher.
    try set.load(.gameshark_raw, "F0000100 00000000");
    try std.testing.expectEqual(@as(?u32, 0x08000100), set.hook_pc);
    try std.testing.expectEqual(@as(usize, 0), set.len);
    try set.load(.gameshark_raw, "F2ab0100 00000000");
    try std.testing.expectEqual(@as(?u32, 0x08ab0100), set.hook_pc);

    // PARv3 0xC4: raw hook master line; bit 0 and bit 25 are masked off.
    try set.load(.action_replay_raw, "C4AB0101 00000000");
    try std.testing.expectEqual(@as(?u32, 0x08ab0100), set.hook_pc);
    try std.testing.expectEqual(@as(?u32, null), set.hook_end);
    try std.testing.expectEqual(@as(usize, 0), set.len);
}

test "encrypted GameShark and Action Replay PC-hit codes reach the hook" {
    var line: [64]u8 = undefined;

    var a: u32 = 0xf0000100;
    var b: u32 = 0;
    teaEncrypt(&a, &b, crypto.gsa);
    var gs: Self = .{};
    try gs.load(.gameshark, try std.fmt.bufPrint(&line, "{x:0>8} {x:0>8}", .{ a, b }));
    try std.testing.expectEqual(@as(?u32, 0x08000100), gs.hook_pc);
    try std.testing.expectEqual(@as(usize, 0), gs.len);

    a = 0xc4000200;
    b = 0;
    teaEncrypt(&a, &b, crypto.par);
    var par: Self = .{};
    try par.load(.action_replay, try std.fmt.bufPrint(&line, "{x:0>8} {x:0>8}", .{ a, b }));
    try std.testing.expectEqual(@as(?u32, 0x08000200), par.hook_pc);
    try std.testing.expectEqual(@as(usize, 0), par.len);
}

test "native hook codes reject a second conflicting hook" {
    var set: Self = .{};
    try std.testing.expectError(error.MultipleHooks, set.load(.codebreaker, "10000100 0000\n10000200 0000"));
    try std.testing.expectEqual(@as(?u32, null), set.hook_pc);

    // Repeating the same address is accepted and can be combined with codes.
    try set.load(.codebreaker, "10000100 0000\n10000100 0000\n82000000 FFFF");
    try std.testing.expectEqual(@as(?u32, 0x08000100), set.hook_pc);
    try std.testing.expectEqual(@as(usize, 1), set.len);

    // Another format's hook conflicts unless it names the same PC.
    try std.testing.expectError(error.MultipleHooks, set.add(.gameshark_raw, "F0000200 00000000"));
    try std.testing.expectEqual(@as(?u32, 0x08000100), set.hook_pc);
    try std.testing.expectEqual(@as(usize, 1), set.len);
    try set.add(.gameshark_raw, "F0000100 00000000");
    try std.testing.expectEqual(@as(?u32, 0x08000100), set.hook_pc);

    // A native hook inside an existing host range is covered by that range;
    // a disjoint hook or a changed range is a conflict.
    var host: Self = .{};
    try host.setHookRange(0x08000100, 0x08000104);
    try host.add(.codebreaker, "10000102 0000");
    try std.testing.expectEqual(@as(?u32, 0x08000100), host.hook_pc);
    try std.testing.expectEqual(@as(?u32, 0x08000104), host.hook_end);
    try std.testing.expectError(error.MultipleHooks, host.add(.codebreaker, "10000200 0000"));
    try std.testing.expectError(error.MultipleHooks, host.setHookRange(0x08000100, 0x08000108));
}

test {
    _ = @import("cheat_files.zig");
}
