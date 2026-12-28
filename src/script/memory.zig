// SPDX-License-Identifier: MPL-2.0
//! Raw memory domains for Lua scripts. Offsets are relative to each domain.
//! Single-window domains wrap on the mapped window; multi-bank and ROM domains
//! (GB WRAM/VRAM/cart0, GBA save/ROM) are indexed flat across `Info.size` bytes,
//! while `Info.bound` still describes the CPU-visible window. Uncached RAM/save
//! bytes go direct; IO, palette, VRAM and OAM go through the bus so renderer
//! caches stay coherent.
const Core = @import("../core.zig").Core;
const Debugger = @import("../debugger/debugger.zig");

/// Raw memory domain identifiers; each domain method stores the backing value
/// as its Lua integer upvalue.
pub const Domain = enum(u8) {
    mem,
    bios,
    wram,
    iwram,
    io,
    palette,
    vram,
    oam,
    cart0,
    cart1,
    cart2,
    sram,
    flash,
    eeprom,
    hram,
};

/// Metadata for a memory domain: display name, CPU-visible window and total size.
pub const Info = struct {
    /// Short display name (for example "EWRAM" or "VRAM").
    name: []const u8,
    /// First address visible through the domain.
    base: u32,
    /// First address past the CPU-visible window (`base + window size`);
    /// multi-bank and ROM domains can address beyond it through `size`.
    bound: u32,
    /// Total addressable bytes; may span multiple banks (for example ROM).
    size: u32,
};

/// GB domains in table order exposed through `emu.memory`.
pub const gb_domains = [_]Domain{ .mem, .cart0, .vram, .sram, .wram, .oam, .io, .hram };
/// GBA domains in table order; save domains are filtered by `info`. `sram`
/// names both SRAM and Flash saves (the latter's short name: "Flash"); `flash`
/// stays as a Miyu alias for Flash carts.
pub const gba_domains = [_]Domain{ .mem, .bios, .wram, .iwram, .io, .palette, .vram, .oam, .cart0, .cart1, .cart2, .sram, .flash, .eeprom };

/// Returns the null-terminated Lua field name for `id`.
pub fn tableKey(id: Domain) [*:0]const u8 {
    return switch (id) {
        .mem => "mem",
        .bios => "bios",
        .wram => "wram",
        .iwram => "iwram",
        .io => "io",
        .palette => "palette",
        .vram => "vram",
        .oam => "oam",
        .cart0 => "cart0",
        .cart1 => "cart1",
        .cart2 => "cart2",
        .sram => "sram",
        .flash => "flash",
        .eeprom => "eeprom",
        .hram => "hram",
    };
}

fn gbDomainInfo(m: anytype, id: Domain) ?Info {
    return switch (id) {
        .mem => .{ .name = "All", .base = 0, .bound = 0x10000, .size = 0x10000 },
        .cart0 => .{ .name = "ROM Bank", .base = 0, .bound = 0x8000, .size = 0x800000 },
        .vram => .{ .name = "VRAM", .base = 0x8000, .bound = 0xa000, .size = if (m.bus.cgb_hw) 0x4000 else 0x2000 },
        .sram => .{ .name = "SRAM", .base = 0xa000, .bound = 0xc000, .size = 0x8000 },
        .wram => .{ .name = "WRAM", .base = 0xc000, .bound = 0xe000, .size = if (m.bus.cgb_hw) 0x8000 else 0x2000 },
        .oam => .{ .name = "OAM", .base = 0xfe00, .bound = 0xfea0, .size = 0xa0 },
        .io => .{ .name = "MMIO", .base = 0xff00, .bound = 0xff80, .size = 0x80 },
        .hram => .{ .name = "HRAM", .base = 0xff80, .bound = 0xffff, .size = 0x7f },
        else => null,
    };
}

