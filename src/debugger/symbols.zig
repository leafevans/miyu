// SPDX-License-Identifier: MPL-2.0
//! Debugger symbol maps: ELF symbol tables + plain-text `.sym` files.
//!
//! `Symbols.load` reads `.symtab` of a little-endian ELF32/ELF64 file
//! (SHT_SYMTAB only; `.dynsym`, `.symtab_shndx`, big-endian unsupported).
//! Each symbol -> an `Entry` with name, `st_value`, `st_size`. Names must be
//! non-empty and NUL-terminated in the linked string table; entries lacking a
//! usable name are skipped. ELF64 values/sizes that don't fit the 32-bit
//! `Entry` fields are skipped, never truncated. Malformed/truncated/unsupported
//! ELF -> `error.InvalidElf`. `Symbols.loadAny` picks `load` when data starts
//! with the ELF magic, else `loadSym`.
//!
//! `Symbols.loadSym` reads a text map: one symbol per line; blank lines,
//! `;`/`#` comments (to EOL) and `[section]` headers (WLA-DX style) ignored.
//! Other unparsable lines are skipped; input yielding no symbol ->
//! `error.NoSymbols`. Accepted forms (hex case-insensitive; addresses 1-8 hex
//! digits, must fit u32):
//!
//!   * `XXXXXXXX name`      address first, whitespace separated
//!   * `XXXXXXXX: name`     address first, colon separated
//!   * `name = 0xXXXXXXXX`  name/value, `0x` prefix optional
//!   * `name: 0xXXXXXXXX`   name/value, `0x` prefix optional
//!   * `BB:AAAA name`       WLA-DX/RGBDS bank:offset label (1-2 hex-digit bank,
//!                          up to 4 hex-digit offset), mapped to a GB CPU
//!                          address: bank 0 -> `offset`, any other bank ->
//!                          `0x4000 | (offset & 0x3fff)`.
//!
//! Names are single tokens without whitespace. In address-first lines a name
//! may contain `:` (assembler-style data labels like `80000010 .dbl:0010`). `.sym`
//! entries have `size = 0`, so `find` matches them only at their exact address.
//! Duplicate names/addresses are kept in file order. A `name: value` line whose
//! bare-hex name is all hex digits is read as address-first `XXXXXXXX: name`;
//! write `name: 0x...` to avoid that. `loadSym` copies the text and owns all
//! name slices; `deinit` frees them.
const std = @import("std");

/// One symbol-table entry: start address, byte size (0 for `.sym` maps) and the
/// borrowed symbol name.
pub const Entry = struct { address: u32, size: u32, name: []const u8 };

const elf_magic = "\x7fELF";

const Format = enum { elf32, elf64 };

