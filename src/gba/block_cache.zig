// SPDX-License-Identifier: MPL-2.0
//! Transient pre-decoded basic-block cache for the GBA straight-line path.
//!
//! Blocks decode from live EWRAM/IWRAM/Game Pak ROM into compact tagged ops,
//! run by `Gba.runCachedStraight`, which skips per-instruction
//! fetch/decode/executeMode bookkeeping yet reproduces the same
//! fetch-pipeline, prefetch-credit, data-access and branch-refill timing. RAM
//! blocks invalidate lazily via per-64-byte-line generations: each RAM write
//! bumps the touched line's generation, and a block hit checks the generations
//! of the code bytes it covers, including its two prefetched tail instructions.
//! The cache is host-transient and never serialized.
const std = @import("std");
const sx = struct {
    inline fn s(comptime width: comptime_int, x: u32) u32 {
        const v: i32 = @bitCast(x << (32 - width));
        return @bitCast(v >> (32 - width));
    }
}.s;

pub const max_ops = 16;
pub const line_bytes = 64;
pub const wram_lines = 0x40000 / line_bytes;
pub const iwram_lines = 0x8000 / line_bytes;
pub const total_lines = wram_lines + iwram_lines;
pub const entry_count = 1024;

pub const Tag = enum(u8) {
    // Thumb
    shift_imm,
    addsub,
    mov_imm,
    cmp_imm,
    add_imm,
    sub_imm,
    alu8,
    hi,
    ldr_lit,
    mem_reg,
    mem_imm,
    mem_sp,
    load_addr_pc,
    load_addr_sp,
    b_cond,
    b_uncond,
    bl_prefix,
    bl_suffix,
};

/// One pre-decoded operation. Branch targets and static addresses are absolute.
pub const Op = struct {
    tag: Tag = .shift_imm,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
    imm: u32 = 0,
};

pub const Block = struct {
    /// Start PC; 0xffffffff marks an empty slot.
    pc: u32 = 0xffffffff,
    idle_loop: u32 = 0xffffffff,
    idle_extra: u8 = 0,
    thumb: bool = false,
    ram: bool = false,
    len: u8 = 0,
    /// Generation snapshots for the 1..3 64-byte lines covering ops + two tails.
    gen: [3]u32 = @splat(0),
    /// Raw opcodes of the two instructions after the block, used to rebuild the
    /// two-slot prefetch pipe when a store inside a RAM block modifies code.
    tail0: u32 = 0,
    tail1: u32 = 0,
    ops: [max_ops]Op = @splat(.{}),
    raw: [max_ops]u32 = @splat(0),
};

pub const Cache = struct {
    entries: [entry_count]Block = @splat(.{}),
    /// Per-64-byte-line write generations (EWRAM lines first, then IWRAM).
    line_gen: [total_lines]u32 = @splat(0),
    /// Bitmap of lines that have ever held cached code; writes to other lines
    /// skip generation bumping and prefetch-pipe staleness accounting.
    code_lines: [total_lines / 8]u8 = @splat(0),
    /// Instructions remaining in the old two-slot prefetch pipe that the
    /// baseline path must still retire after an SMC store. Zero re-enables cache
    /// lookup.
    smc_bypass: u8 = 0,
    /// Set by a write that hit a cached-code line during the current instruction.
    smc_fresh: bool = false,

    /// Drops every cached ROM block. Called when the cartridge read view
    /// changes in a way `linear()` reflects only at access time (AGB Print
    /// tail allocation, or serial EEPROM promotion on an `.auto` cart): a
    /// block compiled from raw ROM in those windows is stale as soon as the
    /// window stops serving raw ROM. RAM blocks stay valid because their
    /// freshness is tracked per line generation.
    pub fn invalidateRom(self: *Cache) void {
        for (&self.entries) |*b| {
            if (!b.ram) b.pc = 0xffffffff;
        }
    }

    pub inline fn lineIndex(addr: u32) ?usize {
        return switch (addr >> 24) {
            2 => @intCast((addr & 0x3ffff) >> 6),
            3 => wram_lines + @as(usize, @intCast((addr & 0x7fff) >> 6)),
            else => null,
        };
    }

    pub inline fn lineHasCode(self: *const Cache, addr: u32) bool {
        const idx = lineIndex(addr) orelse return false;
        return (self.code_lines[idx >> 3] >> @as(u3, @intCast(idx & 7))) & 1 != 0;
    }

    pub inline fn markCodeLine(self: *Cache, idx: usize) void {
        self.code_lines[idx >> 3] |= @as(u8, 1) << @as(u3, @intCast(idx & 7));
    }

    /// Called on every RAM write before the bytes land. Returns true if the
    /// write hits a line with cached code, so the old prefetch window must
    /// retire before the cache is used again.
    pub inline fn touchWrite(self: *Cache, addr: u32, size: u32) bool {
        const first = lineIndex(addr) orelse return false;
        var hit = false;
        if (self.lineHasCode(addr)) {
            self.line_gen[first] +%= 1;
            hit = true;
        }
        const last_addr = addr +% size - 1;
        const last = lineIndex(last_addr) orelse first;
        if (last != first and self.lineHasCode(last_addr)) {
            self.line_gen[last] +%= 1;
            hit = true;
        }
        if (hit) {
            self.smc_bypass = 2;
            self.smc_fresh = true;
        }
        return hit;
    }
};

pub inline fn isBranch(tag: Tag) bool {
    return switch (tag) {
        .b_cond, .b_uncond, .bl_suffix => true,
        else => false,
    };
}