fn saveInfo(kind: @import("../gba/save.zig").Kind) ?Info {
    return switch (kind) {
        .sram => .{ .name = "SRAM", .base = 0x0e000000, .bound = 0x0e008000, .size = 0x8000 },
        .sram64 => .{ .name = "SRAM", .base = 0x0e000000, .bound = 0x0e010000, .size = 0x10000 },
        .flash64 => .{ .name = "Flash", .base = 0x0e000000, .bound = 0x0e010000, .size = 0x10000 },
        // Flash 1M has a 64 KiB mapped window (`end = base + 0x10000`) and a
        // 128 KiB total size; the upper bank is selected with the 0xB0
        // command. Domain offsets wrap on the mapped window.
        .flash128 => .{ .name = "Flash", .base = 0x0e000000, .bound = 0x0e010000, .size = 0x20000 },
        .eeprom512 => .{ .name = "EEPROM", .base = 0, .bound = 512, .size = 512 },
        .eeprom8k => .{ .name = "EEPROM", .base = 0, .bound = 8192, .size = 8192 },
        // Pending autodetect has no visible save domain yet: none is exposed
        // until the first save-bus access picks a device.
        .auto => null,
        .none => null,
    };
}

fn gbaDomainInfo(m: anytype, id: Domain) ?Info {
    return switch (id) {
        .mem => .{ .name = "All", .base = 0, .bound = 0x10000000, .size = 0x10000000 },
        .bios => .{ .name = "BIOS", .base = 0, .bound = 0x4000, .size = 0x4000 },
        .wram => .{ .name = "EWRAM", .base = 0x02000000, .bound = 0x02040000, .size = 0x40000 },
        .iwram => .{ .name = "IWRAM", .base = 0x03000000, .bound = 0x03008000, .size = 0x8000 },
        .io => .{ .name = "MMIO", .base = 0x04000000, .bound = 0x04000400, .size = 0x400 },
        .palette => .{ .name = "Palette", .base = 0x05000000, .bound = 0x05000400, .size = 0x400 },
        .vram => .{ .name = "VRAM", .base = 0x06000000, .bound = 0x06018000, .size = 0x18000 },
        .oam => .{ .name = "OAM", .base = 0x07000000, .bound = 0x07000400, .size = 0x400 },
        .cart0 => .{ .name = "ROM", .base = 0x08000000, .bound = 0x0a000000, .size = @intCast(m.bus.activeRom().len) },
        .cart1 => .{ .name = "ROM WS1", .base = 0x0a000000, .bound = 0x0c000000, .size = @intCast(m.bus.activeRom().len) },
        .cart2 => .{ .name = "ROM WS2", .base = 0x0c000000, .bound = 0x0e000000, .size = @intCast(m.bus.activeRom().len) },
        .sram, .flash, .eeprom => blk: {
            const save_info = saveInfo(m.bus.save.kind) orelse break :blk null;
            const kind = m.bus.save.kind;
            switch (id) {
                // GBA Flash saves are exposed under the `sram` key with short
                // name "Flash" (internal name `sram` in both Flash block
                // tables). Keep accepting it for SRAM saves too.
                .sram => if (kind != .sram and kind != .sram64 and kind != .flash64 and kind != .flash128) break :blk null,
                .flash => if (kind != .flash64 and kind != .flash128) break :blk null,
                .eeprom => if (kind != .eeprom512 and kind != .eeprom8k) break :blk null,
                else => unreachable,
            }
            break :blk save_info;
        },
        else => null,
    };
}

/// Returns metadata for a domain, or null when it does not exist for the
/// current model/save type.
pub fn info(core: *const Core, id: Domain) ?Info {
    return switch (core.*) {
        .gb => |*m| gbDomainInfo(m, id),
        .gba => |*m| gbaDomainInfo(m, id),
    };
}

fn windowOffset(domain: Info, offset: u32) u32 {
    const span = domain.bound - domain.base;
    if (span == 0) return 0;
    return offset % span;
}