/// Symbol entries in file order plus the owned backing buffers created by
/// `load`, `loadSym` or `loadAny`; `find` is a linear scan. Use `deinit` to
/// release everything.
pub const Symbols = struct {
    bytes: []u8,
    entries: []Entry,

    /// Copies and parses an ELF32 or ELF64 little-endian `elf`; the result
    /// owns all name slices and needs `deinit`. Malformed, truncated or
    /// unsupported files give `error.InvalidElf`.
    pub fn load(allocator: std.mem.Allocator, elf: []const u8) !Symbols {
        if (elf.len < 6 or !std.mem.eql(u8, elf[0..4], elf_magic)) return error.InvalidElf;
        const format: Format = switch (elf[4]) {
            1 => .elf32,
            2 => .elf64,
            else => return error.InvalidElf,
        };
        if (elf[5] != 1) return error.InvalidElf; // ELFDATA2LSB only
        const header_len: usize = switch (format) {
            .elf32 => 52,
            .elf64 => 64,
        };
        if (elf.len < header_len) return error.InvalidElf;
        const section_min: u64 = switch (format) {
            .elf32 => 40,
            .elf64 => 64,
        };
        const symbol_min: u64 = switch (format) {
            .elf32 => 16,
            .elf64 => 24,
        };
        const owned = try allocator.dupe(u8, elf);
        errdefer allocator.free(owned);
        const file_len: u64 = owned.len;
        const section_offset: u64 = switch (format) {
            .elf32 => try read32(owned, 0x20),
            .elf64 => try read64(owned, 0x28),
        };
        const section_entry_size: u64 = try read16(owned, switch (format) {
            .elf32 => 0x2e,
            .elf64 => 0x3a,
        });
        const section_count_field: u64 = try read16(owned, switch (format) {
            .elf32 => 0x30,
            .elf64 => 0x3c,
        });
        if (section_entry_size < section_min) return error.InvalidElf;
        // A zero offset means there is no section header table to read.
        if (section_offset == 0 or section_offset > file_len) return error.InvalidElf;
        const table_room = file_len - section_offset;
        // Extended section numbering: e_shnum == 0 stores the real count in
        // sh_size of the null section header.
        var section_count: u64 = section_count_field;
        if (section_count == 0) {
            if (section_entry_size > table_room) return error.InvalidElf;
            section_count = (try readSection(owned, format, section_offset, section_entry_size, 0)).size;
        }
        // Every section header must lie inside the file; this also bounds the
        // index arithmetic in readSection.
        if (section_count == 0 or section_count > table_room / section_entry_size) return error.InvalidElf;
        var symtab: ?Section = null;
        var index: u64 = 0;
        while (index < section_count) : (index += 1) {
            const section = try readSection(owned, format, section_offset, section_entry_size, index);
            if (section.kind == 2) symtab = section; // SHT_SYMTAB
        }
        const table = symtab orelse return error.InvalidElf;
        if (table.entry_size < symbol_min or table.link >= section_count) return error.InvalidElf;
        const strtab_section = try readSection(owned, format, section_offset, section_entry_size, table.link);
        const table_bytes = try rangeOf(owned, table.offset, table.size);
        const strtab = try rangeOf(owned, strtab_section.offset, strtab_section.size);
        var list: std.ArrayList(Entry) = .empty;
        errdefer list.deinit(allocator);
        const min_symbol: usize = @intCast(symbol_min);
        const step: u64 = table.entry_size;
        var pos: usize = 0;
        while (pos + min_symbol <= table_bytes.len) {
            const name_offset = try read32(table_bytes, pos);
            var value: u64 = undefined;
            var size: u64 = undefined;
            switch (format) {
                .elf32 => {
                    value = try read32(table_bytes, pos + 4);
                    size = try read32(table_bytes, pos + 8);
                },
                .elf64 => {
                    value = try read64(table_bytes, pos + 8);
                    size = try read64(table_bytes, pos + 16);
                },
            }
            // ELF64 fields wider than Entry are skipped, not truncated.
            if (name_offset != 0 and name_offset < strtab.len and value <= std.math.maxInt(u32) and size <= std.math.maxInt(u32)) {
                const rest = strtab[name_offset..];
                if (std.mem.indexOfScalar(u8, rest, 0)) |zero| {
                    if (zero != 0) try list.append(allocator, .{ .address = @intCast(value), .size = @intCast(size), .name = rest[0..zero] });
                }
            }
            if (step > table_bytes.len - pos) break;
            pos += @intCast(step);
        }
        const entries = try list.toOwnedSlice(allocator);
        return .{ .bytes = owned, .entries = entries };
    }

    /// Copies and parses a `.sym` text symbol map (see the file comment for
    /// the accepted syntax). The result owns its text and name slices.
    /// Unparsable lines are skipped; no valid symbols at all gives
    /// `error.NoSymbols`.
    pub fn loadSym(allocator: std.mem.Allocator, text: []const u8) !Symbols {
        const owned = try allocator.dupe(u8, text);
        errdefer allocator.free(owned);
        var list: std.ArrayList(Entry) = .empty;
        errdefer list.deinit(allocator);
        var lines = std.mem.splitScalar(u8, owned, '\n');
        while (lines.next()) |raw| {
            const content = std.mem.trim(u8, raw, " \t\r");
            if (content.len == 0) continue;
            const line = std.mem.trim(u8, stripComment(content), " \t\r");
            if (line.len == 0) continue;
            if (line.len >= 2 and line[0] == '[' and line[line.len - 1] == ']') continue;
            const entry = parseSymLine(line) orelse continue;
            try list.append(allocator, entry);
        }
        if (list.items.len == 0) return error.NoSymbols;
        const entries = try list.toOwnedSlice(allocator);
        return .{ .bytes = owned, .entries = entries };
    }

    /// Reads an ELF image (detected by its magic) with `load`, otherwise a
    /// `.sym` text map with `loadSym`. ELF data never falls back to text.
    pub fn loadAny(allocator: std.mem.Allocator, data: []const u8) !Symbols {
        if (std.mem.startsWith(u8, data, elf_magic)) return load(allocator, data);
        return loadSym(allocator, data);
    }

    /// Releases the entry array and owned text buffer; the table must not be
    /// used afterwards.
    pub fn deinit(self: *Symbols, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        allocator.free(self.bytes);
        self.* = undefined;
    }

    /// First symbol in file order whose range contains `address`; size-zero
    /// symbols match exactly.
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

const Section = struct { kind: u32, offset: u64, size: u64, link: u32, entry_size: u64 };

/// Reads one section header. Callers guarantee that the whole section table
/// lies inside `bytes` and `index` is a valid section index.
fn readSection(bytes: []const u8, format: Format, table_offset: u64, entry_size: u64, index: u64) !Section {
    const at: usize = @intCast(table_offset + index * entry_size);
    return switch (format) {
        .elf32 => .{
            .kind = try read32(bytes, at + 4),
            .offset = try read32(bytes, at + 16),
            .size = try read32(bytes, at + 20),
            .link = try read32(bytes, at + 24),
            .entry_size = try read32(bytes, at + 36),
        },
        .elf64 => .{
            .kind = try read32(bytes, at + 4),
            .offset = try read64(bytes, at + 24),
            .size = try read64(bytes, at + 32),
            .link = try read32(bytes, at + 40),
            .entry_size = try read64(bytes, at + 56),
        },
    };
}

/// Bounds-checked subslice: `offset..offset + size` must lie inside `bytes`.
fn rangeOf(bytes: []const u8, offset: u64, size: u64) ![]const u8 {
    const len: u64 = bytes.len;
    if (offset > len or size > len - offset) return error.InvalidElf;
    return bytes[@intCast(offset)..][0..@intCast(size)];
}

fn read16(bytes: []const u8, offset: usize) !u16 {
    if (offset > bytes.len or bytes.len - offset < 2) return error.InvalidElf;
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn read32(bytes: []const u8, offset: usize) !u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return error.InvalidElf;
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn read64(bytes: []const u8, offset: usize) !u64 {
    if (offset > bytes.len or bytes.len - offset < 8) return error.InvalidElf;
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

/// Truncates a line at the first `;` or `#` comment marker.
fn stripComment(line: []const u8) []const u8 {
    for (line, 0..) |c, index| {
        if (c == ';' or c == '#') return line[0..index];
    }
    return line;
}

/// A symbol name is a non-empty, single token without whitespace or controls.
fn isSymName(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn isHexDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (hexDigit(c) == null) return false;
    }
    return true;
}

fn hexDigit(c: u8) ?u32 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Parses 1-8 hex digits into a u32 (longer or non-hex tokens are rejected).
fn parseHex32(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 8) return null;
    var value: u32 = 0;
    for (text) |c| {
        const digit = hexDigit(c) orelse return null;
        value = (value << 4) | digit;
    }
    return value;
}

fn startsWithHexPrefix(text: []const u8) bool {
    return text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X');
}

/// Parses a `0x`-prefixed or bare 1-8 digit hex value.
fn parseHexValue(text: []const u8) ?u32 {
    if (startsWithHexPrefix(text)) return parseHex32(text[2..]);
    return parseHex32(text);
}

/// Parses one trimmed, comment-free `.sym` line; null means "not a symbol".
fn parseSymLine(line: []const u8) ?Entry {
    // `name = value`
    if (std.mem.indexOfScalar(u8, line, '=')) |equals| {
        const name = std.mem.trim(u8, line[0..equals], " \t");
        const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
        if (!isSymName(name)) return null;
        const address = parseHexValue(value) orelse return null;
        return .{ .address = address, .size = 0, .name = name };
    }
    // `XXXXXXXX name` (address-first maps), including data labels whose name
    // contains a colon, e.g. `80000010 .dbl:0010`.
    {
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        if (tokens.next()) |first| {
            if (tokens.next()) |name| {
                if (tokens.next() == null and isSymName(name)) {
                    if (parseHex32(first)) |address| return .{ .address = address, .size = 0, .name = name };
                }
            }
        }
    }
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const left = std.mem.trim(u8, line[0..colon], " \t");
    const right = std.mem.trim(u8, line[colon + 1 ..], " \t");
    if (left.len == 0 or right.len == 0) return null;
    if (startsWithHexPrefix(right)) {
        // `name: 0xXXXXXXXX`
        if (!isSymName(left)) return null;
        const address = parseHexValue(right) orelse return null;
        return .{ .address = address, .size = 0, .name = left };
    }
    if (isHexDigits(left)) {
        // WLA-DX/RGBDS bank:offset label `BB:AAAA name`: 1-2 hex digit bank
        // and up to 4 hex digit offset, mapped to a Game Boy CPU address.
        if (left.len <= 2) {
            var tokens = std.mem.tokenizeAny(u8, right, " \t");
            if (tokens.next()) |offset_token| {
                if (tokens.next()) |name| {
                    if (tokens.next() == null and isSymName(name) and offset_token.len <= 4 and isHexDigits(offset_token)) {
                        if (parseHex32(left)) |bank| {
                            if (parseHex32(offset_token)) |offset| {
                                const address: u32 = if (bank == 0) offset else 0x4000 | (offset & 0x3fff);
                                return .{ .address = address, .size = 0, .name = name };
                            }
                        }
                    }
                }
            }
        }
        // `XXXXXXXX: name`
        if (!isSymName(right)) return null;
        const address = parseHex32(left) orelse return null;
        return .{ .address = address, .size = 0, .name = right };
    }
    // `name: value` with a bare hex value (a leading `0x` was handled above).
    if (!isSymName(left)) return null;
    const address = parseHexValue(right) orelse return null;
    return .{ .address = address, .size = 0, .name = left };
}

const testing = std.testing;

fn write32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

fn write16(bytes: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
}

fn write64(bytes: []u8, offset: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[offset..][0..8], value, .little);
}

