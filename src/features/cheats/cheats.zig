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
//!
//! This file owns the `Cheats` state, cipher selection and code-set merging;
//! stateless line decoders live in `codec.zig` and execution in `engine.zig`.
const std = @import("std");
const codec = @import("codec.zig");
const crypto = @import("crypto.zig");
const engine = @import("engine.zig");
const Core = @import("../../core.zig").Core;
const Self = @This();

/// Cheat line syntax; see `codec.Format` for the accepted families.
pub const Format = codec.Format;
/// One decoded cheat operation; see `codec.Operation`.
pub const Operation = codec.Operation;
/// Kind of a decoded cheat operation; see `codec.OperationKind`.
pub const OperationKind = codec.OperationKind;
/// Inclusive PC range; see `codec.HookRange`.
pub const HookRange = codec.HookRange;

const max_operations = 256;
/// A set has one primary hook and up to seven merged extra ranges.
const max_hooks = 8;
const extra_hook_capacity = max_hooks - 1;

const PendingKind = enum { list, addresses, slide, button, patch };
/// A multi-line code whose remaining lines have not arrived yet.
const Pending = struct {
    format: Format,
    kind: PendingKind,
    operation: Operation,
    remaining: u32 = 1,
    first: bool = true,
};

/// Decoded operations in load order; only `operations[0..count]` are live.
operations: [max_operations]Operation = undefined,
/// Number of live operations in `operations`.
count: usize = 0,
/// True once any line selected a GB format; mixing GB and GBA is rejected.
gb: bool = false,
/// Host activator state for button-activated codes (see setButton).
button: bool = false,
/// Current GBA GameShark key; replaced by a DEADFACE master code.
gameshark_key: crypto.Key = crypto.gameshark_key,
/// Current GBA Action Replay key; replaced by a DEADFACE master code.
action_replay_key: crypto.Key = crypto.action_replay_key,
/// CodeBreaker cipher state, installed by a type-9 master code.
codebreaker_cipher: ?crypto.CodeBreakerCipher = null,
/// A multi-line code awaiting its remaining lines.
pending: ?Pending = null,
/// Index of the open conditional block, or null outside one.
open_block: ?usize = null,
/// Cipher format chosen by `addAuto` (or a file directive); null lets the next
/// 32-bit GBA line probe GameShark, Action Replay and their raw variants.
auto_format: ?Format = null,
/// Optional PC hook: apply this set only when the pre-step PC equals this
/// address (or lies in `hook_pc..hook_end`), instead of once per frame. Native
/// PC-hit cheat codes install an exact hook here; a host directive may widen it
/// to an inclusive range. See `setHookRange`.
hook_pc: ?u32 = null,
/// Optional inclusive end PC for a hook range; null means exact `hook_pc`.
hook_end: ?u32 = null,
/// Additional merged hook ranges beyond the primary `hook_pc`/`hook_end` pair,
/// appended by `appendSet` for distinct hooks in other enabled sets.
extra_hooks: [extra_hook_capacity]HookRange = undefined,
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
    if (next.pending != null or next.open_block != null) return error.IncompleteCode;
    self.* = next;
}

