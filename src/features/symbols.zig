// SPDX-License-Identifier: MPL-2.0
//! Minimal ELF32 little-endian symbol table reader for the debugger: reads the
//! section table and SHT_SYMTAB name/value/size fields only.
const std = @import("std");

pub const Entry = struct { address: u32, size: u32, name: []const u8 };

pub const Symbols = struct {
    bytes: []u8,
    entries: []Entry,

    /// Copies and parses `elf`; the result owns all name slices and needs `deinit`.
    /// Malformed or unsupported files give `error.InvalidElf`.
    pub fn load(allocator: std.mem.Allocator, elf: []const u8) !Symbols {
        if (elf.len < 52) return error.InvalidElf;
        if (!std.mem.eql(u8, elf[0..4], "\x7fELF") or elf[4] != 1 or elf[5] != 1) return error.InvalidElf;
        const owned = try allocator.dupe(u8, elf);
        errdefer allocator.free(owned);
        const section_offset = try read32(owned, 0x20);
        const section_entry_size = try read16(owned, 0x2e);
        const section_count = try read16(owned, 0x30);
        if (section_entry_size < 40 or section_count == 0) return error.InvalidElf;
        var symtab: ?Section = null;
        var index: usize = 0;
        while (index < section_count) : (index += 1) {
            const offset = @as(u64, section_offset) + @as(u64, index) * section_entry_size;
            if (offset + 40 > owned.len) return error.InvalidElf;
            const section: Section = .{
                .kind = try read32(owned, @intCast(offset + 4)),
                .offset = try read32(owned, @intCast(offset + 16)),
                .size = try read32(owned, @intCast(offset + 20)),
                .link = try read32(owned, @intCast(offset + 24)),
                .entry_size = try read32(owned, @intCast(offset + 36)),
            };
            if (section.kind == 2) symtab = section;
        }
        const table = symtab orelse return error.InvalidElf;
        if (table.entry_size < 16 or table.link >= section_count) return error.InvalidElf;
        const str_offset = @as(u64, section_offset) + @as(u64, table.link) * section_entry_size;
        if (str_offset + 40 > owned.len) return error.InvalidElf;
        const strtab_offset = try read32(owned, @intCast(str_offset + 16));
        const strtab_size = try read32(owned, @intCast(str_offset + 20));
        if (@as(u64, strtab_offset) + strtab_size > owned.len or @as(u64, table.offset) + table.size > owned.len) return error.InvalidElf;
        const strtab = owned[strtab_offset..][0..strtab_size];
        var list: std.ArrayList(Entry) = .empty;
        errdefer list.deinit(allocator);
        var offset: u64 = table.offset;
        const end: u64 = @as(u64, table.offset) + table.size;
        while (offset + 16 <= end) : (offset += table.entry_size) {
            const at: usize = @intCast(offset);
            const name_offset = try read32(owned, at);
            const value = try read32(owned, at + 4);
            const size = try read32(owned, at + 8);
            if (name_offset == 0 or name_offset >= strtab.len) continue;
            const rest = strtab[name_offset..];
            const zero = std.mem.indexOfScalar(u8, rest, 0) orelse continue;
            if (zero == 0) continue;
            try list.append(allocator, .{ .address = value, .size = size, .name = rest[0..zero] });
        }
        return .{ .bytes = owned, .entries = try list.toOwnedSlice(allocator) };
    }

    pub fn deinit(self: *Symbols, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        allocator.free(self.bytes);
        self.* = undefined;
    }

    /// First symbol whose range contains `address`; size-zero symbols match exactly.
    pub fn find(self: *const Symbols, address: u32) ?Entry {
        for (self.entries) |entry| {
            if (entry.size != 0) {
                if (address >= entry.address and @as(u64, address) < @as(u64, entry.address) + entry.size) return entry;
            } else if (address == entry.address) return entry;
        }
        return null;
    }

    /// Returns the symbol name containing `address`, if any.
    pub fn nameAt(self: *const Symbols, address: u32) ?[]const u8 {
        return (self.find(address) orelse return null).name;
    }
};

const Section = struct { kind: u32, offset: u32, size: u32, link: u32, entry_size: u32 };

fn read16(bytes: []const u8, offset: usize) !u16 {
    if (offset + 2 > bytes.len) return error.InvalidElf;
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn read32(bytes: []const u8, offset: usize) !u32 {
    if (offset + 4 > bytes.len) return error.InvalidElf;
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

const testing = std.testing;

fn write32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

fn write16(bytes: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
}

test "ELF32 symbol reader finds names and value ranges" {
    var elf: [0x180]u8 = @splat(0);
    @memcpy(elf[0..4], "\x7fELF");
    elf[4] = 1; // ELFCLASS32
    elf[5] = 1; // little endian
    write32(&elf, 0x20, 0x100); // e_shoff
    write16(&elf, 0x2e, 40); // e_shentsize
    write16(&elf, 0x30, 3); // e_shnum: null, strtab, symtab
    const strtab = "\x00main\x00loop\x00";
    @memcpy(elf[0x40..][0..strtab.len], strtab);
    // Section 1: .strtab
    write32(&elf, 0x100 + 40 + 4, 3);
    write32(&elf, 0x100 + 40 + 16, 0x40);
    write32(&elf, 0x100 + 40 + 20, strtab.len);
    // Section 2: .symtab linked to section 1
    write32(&elf, 0x100 + 80 + 4, 2);
    write32(&elf, 0x100 + 80 + 16, 0x80);
    write32(&elf, 0x100 + 80 + 20, 48);
    write32(&elf, 0x100 + 80 + 24, 1);
    write32(&elf, 0x100 + 80 + 36, 16);
    // Symbols: null, main (0x08000000 size 4), loop (0x08000010 size 0)
    write32(&elf, 0x80 + 16, 1);
    write32(&elf, 0x80 + 20, 0x08000000);
    write32(&elf, 0x80 + 24, 4);
    write32(&elf, 0x80 + 32, 6);
    write32(&elf, 0x80 + 36, 0x08000010);
    var symbols = try Symbols.load(testing.allocator, &elf);
    defer symbols.deinit(testing.allocator);
    try testing.expectEqualStrings("main", symbols.nameAt(0x08000002).?);
    try testing.expectEqualStrings("loop", symbols.nameAt(0x08000010).?);
    try testing.expect(symbols.nameAt(0x08000004) == null);
}