fn expectInvalidElf(bytes: []const u8) !void {
    try testing.expectError(error.InvalidElf, Symbols.load(testing.allocator, bytes));
}

fn copyInto(source: []const u8, destination: []u8) []u8 {
    @memcpy(destination[0..source.len], source);
    return destination[0..source.len];
}

const elf64_len = 0x2c0;

fn putElf64Symbol(image: []u8, index: usize, name: u32, value: u64, size: u64) void {
    const at = 0x80 + index * 24;
    write32(image, at, name);
    write64(image, at + 8, value);
    write64(image, at + 16, size);
}

/// Builds a little-endian ELF64 with a string table at 0x40, eight 24-byte
/// symbols at 0x80 and three 64-byte section headers at 0x200 (file ends at
/// 0x2c0). Symbols: null; main (0x08000000, size 0x40); loop (0x08000040,
/// size 0); helper (0x03001234, size 8); far (value above u32); huge (size
/// above u32); missing name offset; empty name.
fn buildElf64(image: []u8, extended_count: bool, big_endian: bool) []u8 {
    @memset(image, 0);
    @memcpy(image[0..4], "\x7fELF");
    image[4] = 2; // ELFCLASS64
    image[5] = if (big_endian) 2 else 1;
    write64(image, 0x28, 0x200); // e_shoff
    write16(image, 0x3a, 64); // e_shentsize
    write16(image, 0x3c, if (extended_count) 0 else 3); // e_shnum
    const strtab = "\x00main\x00loop\x00helper\x00far\x00huge\x00";
    @memcpy(image[0x40..][0..strtab.len], strtab);
    // Section 0: null, but sh_size carries the real count under extended
    // section numbering (e_shnum == 0).
    write64(image, 0x200 + 32, 3);
    // Section 1: .strtab
    write32(image, 0x200 + 64 + 4, 3);
    write64(image, 0x200 + 64 + 24, 0x40);
    write64(image, 0x200 + 64 + 32, strtab.len);
    // Section 2: .symtab linked to section 1
    write32(image, 0x200 + 128 + 4, 2);
    write64(image, 0x200 + 128 + 24, 0x80);
    write64(image, 0x200 + 128 + 32, 8 * 24);
    write32(image, 0x200 + 128 + 40, 1);
    write64(image, 0x200 + 128 + 56, 24);
    putElf64Symbol(image, 1, 1, 0x08000000, 0x40);
    putElf64Symbol(image, 2, 6, 0x08000040, 0);
    putElf64Symbol(image, 3, 11, 0x03001234, 8);
    putElf64Symbol(image, 4, 18, 0x1_0000_0000, 4);
    putElf64Symbol(image, 5, 22, 0x08000200, 0x1_0000_0000);
    putElf64Symbol(image, 6, 0xffff, 0x08000300, 4);
    putElf64Symbol(image, 7, 5, 0x08000400, 4);
    return image[0..elf64_len];
}