/// Appends one physical line, keeping earlier accepted lines. A multi-line code
/// stays pending/inactive until closed; mixing platforms or starting another
/// format while pending errors (`MixedPlatforms`/`IncompleteCode`), and other
/// decode errors keep earlier lines.
pub fn add(self: *Self, format: Format, text: []const u8) !void {
    const line = std.mem.trim(u8, text, " \t\r\n");
    const is_gb = switch (format) {
        .gb_gameshark, .game_genie, .gb_vba, .gb_codebreaker => true,
        else => false,
    };
    if ((self.count != 0 or self.pending != null or self.codebreaker_cipher != null) and self.gb != is_gb) return error.MixedPlatforms;
    if (self.pending) |p| if (p.format != format) return error.IncompleteCode;
    if (format == .vba) return self.addVbaLine(line);
    if (is_gb) {
        if (self.count == max_operations) return error.TooManyCodes;
        self.operations[self.count] = try codec.decodeGameBoy(format, line);
        self.count += 1;
        self.gb = true;
        return;
    }
    if (line.len < 8) return error.InvalidCode;
    var word_a = try codec.parseHex(line[0..8]);
    const operand = std.mem.trimStart(u8, line[8..], " \t");
    const digits: usize = if (format == .codebreaker) 4 else 8;
    if (operand.len != digits) return error.InvalidCode;
    var word_b = try codec.parseHex(operand);
    const is_action_replay = format == .action_replay or format == .action_replay_raw;
    switch (format) {
        .gameshark => crypto.decryptTEA(&word_a, &word_b, self.gameshark_key),
        .action_replay => crypto.decryptTEA(&word_a, &word_b, self.action_replay_key),
        .codebreaker => if (self.codebreaker_cipher) |*cipher| cipher.decrypt(&word_a, &word_b),
        else => {},
    }
    if (self.pending) |p| return self.finishPending(p, word_a, word_b);
    if (format == .codebreaker) return self.addCodeBreakerLine(word_a, word_b);
    // DEADFACE is the master-code hook: the low half of the value reseeds the key.
    if (word_a == 0xdeadface) {
        const key = crypto.reseedKey(is_action_replay, @truncate(word_b));
        if (is_action_replay) self.action_replay_key = key else self.gameshark_key = key;
        return;
    }
    if (is_action_replay) return self.addActionReplayLine(format, word_a, word_b);
    const address = word_a & 0xfffffff;
    switch (word_a >> 28) {
        3 => try self.beginPending(.{ .format = format, .kind = .addresses, .remaining = word_a & 0xffff, .operation = .{ .address = 0, .value = word_b, .width = 4 } }),
        6 => try self.addRomPatchLine(word_a, word_b),
        8 => {
            const width = (word_a >> 20) & 15;
            if (width != 1 and width != 2) return error.UnsupportedCode;
            try self.appendOperation(.{ .button = true, .address = word_a & 0x0f0fffff, .width = @intCast(width), .value = word_b });
        },
        14 => try self.appendOperation(.{ .kind = .eq, .width = 2, .address = word_b & 0xfffffff, .value = word_a & 0xffff, .repeat = (word_a >> 16) & 255 }),
        15 => try self.addNativeHook(0x08000000 | (word_a & 0x01ffffff)),
        else => try self.appendOperation(switch (word_a >> 28) {
            0...2 => .{ .address = address, .width = @as(u8, 1) << @intCast(word_a >> 28), .value = word_b },
            13 => .{ .address = address, .width = 2, .value = word_b & 0xffff, .kind = switch (word_b >> 20) {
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

/// Decodes one GBA VBA `AAAAAAAA:VV...` line (1/2/4 value bytes). ROM addresses
/// in 0x08000000..0x0DFFFFFF become static patches; other addresses use the
/// normal write path. Three-byte values are rejected.
fn addVbaLine(self: *Self, line: []const u8) !void {
    if (line.len < 11 or line[8] != ':') return error.InvalidCode;
    const address = try codec.parseHex(line[0..8]);
    const digits = line[9..];
    if (digits.len != 2 and digits.len != 4 and digits.len != 8) return error.InvalidCode;
    const width: u8 = @intCast(digits.len / 2);
    const value = try codec.parseHex(digits);
    if (address >= 0x08000000 and address < 0x0e000000) {
        if (self.open_block != null) return error.UnsupportedCode;
        // ROM mirrors repeat every 32 MiB; patchRom takes file offsets.
        return self.appendOperation(.{ .address = (address - 0x08000000) & 0x01ffffff, .width = width, .value = value, .kind = .patch });
    }
    // VBA can also write the GBA IO page directly; the engine's static IO
    // path supports 1/2/4-byte writes within 0x04000000..0x040003FF.
    const io = address >= 0x04000000 and address < 0x04000400;
    try self.appendOperation(.{ .address = address, .width = width, .value = value, .io = io });
}

/// Parse one undirected GBA code line. VBA (`AAAAAAAA:VV`) and CodeBreaker
/// (4-digit operand) shapes match first; 32-bit lines use the selected/
/// detected cipher, or probe GameShark, Action Replay and both raw variants,
/// scoring by a probability heuristic. The first 32-bit decode locks the format.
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
    if (line.len == 8) {
        var all_hex = true;
        for (line) |c| if (!codec.isHexDigit(c)) {
            all_hex = false;
            break;
        };
        if (all_hex) return self.add(.gb_gameshark, line);
    }
    if (line.len > 8 and line[8] == ':') return self.add(.vba, line);
    if (line.len < 8) return error.InvalidCode;
    _ = try codec.parseHex(line[0..8]);
    const rest = std.mem.trimStart(u8, line[8..], " \t");
    if (rest.len == 0) return error.InvalidCode;
    var digits: usize = 0;
    while (digits < rest.len and codec.isHexDigit(rest[digits])) : (digits += 1) {}
    if (digits != rest.len) return error.InvalidCode;
    if (digits == 4) return self.add(.codebreaker, line);
    if (digits != 8) return error.InvalidCode;
    if (self.auto_format) |format| switch (format) {
        .gameshark, .gameshark_raw, .action_replay, .action_replay_raw => return self.add(format, line),
        else => {},
    };
    const word_a = try codec.parseHex(line[0..8]);
    const word_b = try codec.parseHex(rest);
    var best: Format = .gameshark;
    var best_score: i32 = std.math.minInt(i32);
    var decoded_a = word_a;
    var decoded_b = word_b;
    crypto.decryptTEA(&decoded_a, &decoded_b, crypto.gameshark_key);
    var score = codec.gamesharkScore(decoded_a, decoded_b);
    if (score > best_score) {
        best_score = score;
        best = .gameshark;
    }
    decoded_a = word_a;
    decoded_b = word_b;
    crypto.decryptTEA(&decoded_a, &decoded_b, crypto.action_replay_key);
    score = codec.actionReplayScore(decoded_a, decoded_b);
    if (score > best_score) {
        best_score = score;
        best = .action_replay;
    }
    score = codec.gamesharkScore(word_a, word_b);
    if (score > best_score) {
        best_score = score;
        best = .gameshark_raw;
    }
    score = codec.actionReplayScore(word_a, word_b);
    if (score > best_score) {
        best_score = score;
        best = .action_replay_raw;
    }
    try self.add(best, line);
    self.auto_format = best;
}

/// True when the set holds no unfinished multi-line code or open block.
pub fn complete(self: *const Self) bool {
    return self.pending == null and self.open_block == null;
}

fn appendOperation(self: *Self, operation: Operation) !void {
    if (self.count == max_operations) return error.TooManyCodes;
    switch (operation.kind) {
        .patch, .jump, .keys, .never => {},
        .pointer => try engine.validateWritable(operation.address, 4),
        else => {
            if (operation.io) {
                if (operation.address < 0x04000000 or operation.address >= 0x04000400) return error.UnsupportedAddress;
                if (operation.address % operation.width != 0) return error.UnalignedAddress;
            } else try engine.validateWritable(operation.address, operation.width);
            if (operation.kind == .write) {
                if (operation.repeat == 0 or operation.repeat > 65536 or operation.step % operation.width != 0) return error.InvalidRange;
                const last = @as(u64, operation.address) + @as(u64, operation.step) * (operation.repeat - 1) + operation.width - 1;
                if (last >> 24 != operation.address >> 24) return error.InvalidRange;
            }
        },
    }
    self.operations[self.count] = operation;
    self.count += 1;
}

fn beginPending(self: *Self, pending: Pending) !void {
    if (pending.remaining == 0) return error.InvalidRange;
    if (pending.remaining > max_operations - self.count) return error.TooManyCodes;
    if (pending.kind == .list and (pending.operation.address & 0xffffff) + 2 * pending.remaining > 0x1000000) return error.InvalidRange;
    self.pending = pending;
}

fn finishPending(self: *Self, pending: Pending, word_a: u32, word_b: u32) !void {
    const live_count = self.count;
    errdefer self.count = live_count;
    var p = pending;
    var operation = p.operation;
    switch (p.kind) {
        .list, .addresses => {
            const values = if (p.kind == .list) [3]u32{ word_a >> 16, word_a & 65535, word_b } else [3]u32{ word_a, word_b, 0 };
            for (values[0..if (p.kind == .list) @as(usize, 3) else 2]) |value| {
                if (p.kind == .list) {
                    operation.address = p.operation.address;
                    operation.value = @byteSwap(@as(u16, @truncate(value)));
                    p.operation.address += 2;
                } else operation.address = value;
                operation.continuation = !p.first;
                try self.appendOperation(operation);
                p.first = false;
                p.remaining -= 1;
                if (p.remaining == 0) break;
            }
            if (p.remaining != 0) {
                self.pending = p;
                return;
            }
        },
        .patch => try self.addRomPatchLine(operation.address, word_a),
        .button => {
            operation.value = word_a;
            operation.button = true;
            try self.appendOperation(operation);
        },
        .slide => {
            if (p.format == .codebreaker) {
                operation.repeat = word_a & 65535;
                operation.increment = word_a >> 16;
                operation.step = word_b;
            } else {
                operation.value = word_a;
                operation.repeat = (word_b >> 16) & 255;
                operation.increment = word_b >> 24;
                operation.step = (word_b & 65535) * operation.width;
            }
            try self.appendOperation(operation);
        },
    }
    self.pending = null;
}

fn addRomPatchLine(self: *Self, word_a: u32, word_b: u32) !void {
    if (self.open_block != null) return error.UnsupportedCode;
    try self.appendOperation(.{ .address = (word_a & 0xffffff) << 1, .width = 2, .value = word_b, .kind = .patch });
}

fn addCodeBreakerLine(self: *Self, word_a: u32, word_b: u32) !void {
    const address = word_a & 0xfffffff;
    switch (word_a >> 28) {
        1 => {
            // Executable hook: exact host hook at the decoded ROM address.
            try self.addNativeHook(0x08000000 | (word_a & 0x01ffffff));
            return;
        },
        4, 5 => return self.beginPending(.{ .format = .codebreaker, .kind = if (word_a >> 28 == 4) .slide else .list, .remaining = if (word_a >> 28 == 4) 1 else word_b, .operation = .{ .address = address, .value = word_b, .width = 2 } }),
        9 => {
            self.codebreaker_cipher = crypto.CodeBreakerCipher.init(word_a, word_b);
            return;
        },
        13 => {
            if (address != 0x20) return error.UnsupportedCode;
            return self.appendOperation(.{ .address = 0x04000130, .value = word_b, .kind = .keys, .width = 2 });
        },
        else => {},
    }
    const kind: OperationKind = switch (word_a >> 28) {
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
    try self.appendOperation(.{ .kind = kind, .address = word_a & 0xfffffff, .width = if (word_a >> 28 == 3) 1 else 2, .value = word_b });
}

fn addActionReplayLine(self: *Self, format: Format, word_a: u32, word_b: u32) !void {
    if (word_a == 0) {
        const tag = word_b >> 24;
        switch (tag) {
            0x40, 0x60 => {
                const i = self.open_block orelse return error.InvalidCode;
                const parent = self.operations[i].step;
                if (tag == 0x60) {
                    if (self.operations[i].kind == .jump) return error.InvalidCode;
                    try self.appendOperation(.{ .kind = .jump, .address = 0, .value = 0, .step = parent });
                    self.open_block = self.count - 1;
                } else self.open_block = if (parent == 0) null else parent - 1;
                self.operations[i].repeat = @intCast(self.count - i - 1);
                return;
            },
            0x18, 0x1a, 0x1c, 0x1e => return self.beginPending(.{ .format = format, .kind = .patch, .operation = .{ .address = word_b, .value = 0 } }),
            0x10, 0x12, 0x14, 0x80, 0x82, 0x84 => return self.beginPending(.{
                .format = format,
                .kind = if (tag < 0x80) .button else .slide,
                .operation = .{ .address = codec.actionReplayAddress(word_b), .value = 0, .width = @as(u8, 1) << @as(u2, @truncate(tag >> 1)) },
            }),
            else => return error.UnsupportedCode,
        }
    }
    if (word_a >> 24 == 0xC4) {
        // PARv3 hook master: exact host hook at the masked ROM address.
        try self.addNativeHook(0x08000000 | (word_a & 0x01fffffe));
        return;
    }
    if (word_a & 0x01000000 != 0 and (word_a & 0xfe000000) != 0xc6000000) return error.UnsupportedCode;
    if (word_b == 0x001dc0de) return error.UnsupportedCode;
    const action = word_a >> 30;
    const width = @as(u8, 1) << @as(u2, @truncate(word_a >> 25));
    const value = word_b & switch (width) {
        1 => @as(u32, 255),
        2 => @as(u32, 65535),
        else => @as(u32, 0xffffffff),
    };
    var operation: Operation = .{ .address = codec.actionReplayAddress(word_a), .width = width, .value = value };
    const cond = (word_a >> 27) & 7;
    if (cond != 0) {
        if (action == 3) return error.UnsupportedCode;
        const kinds = [_]OperationKind{ .never, .eq, .ne, .signed_lt, .signed_gt, .lt, .gt, .bits };
        operation.kind = if (width > 4) .never else kinds[cond];
        operation.repeat = action + 1;
        if (action == 2) {
            operation.block_span = true;
            operation.step = if (self.open_block) |i| @intCast(i + 1) else 0;
            try self.appendOperation(operation);
            self.open_block = self.count - 1;
            return;
        }
    } else {
        if (action != 3 and width > 4) return error.UnsupportedCode;
        const extra = if (action != 3 and width < 4) word_b >> @intCast(width * 8) else 0;
        switch (action) {
            0 => {
                operation.repeat = extra + 1;
                operation.step = width;
            },
            1 => {
                operation.kind = .pointer;
                operation.step = extra * width;
            },
            2 => operation.kind = .add,
            3 => {
                // PAR3_BASE_OTHER: static GBA IO write. 0xC6/0xC7 select a
                // one- or two-byte operand and the low 24 bits are the offset.
                operation.io = true;
                operation.kind = .write;
                operation.address = 0x04000000 | (word_a & 0x00ffffff);
                operation.width = @intCast(((word_a >> 24) & 1) + 1);
                operation.value = word_b & switch (operation.width) {
                    1 => @as(u32, 0xff),
                    else => @as(u32, 0xffff),
                };
                operation.repeat = 1;
                operation.step = 0;
            },
            else => unreachable,
        }
    }
    try self.appendOperation(operation);
}

/// True when at least one decoded operation is a static ROM patch. Hooks and
/// runtime writes do not count.
pub fn hasRomPatches(self: *const Self) bool {
    for (self.operations[0..self.count]) |operation| if (operation.kind == .patch) return true;
    return false;
}

/// Applies static patch codes to a caller-owned writable ROM before Core.init.
/// GBA patches write a little-endian halfword at the code's doubled address
/// when it fits; GB patches write one byte per 16 KiB bank, below 0x4000 bank 0
/// only, honoring the optional Game Genie compare byte. Does nothing while a
/// set is incomplete. This method has no target-platform information and
/// applies GB and GBA patches to any image; callers that know the target
/// platform should use `patchRomFor`.
pub fn patchRom(self: *const Self, rom: []u8) void {
    engine.patchRom(self, rom);
}

/// Applies static patch codes only when this set's platform matches `gb`
/// (`true` = Game Boy family, `false` = GBA). Use this with a known target
/// ROM platform so a foreign-platform set leaves the image untouched.
pub fn patchRomFor(self: *const Self, rom: []u8, gb: bool) void {
    if (self.gb != gb) return;
    engine.patchRom(self, rom);
}

/// Appends every decoded operation and the cipher state of `other` to this
/// set. Used by the cheat-file library to merge enabled named sets into one
/// bounded `Cheats`; both sets must be complete and on the same platform.
/// Hook-only sets carry no platform and are retained: a hook range from another
/// set lands in `extra_hooks` when it is not already the primary range or an
/// existing extra range (up to eight distinct ranges), while a set with neither
/// operations nor a hook is a no-op. On `TooManyCodes`, `TooManyHooks` or
/// `MixedPlatforms` this set is left untouched.
pub fn appendSet(self: *Self, other: *const Self) !void {
    if (self.pending != null or self.open_block != null or other.pending != null or other.open_block != null) return error.IncompleteCode;
    if (other.count == 0 and other.hook_pc == null) return;
    // A hook-only set has no decoded operations, so its default GBA flag says
    // nothing about the platform; only two sets with operations can conflict.
    if (self.count != 0 and other.count != 0 and self.gb != other.gb) return error.MixedPlatforms;
    if (self.count + other.count > max_operations) return error.TooManyCodes;
    // Plan the merged hook ranges before touching this set so a hook overflow
    // leaves its operations, cipher state and ranges unchanged.
    var primary_pc = self.hook_pc;
    var primary_end = self.hook_end;
    var planned: [extra_hook_capacity]HookRange = undefined;
    for (self.extra_hooks[0..self.extra_hook_len], 0..) |range, i| planned[i] = range;
    var planned_len = self.extra_hook_len;
    if (other.hook_pc) |pc| {
        const end = other.hook_end orelse pc;
        if (primary_pc == null) {
            primary_pc = pc;
            primary_end = other.hook_end;
        } else if (!hasHookRange(primary_pc.?, primary_end orelse primary_pc.?, pc, end, planned[0..planned_len])) {
            if (planned_len == planned.len) return error.TooManyHooks;
            planned[planned_len] = .{ .start = pc, .end = end };
            planned_len += 1;
        }
        for (other.extra_hooks[0..other.extra_hook_len]) |range| {
            if (hasHookRange(primary_pc.?, primary_end orelse primary_pc.?, range.start, range.end, planned[0..planned_len])) continue;
            if (planned_len == planned.len) return error.TooManyHooks;
            planned[planned_len] = range;
            planned_len += 1;
        }
    }
    @memcpy(self.operations[self.count..][0..other.count], other.operations[0..other.count]);
    self.count += other.count;
    self.gb = self.gb or other.gb;
    self.gameshark_key = other.gameshark_key;
    self.action_replay_key = other.action_replay_key;
    self.codebreaker_cipher = other.codebreaker_cipher;
    self.auto_format = other.auto_format;
    self.hook_pc = primary_pc;
    self.hook_end = primary_end;
    self.extra_hooks = planned;
    self.extra_hook_len = planned_len;
}

// True when the inclusive range has the same bounds as the primary hook range
// or one of the merged extra ranges.
fn hasHookRange(primary_start: u32, primary_end: u32, start: u32, end: u32, extras: []const HookRange) bool {
    if (primary_start == start and primary_end == end) return true;
    for (extras) |range| {
        if (range.start == start and range.end == end) return true;
    }
    return false;
}

/// Applies every active code to the machine through its bus. Does nothing while
/// a set is incomplete or its platform differs from `core`. Patches are already
/// in the ROM, and every other GBA address is checked against RAM and video
/// memory, so GBA writes reach only EWRAM, IWRAM, palette, VRAM and OAM.
pub fn apply(self: *const Self, core: *Core) void {
    engine.apply(self, core);
}

/// True when `pc` lies in the primary hook range or any merged extra range.
/// A null `hook_end` makes the primary hook an exact PC.
pub fn matchesPc(self: *const Self, pc: u32) bool {
    if (self.hook_pc) |start| {
        const end = self.hook_end orelse start;
        if (pc >= start and pc <= end) return true;
    }
    for (self.extra_hooks[0..self.extra_hook_len]) |hook| {
        if (pc >= hook.start and pc <= hook.end) return true;
    }
    return false;
}

test "GBA conditional ROM patches evaluate ROM conditions and skip runtime-dependent ones" {
    var rom: [0x200]u8 = @splat(0);
    rom[0x100] = 0xaa;
    var set: Self = .{};
    set.operations[0] = .{ .kind = .eq, .address = 0x08000100, .value = 0xaa, .width = 1, .repeat = 1 };
    set.operations[1] = .{ .kind = .patch, .address = 0x100, .value = 0x42, .width = 1 };
    set.operations[2] = .{ .kind = .eq, .address = 0x02000000, .value = 0, .width = 1, .repeat = 1 };
    set.operations[3] = .{ .kind = .patch, .address = 0x101, .value = 0x99, .width = 1 };
    set.count = 4;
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

test "failed GBA condition skips guarded continuation lines and their ROM patch" {
    // A guarded operation owns its following `continuation` lines, so a
    // continuation patch is part of a false condition's body. The static
    // patcher used to skip only the head and then apply that patch, while the
    // runtime interpreter skipped the chain; both now share one skip rule.
    var rom: [0x200]u8 = @splat(0);
    var set: Self = .{};
    set.operations[0] = .{ .kind = .eq, .address = 0x02000000, .value = 0, .width = 2, .repeat = 1 };
    set.operations[1] = .{ .kind = .write, .address = 0x02000000, .value = 0x11223344, .width = 4 };
    set.operations[2] = .{ .kind = .patch, .address = 2, .value = 0xcafe, .width = 2, .continuation = true };
    set.count = 3;
    set.patchRom(&rom);
    try std.testing.expectEqual(@as(u8, 0), rom[2]);
    try std.testing.expectEqual(@as(u8, 0), rom[3]);
    // When the ROM-mirror condition holds, the guarded patch still applies.
    set.operations[0] = .{ .kind = .eq, .address = 0x08000000, .value = 0, .width = 1, .repeat = 1 };
    set.patchRom(&rom);
    try std.testing.expectEqual(@as(u8, 0xfe), rom[2]);
    try std.testing.expectEqual(@as(u8, 0xca), rom[3]);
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
    try std.testing.expectEqual(0xc124, set.operations[1].address);
}

test "DEADFACE wraps both tables and keeps device keys independent" {
    var set: Self = .{};
    try set.add(.gameshark_raw, "deadface 0000ffff");
    try set.add(.action_replay_raw, "deadface 0000ffff");
    try std.testing.expectEqual(crypto.Key{ 0xdcbda8af, 0x2809f4fb, 0xb5968188, 0x54352027 }, set.gameshark_key);
    try std.testing.expectEqual(crypto.Key{ 0xfc9ccb86, 0xda7aa964, 0xdf7fae69, 0x20c0efaa }, set.action_replay_key);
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
    try std.testing.expectEqual(@as(usize, 0), set.count);
    // Bits above the 25-bit window are masked; ordinary codes still load.
    try set.load(.codebreaker, "12ab0100 0000\n82000000 FFFF");
    try std.testing.expectEqual(@as(?u32, 0x08ab0100), set.hook_pc);
    try std.testing.expectEqual(@as(usize, 1), set.count);
    // GameShark 0xF: raw hook line, then an encrypted one through the cipher.
    try set.load(.gameshark_raw, "F0000100 00000000");
    try std.testing.expectEqual(@as(?u32, 0x08000100), set.hook_pc);
    try std.testing.expectEqual(@as(usize, 0), set.count);
    try set.load(.gameshark_raw, "F2ab0100 00000000");
    try std.testing.expectEqual(@as(?u32, 0x08ab0100), set.hook_pc);
    // PARv3 0xC4: raw hook master line; bit 0 and bit 25 are masked off.
    try set.load(.action_replay_raw, "C4AB0101 00000000");
    try std.testing.expectEqual(@as(?u32, 0x08ab0100), set.hook_pc);
    try std.testing.expectEqual(@as(?u32, null), set.hook_end);
    try std.testing.expectEqual(@as(usize, 0), set.count);
}

test "Cheats.patchRomFor skips a set from the other platform" {
    var set: Self = .{};
    try set.load(.game_genie, "aa0-01b");
    var gba_rom: [0x5000]u8 = @splat(0);
    set.patchRomFor(&gba_rom, false);
    try std.testing.expectEqual(@as(u8, 0), gba_rom[0x4001]);
    var gb_rom: [0x8000]u8 = @splat(0);
    set.patchRomFor(&gb_rom, true);
    try std.testing.expectEqual(@as(u8, 0xaa), gb_rom[0x4001]);
}

test "AR auto-detection uses the full decoded value width" {
    var line: [64]u8 = undefined;
    var set: Self = .{};
    var a: u32 = 0x8a300090;
    var b: u32 = 0x0000079d;
    teaEncrypt(&a, &b, crypto.action_replay_key);
    try set.addAuto(try std.fmt.bufPrint(&line, "{x:0>8} {x:0>8}", .{ a, b }));
    try std.testing.expectEqual(Format.action_replay, set.auto_format.?);
    try std.testing.expectEqual(@as(usize, 1), set.count);
    try std.testing.expect(set.hook_pc == null);
    try std.testing.expectEqual(OperationKind.eq, set.operations[0].kind);
    try std.testing.expectEqual(@as(u32, 0x03000090), set.operations[0].address);
    try std.testing.expectEqual(@as(u32, 0x079d), set.operations[0].value);
    try std.testing.expectEqual(@as(u8, 2), set.operations[0].width);
    try std.testing.expectEqual(@as(u32, 3), set.operations[0].repeat);
    try std.testing.expect(set.operations[0].block_span);
    const cases = [_]struct { first: u32, second: u32 }{
        .{ .first = 0x08200000, .second = 0x55 },
        .{ .first = 0x0a200000, .second = 0x079d },
        .{ .first = 0x0c200000, .second = 0xdeadbeef },
    };
    for (cases) |c| {
        var x: u32 = c.first;
        var y: u32 = c.second;
        teaEncrypt(&x, &y, crypto.action_replay_key);
        var other: Self = .{};
        try other.addAuto(try std.fmt.bufPrint(&line, "{x:0>8} {x:0>8}", .{ x, y }));
        try std.testing.expectEqual(Format.action_replay, other.auto_format.?);
        try std.testing.expectEqual(@as(usize, 1), other.count);
        try std.testing.expectEqual(@as(u32, 0x02000000), other.operations[0].address);
    }
}

test "encrypted GameShark and Action Replay PC-hit codes reach the hook" {
    var line: [64]u8 = undefined;
    var a: u32 = 0xf0000100;
    var b: u32 = 0;
    teaEncrypt(&a, &b, crypto.gameshark_key);
    var gs: Self = .{};
    try gs.load(.gameshark, try std.fmt.bufPrint(&line, "{x:0>8} {x:0>8}", .{ a, b }));
    try std.testing.expectEqual(@as(?u32, 0x08000100), gs.hook_pc);
    try std.testing.expectEqual(@as(usize, 0), gs.count);
    a = 0xc4000200;
    b = 0;
    teaEncrypt(&a, &b, crypto.action_replay_key);
    var par: Self = .{};
    try par.load(.action_replay, try std.fmt.bufPrint(&line, "{x:0>8} {x:0>8}", .{ a, b }));
    try std.testing.expectEqual(@as(?u32, 0x08000200), par.hook_pc);
    try std.testing.expectEqual(@as(usize, 0), par.count);
}

test "native hook codes reject a second conflicting hook" {
    var set: Self = .{};
    try std.testing.expectError(error.MultipleHooks, set.load(.codebreaker, "10000100 0000\n10000200 0000"));
    try std.testing.expectEqual(@as(?u32, null), set.hook_pc);
    // Repeating the same address is accepted and can be combined with codes.
    try set.load(.codebreaker, "10000100 0000\n10000100 0000\n82000000 FFFF");
    try std.testing.expectEqual(@as(?u32, 0x08000100), set.hook_pc);
    try std.testing.expectEqual(@as(usize, 1), set.count);
    // Another format's hook conflicts unless it names the same PC.
    try std.testing.expectError(error.MultipleHooks, set.add(.gameshark_raw, "F0000200 00000000"));
    try std.testing.expectEqual(@as(?u32, 0x08000100), set.hook_pc);
    try std.testing.expectEqual(@as(usize, 1), set.count);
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

test "appendSet keeps hook-only sets platform-neutral and deduplicates hook ranges" {
    // A hook-only set has no decoded platform, so appending it to a GB set
    // must not report MixedPlatforms or clear the GB marker.
    var gb: Self = .{};
    try gb.load(.gb_gameshark, "015A34C1");
    var gb_hook: Self = .{};
    try gb_hook.setHookRange(0xC134, null);
    try gb.appendSet(&gb_hook);
    try std.testing.expect(gb.gb);
    try std.testing.expectEqual(@as(usize, 1), gb.count);
    try std.testing.expectEqual(@as(?u32, 0xC134), gb.hook_pc);
    try gb.appendSet(&gb_hook);
    try std.testing.expectEqual(@as(usize, 1), gb.count);
    try std.testing.expectEqual(@as(usize, 0), gb.extra_hook_len);
    // Repeating an extra range from another set reuses the existing range
    // instead of consuming another slot of the eight-hook budget.
    var first: Self = .{};
    try first.load(.codebreaker, "10000100 0000\n82000000 FFFF");
    var second: Self = .{};
    try second.load(.codebreaker, "10000200 0000\n82000004 FFFF");
    try first.appendSet(&second);
    try first.appendSet(&second);
    try std.testing.expectEqual(@as(usize, 3), first.count);
    try std.testing.expectEqual(@as(usize, 1), first.extra_hook_len);
    try std.testing.expectEqual(@as(u32, 0x08000200), first.extra_hooks[0].start);
    try std.testing.expectEqual(@as(u32, 0x08000200), first.extra_hooks[0].end);
}

test "appendSet rejects hook overflow without partially merging" {
    var target: Self = .{};
    try target.load(.codebreaker, "10000100 0000\n82000000 FFFF");
    for (0..extra_hook_capacity) |i| {
        var extra: Self = .{};
        try extra.load(.codebreaker, "82000004 FFFF");
        try extra.setHookRange(0x08000300 + @as(u32, @intCast(i)), null);
        try target.appendSet(&extra);
    }
    try std.testing.expectEqual(@as(usize, extra_hook_capacity), target.extra_hook_len);
    try std.testing.expectEqual(@as(usize, 1 + extra_hook_capacity), target.count);
    var overflow: Self = .{};
    try overflow.load(.codebreaker, "82000008 FFFF");
    try overflow.setHookRange(0x08000400, null);
    try std.testing.expectError(error.TooManyHooks, target.appendSet(&overflow));
    // The failed merge must leave operations, hook ranges and cipher state alone.
    try std.testing.expectEqual(@as(usize, 1 + extra_hook_capacity), target.count);
    try std.testing.expectEqual(@as(usize, extra_hook_capacity), target.extra_hook_len);
    try std.testing.expectEqual(@as(?u32, 0x08000100), target.hook_pc);
    try std.testing.expectEqual(@as(u32, 0x08000300), target.extra_hooks[0].start);
    try std.testing.expectEqual(@as(u32, 0x08000306), target.extra_hooks[extra_hook_capacity - 1].start);
    try std.testing.expectEqual(@as(?Format, null), target.auto_format);
}

test {
    _ = @import("files.zig");
}
