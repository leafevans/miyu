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
    // Thumb ops added for the extended cached executor (see gba.zig).
    sp_adjust,
    block,
    bx,
    hi_pc,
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
    /// Code-write epoch snapshotted at compilation; an unchanged epoch skips
    /// the per-line generation checks in `cachedBlockFresh`.
    code_epoch: u32 = 0,
    /// Generation snapshots for the 1..3 64-byte lines covering ops + two tails.
    gen: [3]u32 = @splat(0),
    /// Raw opcodes of the two instructions after the block, used to rebuild the
    /// two-slot prefetch pipe when a store inside a RAM block modifies code.
    tail0: u32 = 0,
    tail1: u32 = 0,
    ops: [max_ops]Op = @splat(.{}),
};

/// Number of direct-mapped compiled ARM blocks.
pub const jit_entry_count = 4096;

/// Longest compiled ARM block in 64-byte source lines (48 instructions are 192
/// bytes, so a block starting at the last word of a line still fits in four).
pub const jit_max_lines = 4;

/// One compiled ARM block: PC, instruction count, cycle bound and the host
/// entry point. Source line generations live in `Cache.jit_gen` so the hot
/// lookup only touches one 32-byte record.
pub const JitEntry = struct {
    code: ?*const anyopaque = null,
    pc: u32 = 0xffffffff,
    /// Packed Game Pak wait states and cartridge window flags baked into the
    /// block; a mismatch recompiles (and 0 disables direct ROM accesses).
    rom_cfg: u32 = 0,
    max_cycles: u16 = 0,
    len: u8 = 0,
    ewram_wait: u8 = 0,
    /// Code-write epoch snapshotted at compilation.
    code_epoch: u32 = 0,
    _pad: u64 = 0,
};