/// Builds the same little-endian ELF32 fixture as the original reader test:
/// string table at 0x40, symbol table at 0x80, three 40-byte section headers
/// at 0x100 (file ends at 0x178). Symbols: null, main (0x08000000, size 4),
/// loop (0x08000010, size 0).
fn buildElf32(image: []u8) []u8 {
    @memset(image, 0);
    @memcpy(image[0..4], "\x7fELF");
    image[4] = 1; // ELFCLASS32
    image[5] = 1; // little endian
    write32(image, 0x20, 0x100); // e_shoff
    write16(image, 0x2e, 40); // e_shentsize
    write16(image, 0x30, 3); // e_shnum: null, strtab, symtab
    const strtab = "\x00main\x00loop\x00";
    @memcpy(image[0x40..][0..strtab.len], strtab);
    // Section 1: .strtab
    write32(image, 0x100 + 40 + 4, 3);
    write32(image, 0x100 + 40 + 16, 0x40);
    write32(image, 0x100 + 40 + 20, strtab.len);
    // Section 2: .symtab linked to section 1
    write32(image, 0x100 + 80 + 4, 2);
    write32(image, 0x100 + 80 + 16, 0x80);
    write32(image, 0x100 + 80 + 20, 48);
    write32(image, 0x100 + 80 + 24, 1);
    write32(image, 0x100 + 80 + 36, 16);
    // Symbols: null, main (0x08000000 size 4), loop (0x08000010 size 0)
    write32(image, 0x80 + 16, 1);
    write32(image, 0x80 + 20, 0x08000000);
    write32(image, 0x80 + 24, 4);
    write32(image, 0x80 + 32, 6);
    write32(image, 0x80 + 36, 0x08000010);
    return image[0..0x178];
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

test "ELF64 symbol reader finds names and value ranges" {
    var image: [elf64_len]u8 = undefined;
    const elf = buildElf64(&image, false, false);
    var symbols = try Symbols.load(testing.allocator, elf);
    defer symbols.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), symbols.entries.len);
    // main: 0x08000000..=0x0800003f; loop: exact 0x08000040; helper: 0x03001234..=0x0300123b.
    try testing.expectEqualStrings("main", symbols.nameAt(0x08000000).?);
    try testing.expectEqualStrings("main", symbols.nameAt(0x0800003f).?);
    try testing.expect(symbols.nameAt(0x07ffffff) == null);
    try testing.expectEqualStrings("loop", symbols.nameAt(0x08000040).?);
    try testing.expect(symbols.nameAt(0x08000041) == null);
    try testing.expectEqualStrings("helper", symbols.nameAt(0x03001234).?);
    try testing.expectEqualStrings("helper", symbols.nameAt(0x0300123b).?);
    try testing.expect(symbols.nameAt(0x0300123c) == null);
    const main = symbols.find(0x08000010).?;
    try testing.expectEqual(@as(u32, 0x08000000), main.address);
    try testing.expectEqual(@as(u32, 0x40), main.size);
    try testing.expectEqualStrings("main", main.name);
    const loop = symbols.find(0x08000040).?;
    try testing.expectEqual(@as(u32, 0), loop.size);
    try testing.expectEqualStrings("loop", loop.name);
    try testing.expectEqualStrings("helper", symbols.entries[2].name);
    try testing.expectEqual(@as(u32, 8), symbols.entries[2].size);
    // Values or sizes above u32, missing names and empty names are skipped.
    try testing.expect(symbols.find(0x08000200) == null);
    try testing.expect(symbols.find(0x08000300) == null);
    try testing.expect(symbols.find(0x08000400) == null);
    try testing.expect(symbols.find(0x00000000) == null);
}