/// Decodes one Thumb halfword into a cached op; null leaves the instruction to
/// the baseline decoder (push/pop, LDM/STM, BX, SWI, undefined encodings).
pub fn decodeThumb(pc: u32, o: u16) ?Op {
    const group = o >> 11;
    const d = o & 7;
    const n = (o >> 3) & 7;
    const m = (o >> 6) & 7;
    const h = (o >> 8) & 7;
    const imm8 = o & 255;
    const off5 = (o >> 6) & 31;
    switch (group) {
        0...2 => return .{ .tag = .shift_imm, .a = @intCast(d), .b = @intCast(n), .imm = (@as(u32, group) << 8) | off5 },
        3 => return .{ .tag = .addsub, .a = @intCast(d), .b = @intCast(n), .c = @intCast(m), .imm = (@as(u32, (o >> 10) & 1)) | (@as(u32, (o >> 9) & 1) << 1) },
        4 => return .{ .tag = .mov_imm, .a = @intCast(h), .imm = imm8 },
        5 => return .{ .tag = .cmp_imm, .a = @intCast(h), .imm = imm8 },
        6 => return .{ .tag = .add_imm, .a = @intCast(h), .imm = imm8 },
        7 => return .{ .tag = .sub_imm, .a = @intCast(h), .imm = imm8 },
        8 => {
            if ((o >> 10) & 1 != 0) {
                const src = (o >> 3) & 15;
                const kind = (o >> 8) & 3;
                if (kind == 3) return null; // BX / undefined BLX register
                const dest = d | ((o >> 4) & 8);
                if (dest == 15) return null; // high-register PC write: control flow
                return .{ .tag = .hi, .a = @intCast(dest), .b = @intCast(src), .imm = kind };
            }
            return .{ .tag = .alu8, .a = @intCast(d), .b = @intCast(n), .imm = (o >> 6) & 15 };
        },
        9 => return .{ .tag = .ldr_lit, .a = @intCast(h), .imm = ((pc +% 4) & 0xfffffffc) +% (@as(u32, imm8) * 4) },
        10, 11 => return .{ .tag = .mem_reg, .a = @intCast((o >> 9) & 7), .b = @intCast(d), .c = @intCast(n), .imm = m },
        12...17 => {
            const kind: u8 = switch (group) {
                12 => 0,
                13 => 4,
                14 => 2,
                15 => 6,
                16 => 1,
                else => 5,
            };
            const scaled: u32 = switch (group) {
                12, 13 => @as(u32, off5) * 4,
                16, 17 => @as(u32, off5) * 2,
                else => off5,
            };
            return .{ .tag = .mem_imm, .a = kind, .b = @intCast(d), .c = @intCast(n), .imm = scaled };
        },
        18, 19 => return .{ .tag = .mem_sp, .a = if (group == 18) 0 else 4, .b = @intCast(h), .imm = @as(u32, imm8) * 4 },
        20 => return .{ .tag = .load_addr_pc, .a = @intCast(h), .imm = ((pc +% 4) & 0xfffffffc) +% (@as(u32, imm8) * 4) },
        21 => return .{ .tag = .load_addr_sp, .a = @intCast(h), .imm = @as(u32, imm8) * 4 },
        22...25 => return null, // push/pop/LDM/STM
        26, 27 => {
            const k = (o >> 8) & 15;
            if (k >= 14) return null; // undefined / SWI
            return .{ .tag = .b_cond, .a = @intCast(k), .imm = pc +% 4 +% sx(8, o) *% 2 };
        },
        28 => return .{ .tag = .b_uncond, .imm = pc +% 4 +% (sx(11, o) *% 2) },
        30 => return .{ .tag = .bl_prefix, .imm = sx(11, o) *% 4096 },
        31 => return .{ .tag = .bl_suffix, .imm = @as(u32, o & 2047) * 2 },
        else => return null,
    }
}

test "Thumb decode covers the common ALU, memory and branch forms" {
    const eq = std.testing.expectEqual;
    try eq(Tag.shift_imm, decodeThumb(0x03000000, 0x0080).?.tag);
    try eq(@as(u32, 0x03000000 + 4 + 2 * @as(i32, -8)), decodeThumb(0x03000000, 0xd1f8).?.imm);
    try eq(@as(u32, 0x03000000 + 4 + 2 * @as(i32, -4)), decodeThumb(0x03000000, 0xd9fc).?.imm);
    try eq(null, decodeThumb(0x03000000, 0xb500)); // push
    try eq(null, decodeThumb(0x03000000, 0xdf00)); // swi
    try eq(null, decodeThumb(0x03000000, 0x4770)); // bx lr
}

test "invalidateRom drops ROM blocks and keeps RAM block generations" {
    var cache: Cache = .{};
    cache.entries[3] = .{ .pc = 0x08000000, .ram = false, .thumb = true, .len = 2 };
    cache.entries[7] = .{ .pc = 0x02000000, .ram = true, .thumb = true, .len = 1, .gen = .{ 5, 0, 0 } };
    cache.line_gen[0] = 5;
    cache.invalidateRom();
    try std.testing.expectEqual(@as(u32, 0xffffffff), cache.entries[3].pc);
    try std.testing.expectEqual(@as(u32, 0x02000000), cache.entries[7].pc);
    try std.testing.expectEqual(@as(u32, 5), cache.entries[7].gen[0]);
    try std.testing.expectEqual(@as(u32, 5), cache.line_gen[0]);
}