pub const Cache = struct {
    /// Instructions remaining in the old two-slot prefetch pipe that the
    /// baseline path must still retire after an SMC store. Zero re-enables cache
    /// lookup.
    smc_bypass: u8 = 0,
    /// Bumped whenever a write invalidates a cached code line. JIT entries
    /// remember the epoch so an unchanged epoch skips per-line freshness loads.
    code_epoch: u32 = 0,
    entries: [entry_count]Block = @splat(.{}),
    /// Raw opcodes of compiled Thumb blocks, kept beside the hot Block array:
    /// only the rare SMC prefetch-window rebuild reads them.
    block_raw: [entry_count][max_ops]u32 = @splat(@splat(0)),
    /// Per-64-byte-line write generations (EWRAM lines first, then IWRAM).
    line_gen: [total_lines]u32 = @splat(0),
    /// Per-64-byte-line bitmask of bytes belonging to cached code. A store
    /// only invalidates a line when it overlaps actual code bytes, so data
    /// sharing a line with code never forces an SMC fallback.
    code_mask: [total_lines]u64 = @splat(0),
    /// Compiled ARM blocks live last so the interpreter/Thumb block cache's hot
    /// fields stay close to the front of the allocation.
    jit_entries: [jit_entry_count]JitEntry = @splat(.{}),
    /// Source-line generations for the JIT blocks (cold: only read when the
    /// global code epoch changed since compilation).
    jit_gen: [jit_entry_count][jit_max_lines]u32 = @splat(@splat(0)),
    /// Per-cache executable code arena (host-transient; freed with the cache).
    jit_pool: ?[*]u8 = null,
    jit_pool_used: usize = 0,
    jit_disabled: bool = false,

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

    /// Drops every compiled ARM block and rewinds the code arena without
    /// freeing it. Callers compile before entering generated code, so no JIT
    /// frame is active when the arena is reclaimed.
    pub fn reclaimJitArena(self: *Cache) void {
        for (&self.jit_entries) |*e| e.* = .{};
        self.jit_pool_used = 0;
    }

    pub inline fn lineIndex(addr: u32) ?usize {
        return switch (addr >> 24) {
            2 => @intCast((addr & 0x3ffff) >> 6),
            3 => wram_lines + @as(usize, @intCast((addr & 0x7fff) >> 6)),
            else => null,
        };
    }

    inline fn rangeBits(lo: u6, hi: u6) u64 {
        const width: u7 = @as(u7, hi) - @as(u7, lo) + 1;
        const base: u64 = if (width >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(width)) - 1;
        return base << lo;
    }

    /// True when any byte of `[addr, addr+size)` belongs to known code.
    pub inline fn codeHit(self: *const Cache, addr: u32, size: u32) bool {
        const first = lineIndex(addr) orelse return false;
        const last_addr = addr +% size -% 1;
        const lo: u6 = @intCast(addr & 63);
        const hi: u6 = @intCast(last_addr & 63);
        // One-line fast path: most RAM lines never hold code at all.
        if (lo <= hi) {
            const m = self.code_mask[first];
            if (m == 0) return false;
            return m & rangeBits(lo, hi) != 0;
        }
        const last = lineIndex(last_addr) orelse return false;
        if (self.code_mask[first] >> lo != 0) return true;
        return self.code_mask[last] & rangeBits(0, hi) != 0;
    }

    /// Marks the exact bytes `[addr, addr+size)` as code.
    pub inline fn markCode(self: *Cache, addr: u32, size: u32) void {
        const first = lineIndex(addr) orelse return;
        const last_addr = addr +% size -% 1;
        const last = lineIndex(last_addr) orelse first;
        const lo: u6 = @intCast(addr & 63);
        const hi: u6 = @intCast(last_addr & 63);
        var line = first;
        var start: u6 = lo;
        while (true) {
            const end_bit: u6 = if (line == last) hi else 63;
            self.code_mask[line] |= rangeBits(start, end_bit);
            if (line == last) break;
            line += 1;
            start = 0;
        }
    }

    /// Called on every RAM write before the bytes land. Returns true if the
    /// write overlaps cached code bytes, bumping the generations of exactly
    /// the code lines it touched so the old prefetch window retires first.
    pub inline fn touchWrite(self: *Cache, addr: u32, size: u32) bool {
        const first = lineIndex(addr) orelse return false;
        const last_addr = addr +% size -% 1;
        const lo: u6 = @intCast(addr & 63);
        const hi: u6 = @intCast(last_addr & 63);
        if (lo <= hi) {
            // One-line fast path: a line that never held code cannot be
            // invalidated, which covers almost every RAM store.
            const m = self.code_mask[first];
            if (m == 0 or m & rangeBits(lo, hi) == 0) return false;
            self.line_gen[first] +%= 1;
        } else {
            const last = lineIndex(last_addr) orelse return false;
            var hit = false;
            if (self.code_mask[first] >> lo != 0) {
                self.line_gen[first] +%= 1;
                hit = true;
            }
            if (self.code_mask[last] & rangeBits(0, hi) != 0) {
                self.line_gen[last] +%= 1;
                hit = true;
            }
            if (!hit) return false;
        }
        self.smc_bypass = 2;
        self.code_epoch +%= 1;
        return true;
    }
};

pub inline fn isBranch(tag: Tag) bool {
    return switch (tag) {
        .b_cond, .b_uncond, .bl_suffix, .bx, .hi_pc => true,
        else => false,
    };
}