test "ELF64 extended section numbering is accepted" {
    var image: [elf64_len]u8 = undefined;
    const elf = buildElf64(&image, true, false);
    var symbols = try Symbols.load(testing.allocator, elf);
    defer symbols.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), symbols.entries.len);
    try testing.expectEqualStrings("helper", symbols.nameAt(0x03001234).?);
}

test "ELF64 truncation at every byte gives error.InvalidElf" {
    var image: [elf64_len]u8 = undefined;
    const elf = buildElf64(&image, false, false);
    for (0..elf.len) |cut| {
        try testing.expectError(error.InvalidElf, Symbols.load(testing.allocator, elf[0..cut]));
    }
}

test "ELF64 malformed headers and section bounds are rejected" {
    var image: [elf64_len]u8 = undefined;
    var buf: [elf64_len]u8 = undefined;
    const good = buildElf64(&image, false, false);

    // Unsupported or truncated identification.
    try expectInvalidElf(good[0..0]);
    try expectInvalidElf(good[0..63]);
    _ = copyInto(good, &buf);
    buf[0] = 'X';
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    buf[4] = 0;
    try expectInvalidElf(&buf);
    buf[4] = 3;
    try expectInvalidElf(&buf);
    buf[4] = 2;
    buf[5] = 2; // big-endian ELF64
    try expectInvalidElf(&buf);
    buf[5] = 0;
    try expectInvalidElf(&buf);

    // Section table offset, entry size and count.
    _ = copyInto(good, &buf);
    write64(&buf, 0x28, 0); // no section table
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write64(&buf, 0x28, std.math.maxInt(u64));
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write16(&buf, 0x3a, 63); // smaller than Elf64_Shdr
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write16(&buf, 0x3a, 0xffff);
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write16(&buf, 0x3c, 4); // one section header more than fits
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write16(&buf, 0x3c, 0); // extended count, but section 0 says zero
    write64(&buf, 0x200 + 32, 0);
    try expectInvalidElf(&buf);

    // Symtab link and entry size.
    _ = copyInto(good, &buf);
    write32(&buf, 0x200 + 128 + 40, 3); // sh_link out of range
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write64(&buf, 0x200 + 128 + 56, 16); // smaller than Elf64_Sym
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write32(&buf, 0x200 + 128 + 4, 1); // no SHT_SYMTAB at all
    try expectInvalidElf(&buf);

    // Section payload ranges outside the file.
    _ = copyInto(good, &buf);
    write64(&buf, 0x200 + 128 + 24, 0x2b0); // symtab runs past EOF
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write64(&buf, 0x200 + 128 + 24, std.math.maxInt(u64));
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write64(&buf, 0x200 + 64 + 24, 0x2c0); // strtab starts at EOF
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write64(&buf, 0x200 + 64 + 32, std.math.maxInt(u64)); // strtab size
    try expectInvalidElf(&buf);
}