/// Reads a byte at a domain-relative offset.
pub fn read8(core: *Core, id: Domain, offset: u32) u8 {
    const inf = info(core, id) orelse return 0;
    switch (core.*) {
        .gb => |*m| return switch (id) {
            .mem => Debugger.init(core).peek(offset & 0xffff),
            .cart0 => if (offset < m.bus.rom.len) m.bus.rom[offset] else 0xff,
            .vram => blk: {
                const norm = offset % inf.size;
                if (m.bus.cgb_hw) break :blk m.bus.video.vram[norm / 0x2000][norm % 0x2000];
                break :blk m.bus.video.vram[0][norm % 0x2000];
            },
            .sram => blk: {
                const norm = offset % 0x8000;
                break :blk if (norm < m.bus.ram_size) m.bus.sram[norm] else 0xff;
            },
            .wram => m.bus.wram[offset % inf.size],
            .oam => m.bus.video.oam[offset % 0xa0],
            .io => m.bus.io[offset % 0x80],
            .hram => m.bus.io[0x80 + offset % 0x7f],
            else => 0,
        },
        .gba => |*m| return switch (id) {
            .wram => m.bus.ewram[offset % 0x40000],
            .iwram => m.bus.iwram[offset % 0x8000],
            .sram, .flash, .eeprom => blk: {
                const bytes = m.bus.save.data[0..@intCast(inf.size)];
                // Flash 128K exposes the currently banked 64 KiB window like
                // the raw save view; other saves map straight onto their bytes.
                const bank: u32 = if (id != .eeprom and m.bus.save.kind == .flash128) @intCast(m.bus.save.bank) else 0;
                const norm = if (id == .eeprom) offset % inf.size else bank + windowOffset(inf, offset);
                break :blk if (norm < bytes.len) bytes[norm] else 0xff;
            },
            else => Debugger.init(core).peek(inf.base +% windowOffset(inf, offset)),
        },
    }
}

/// Writes a byte at a domain-relative offset.
pub fn write8(core: *Core, id: Domain, offset: u32, value: u8) void {
    const inf = info(core, id) orelse return;
    switch (core.*) {
        .gb => |*m| switch (id) {
            .mem => pokeByte(core, offset & 0xffff, value),
            .vram => {
                const norm = offset % inf.size;
                if (m.bus.cgb_hw) m.bus.video.vram[norm / 0x2000][norm % 0x2000] = value else m.bus.video.vram[0][norm % 0x2000] = value;
            },
            .sram => {
                const norm = offset % 0x8000;
                if (norm < m.bus.ram_size) m.bus.sram[norm] = value;
            },
            .wram => m.bus.wram[offset % inf.size] = value,
            .oam => m.bus.video.oam[offset % 0xa0] = value,
            .io => m.bus.io[offset % 0x80] = value,
            .hram => m.bus.io[0x80 + offset % 0x7f] = value,
            else => {},
        },
        .gba => |*m| switch (id) {
            .wram => {
                m.bus.noteCodeWrite(0x02000000 + (offset % 0x40000), 1);
                m.bus.ewram[offset % 0x40000] = value;
            },
            .iwram => {
                m.bus.noteCodeWrite(0x03000000 + (offset % 0x8000), 1);
                m.bus.iwram[offset % 0x8000] = value;
            },
            .sram, .flash, .eeprom => {
                const bytes = m.bus.save.data[0..@intCast(inf.size)];
                const bank: u32 = if (id != .eeprom and m.bus.save.kind == .flash128) @intCast(m.bus.save.bank) else 0;
                const norm = if (id == .eeprom) offset % inf.size else bank + windowOffset(inf, offset);
                if (norm < bytes.len) bytes[norm] = value;
            },
            else => pokeByte(core, inf.base +% windowOffset(inf, offset), value),
        },
    }
}

fn pokeByte(core: *Core, address: u32, value: u8) void {
    var debugger = Debugger.init(core);
    debugger.poke(address, value);
}