/// Decodes one Thumb halfword into a cached op; null leaves SWI (0xdfxx),
/// undefined encodings, and the BLX register form to the baseline decoder.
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
                if (kind == 3) {
                    if (o & 0x07 != 0) return null; // BLX register form: undefined on ARM7TDMI
                    return .{ .tag = .bx, .a = @intCast(src) };
                }
                const dest = d | ((o >> 4) & 8);
                if (dest == 15) return .{ .tag = .hi_pc, .a = @intCast(src), .b = @intCast(kind) };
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
        22, 23 => {
            if (o & 0xff00 == 0xb000) {
                // ADD/SUB SP, #imm: a = 1 for subtract, imm = byte delta.
                return .{ .tag = .sp_adjust, .a = @intCast((o >> 7) & 1), .imm = (@as(u32, o & 127)) * 4 };
            }
            if (o & 0xf600 != 0xb400) return null; // undefined encoding
            const pop = (o >> 11) & 1;
            var list: u32 = imm8;
            if ((o >> 8) & 1 != 0) list |= if (pop != 0) @as(u32, 0x8000) else @as(u32, 0x4000);
            // push: no load, up=0, pre=1, writeback; pop: load, up=1, pre=0, writeback.
            return .{ .tag = .block, .a = 13, .b = @intCast(pop), .c = if (pop != 0) @as(u8, 5) else @as(u8, 6), .imm = list };
        },
        24, 25 => return .{ .tag = .block, .a = @intCast(h), .b = @intCast((o >> 11) & 1), .c = 5, .imm = imm8 },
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
    try eq(null, decodeThumb(0x03000000, 0xdf00)); // swi
    // push {lr}: block a=13, store, up=0/pre=1/wb=1, list = LR.
    const push = decodeThumb(0x03000000, 0xb500).?;
    try eq(Tag.block, push.tag);
    try eq(@as(u8, 13), push.a);
    try eq(@as(u8, 0), push.b);
    try eq(@as(u8, 6), push.c);
    try eq(@as(u32, 0x4000), push.imm);
    // pop {r4, pc}: load, up=1/pre=0/wb=1, list = 0x8010.
    const pop = decodeThumb(0x03000000, 0xbd10).?;
    try eq(Tag.block, pop.tag);
    try eq(@as(u8, 1), pop.b);
    try eq(@as(u8, 5), pop.c);
    try eq(@as(u32, 0x8010), pop.imm);
    // sp adjust: sub sp, #16.
    const adj = decodeThumb(0x03000000, 0xb084).?;
    try eq(Tag.sp_adjust, adj.tag);
    try eq(@as(u8, 1), adj.a);
    try eq(@as(u32, 16), adj.imm);
    // BX lr: a = 14; high-register mov pc, r3 is a PC-writing hi_pc.
    const bxop = decodeThumb(0x03000000, 0x4770).?;
    try eq(Tag.bx, bxop.tag);
    try eq(@as(u8, 14), bxop.a);
    const movpc = decodeThumb(0x03000000, 0x469f).?; // mov pc, r3
    try eq(Tag.hi_pc, movpc.tag);
    try eq(@as(u8, 3), movpc.a);
    try eq(@as(u8, 2), movpc.b);
    try eq(Tag.hi_pc, decodeThumb(0x03000000, 0x449f).?.tag); // add pc, r3
    // LDMIA r1!, {r0, r2}: block a=1, load, up=1/pre=0/wb=1.
    const ldm = decodeThumb(0x03000000, 0xc905).?;
    try eq(Tag.block, ldm.tag);
    try eq(@as(u8, 1), ldm.a);
    try eq(@as(u8, 1), ldm.b);
    try eq(@as(u8, 5), ldm.c);
    try eq(@as(u32, 5), ldm.imm);
}

test "byte-precise code masks ignore data sharing a 64-byte line" {
    var cache: Cache = .{};
    const code = 0x03000000;
    cache.markCode(code, 4);
    try std.testing.expect(cache.codeHit(code, 4));
    try std.testing.expect(cache.codeHit(code + 3, 1));
    try std.testing.expect(!cache.codeHit(code + 4, 4));
    // Data in the same 64-byte line is not code: stores neither bump the
    // generation nor start an SMC bypass window.
    const data = 0x03000010;
    const iw_line = wram_lines;
    try std.testing.expect(cache.touchWrite(data, 4) == false);
    try std.testing.expectEqual(@as(u32, 0), cache.line_gen[iw_line]);
    try std.testing.expectEqual(@as(u32, 0), cache.code_epoch);
    try std.testing.expectEqual(@as(u8, 0), cache.smc_bypass);
    // A store overlapping the marked code bytes invalidates the line.
    try std.testing.expect(cache.touchWrite(code + 2, 2));
    try std.testing.expectEqual(@as(u32, 1), cache.line_gen[iw_line]);
    try std.testing.expectEqual(@as(u32, 1), cache.code_epoch);
    try std.testing.expectEqual(@as(u8, 2), cache.smc_bypass);
}

test "code masks cover ranges that cross a line boundary" {
    var cache: Cache = .{};
    // 0x3e..0x41 spans the end of line 0 and start of line 1.
    cache.markCode(0x0300003e, 4);
    try std.testing.expect(cache.codeHit(0x0300003e, 2));
    try std.testing.expect(cache.codeHit(0x03000040, 2));
    try std.testing.expect(!cache.codeHit(0x0300003c, 2));
    try std.testing.expect(cache.touchWrite(0x03000040, 1));
    try std.testing.expectEqual(@as(u32, 0), cache.line_gen[wram_lines]);
    try std.testing.expectEqual(@as(u32, 1), cache.line_gen[wram_lines + 1]);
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