test "ELF32 truncation and malformed headers are rejected" {
    var image: [0x180]u8 = undefined;
    var buf: [0x180]u8 = undefined;
    const good = buildElf32(&image);
    for (0..good.len) |cut| {
        try testing.expectError(error.InvalidElf, Symbols.load(testing.allocator, good[0..cut]));
    }
    try expectInvalidElf(good[0..51]);
    _ = copyInto(good, &buf);
    buf[4] = 2; // class 64 with the 32-bit header fields
    try expectInvalidElf(&buf);
    buf[4] = 3;
    try expectInvalidElf(&buf);
    buf[4] = 1;
    buf[5] = 2; // big-endian ELF32
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    buf[0] = 0;
    try expectInvalidElf(&buf);

    _ = copyInto(good, &buf);
    write32(&buf, 0x20, 0); // no section table
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write32(&buf, 0x20, 0x170); // section table runs past EOF
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write16(&buf, 0x2e, 39); // smaller than Elf32_Shdr
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write16(&buf, 0x30, 4);
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write16(&buf, 0x30, 0); // extended count, but section 0 says zero
    write32(&buf, 0x100 + 20, 0);
    try expectInvalidElf(&buf);

    _ = copyInto(good, &buf);
    write32(&buf, 0x100 + 80 + 24, 3); // sh_link out of range
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write32(&buf, 0x100 + 80 + 36, 8); // smaller than Elf32_Sym
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write32(&buf, 0x100 + 80 + 16, 0xffff_fff0); // symtab runs past EOF
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write32(&buf, 0x100 + 40 + 20, 0xffff_ffff); // strtab runs past EOF
    try expectInvalidElf(&buf);
    _ = copyInto(good, &buf);
    write32(&buf, 0x100 + 80 + 4, 1); // no SHT_SYMTAB
    try expectInvalidElf(&buf);
}

const sym_text =
    \\; address-first assembler-style symbol map
    \\# hash comments are ignored too
    \\
    \\00000000: zero
    \\08000000 main
    \\08000004: helper
    \\08000010 loop ; trailing comment
    \\08000014 data # trailing hash
    \\counter = 0x03001234
    \\palette = 0x05000000 ; trailing
    \\title: 0x08000100
    \\title_bare: 08000200
    \\00:0150 Start
    \\01:4000 Banked
    \\[labels]
    \\80000030 .dbl:0010
    \\08000050 dup
    \\08000050 dup
    \\08000060 alias
    \\08000064 alias
    \\not a symbol line
    \\FFFFFFFFFFFFFFFF .thumb
    \\= 0x08000000
    \\08000070
    \\08000080 too many tokens here
    \\;
    \\08000090:
    \\
;

test "text symbol map parses supported forms, comments and duplicate entries" {
    var symbols = try Symbols.loadSym(testing.allocator, sym_text);
    defer symbols.deinit(testing.allocator);
    const expected = [_]struct { address: u32, name: []const u8 }{
        .{ .address = 0x00000000, .name = "zero" },
        .{ .address = 0x08000000, .name = "main" },
        .{ .address = 0x08000004, .name = "helper" },
        .{ .address = 0x08000010, .name = "loop" },
        .{ .address = 0x08000014, .name = "data" },
        .{ .address = 0x03001234, .name = "counter" },
        .{ .address = 0x05000000, .name = "palette" },
        .{ .address = 0x08000100, .name = "title" },
        .{ .address = 0x08000200, .name = "title_bare" },
        .{ .address = 0x00000150, .name = "Start" },
        .{ .address = 0x00004000, .name = "Banked" },
        .{ .address = 0x80000030, .name = ".dbl:0010" },
        .{ .address = 0x08000050, .name = "dup" },
        .{ .address = 0x08000050, .name = "dup" },
        .{ .address = 0x08000060, .name = "alias" },
        .{ .address = 0x08000064, .name = "alias" },
    };
    try testing.expectEqual(expected.len, symbols.entries.len);
    for (expected, symbols.entries) |want, got| {
        try testing.expectEqual(want.address, got.address);
        try testing.expectEqualStrings(want.name, got.name);
        try testing.expectEqual(@as(u32, 0), got.size);
    }
    // `.sym` entries have size zero: they match their exact address only.
    try testing.expectEqualStrings("main", symbols.nameAt(0x08000000).?);
    try testing.expect(symbols.nameAt(0x08000001) == null);
    try testing.expect(symbols.nameAt(0x08000005) == null);
    try testing.expectEqualStrings("helper", symbols.nameAt(0x08000004).?);
    // Duplicate addresses and names are kept in file order; find returns the first.
    const dup = symbols.find(0x08000050).?;
    try testing.expectEqual(@as(u32, 0x08000050), dup.address);
    try testing.expectEqualStrings("dup", dup.name);
    try testing.expectEqualStrings("alias", symbols.nameAt(0x08000060).?);
    try testing.expectEqualStrings("alias", symbols.nameAt(0x08000064).?);
    // Skipped lines contribute nothing.
    try testing.expect(symbols.find(0x08000070) == null);
    try testing.expect(symbols.find(0x08000080) == null);
    try testing.expect(symbols.find(0x08000090) == null);
    try testing.expect(symbols.find(0xffffffff) == null);
}

test "text symbol reader skips invalid lines and rejects maps without symbols" {
    try testing.expectError(error.NoSymbols, Symbols.loadSym(testing.allocator, ""));
    try testing.expectError(error.NoSymbols, Symbols.loadSym(testing.allocator, " \t\n\r\n"));
    try testing.expectError(error.NoSymbols, Symbols.loadSym(testing.allocator, "; comment only\n# another\n[labels]\n"));
    try testing.expectError(error.NoSymbols, Symbols.loadSym(testing.allocator, "not a symbol\nFFFFFFFFFFFFFFFF .thumb\n= 0x08000000\n"));
    var symbols = try Symbols.loadSym(testing.allocator, "garbage\n08000000 main\nnonsense = nope\n00000000: 0x12 main\n");
    defer symbols.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), symbols.entries.len);
    try testing.expectEqualStrings("main", symbols.nameAt(0x08000000).?);
}

test "text symbol maps accept CRLF line endings and 0X prefixes" {
    var symbols = try Symbols.loadSym(testing.allocator, "08000000 main\r\nlabel = 0X03001234\r\nlabel2: 0X05000000\r\n");
    defer symbols.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), symbols.entries.len);
    try testing.expectEqualStrings("main", symbols.nameAt(0x08000000).?);
    try testing.expectEqualStrings("label", symbols.nameAt(0x03001234).?);
    try testing.expectEqualStrings("label2", symbols.nameAt(0x05000000).?);
}

test "text symbol names are owned copies" {
    const text = try testing.allocator.dupe(u8, "08000000 main\ncounter = 0x03001234\nloop: 0x08000010");
    defer testing.allocator.free(text);
    var symbols = try Symbols.loadSym(testing.allocator, text);
    defer symbols.deinit(testing.allocator);
    @memset(text, 'x');
    try testing.expectEqualStrings("main", symbols.nameAt(0x08000000).?);
    try testing.expectEqualStrings("counter", symbols.nameAt(0x03001234).?);
    try testing.expectEqualStrings("loop", symbols.nameAt(0x08000010).?);
}

test "loadAny auto-detects ELF and text symbol maps" {
    var image64: [elf64_len]u8 = undefined;
    const elf64 = buildElf64(&image64, false, false);
    var a = try Symbols.loadAny(testing.allocator, elf64);
    defer a.deinit(testing.allocator);
    try testing.expectEqualStrings("main", a.nameAt(0x08000000).?);

    var image32: [0x180]u8 = undefined;
    const elf32 = buildElf32(&image32);
    var b = try Symbols.loadAny(testing.allocator, elf32);
    defer b.deinit(testing.allocator);
    try testing.expectEqualStrings("main", b.nameAt(0x08000000).?);
    try testing.expectEqualStrings("loop", b.nameAt(0x08000010).?);

    var c = try Symbols.loadAny(testing.allocator, "08000000 main\ncounter = 0x03001234\n");
    defer c.deinit(testing.allocator);
    try testing.expectEqualStrings("main", c.nameAt(0x08000000).?);
    try testing.expectEqualStrings("counter", c.nameAt(0x03001234).?);

    // ELF magic never falls back to text parsing.
    try testing.expectError(error.InvalidElf, Symbols.loadAny(testing.allocator, "\x7fELF garbage"));
    try testing.expectError(error.NoSymbols, Symbols.loadAny(testing.allocator, "not an elf or map"));
}
