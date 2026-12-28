// SPDX-License-Identifier: MPL-2.0
//! GBA and Game Boy cheat file ecosystem: `.cheats` text, libretro `.cht`, and
//! EZ Flash CHT. Files parse into a bounded named `Library` with toggleable
//! sets; `loadInto` merges all enabled sets into one `Cheats` for the single-set
//! CLI path. `.cheats` and libretro text auto-detect GB Game Genie, GameShark,
//! CodeBreaker and VBA line shapes plus GBA formats. EZ Flash section names are
//! converted from GBK/CP936 to UTF-8. Native GBA PC-hit codes (CodeBreaker type
//! 1, GameShark 0xF, PARv3 0xC4) and the `!hook` directive / libretro
//! `cheatN_hook` key install the host step-hook PC; distinct hooks across sets
//! merge into up to eight ranges, while a conflicting hook inside one set fails
//! with `error.MultipleHooks`.
const std = @import("std");
const cheats = @import("cheats.zig");
const crypto = @import("crypto.zig");
const Core = @import("../../core.zig").Core;

/// Decoded cheat set type, re-exported for callers that only import files.
pub const Cheats = cheats;
/// Cheat line syntax accepted in `.cheats` and libretro files.
pub const Format = cheats.Format;

/// Maximum named sets accepted from one file (the libretro `.cht` cap).
pub const max_sets = 1000;

/// File grammar selected by `detectKind`.
pub const Kind = enum { text, libretro, ezflash };

/// One named, independently toggleable cheat set.
pub const Set = struct {
    /// Owned when non-empty; unnamed sets use a static empty slice.
    name: []const u8 = "",
    enabled: bool = true,
    cheats: Cheats = .{},
};

/// Counts for one parsed file or `loadInto` call. `codes` counts operations in
/// enabled sets; `total_codes` counts every parsed operation.
pub const Info = struct {
    kind: Kind = .text,
    sets: usize = 0,
    enabled_sets: usize = 0,
    codes: usize = 0,
    total_codes: usize = 0,
};

/// Bounded set of named, independently toggleable cheat sets. Each owns a decoded
/// `Cheats` snapshot with cipher/state inherited from earlier sets, so toggling a
/// set never changes decoding.
pub const Library = struct {
    allocator: std.mem.Allocator = std.heap.page_allocator,
    kind: Kind = .text,
    sets: []Set = &.{},

    /// Creates an empty library borrowing `allocator`; `deinit` releases it.
    pub fn init(allocator: std.mem.Allocator) Library {
        return .{ .allocator = allocator };
    }

    /// Frees every set name and the set array; the library becomes empty.
    pub fn deinit(self: *Library) void {
        for (self.sets) |*set| self.allocator.free(set.name);
        self.allocator.free(self.sets);
        self.sets = &.{};
    }

    /// Parses `text`, replacing the library only if the whole file parses.
    pub fn load(self: *Library, text: []const u8) !Info {
        const next = try parse(self.allocator, text);
        self.deinit();
        self.* = next;
        return self.info();
    }

    /// Returns set and operation counts across enabled and disabled sets.
    pub fn info(self: *const Library) Info {
        var out: Info = .{ .kind = self.kind, .sets = self.sets.len };
        for (self.sets) |*set| {
            out.total_codes += set.cheats.count;
            if (set.enabled) {
                out.enabled_sets += 1;
                out.codes += set.cheats.count;
            }
        }
        return out;
    }

    /// Index of the first set named `name`, or null when absent.
    pub fn find(self: *const Library, name: []const u8) ?usize {
        for (self.sets, 0..) |*set, i| {
            if (std.mem.eql(u8, set.name, name)) return i;
        }
        return null;
    }

    /// Toggles one set by index; returns `error.IndexOutOfBounds` past the end.
    pub fn setEnabled(self: *Library, index: usize, enabled: bool) !void {
        if (index >= self.sets.len) return error.IndexOutOfBounds;
        self.sets[index].enabled = enabled;
    }

    /// Enables/disables every set named `name`; returns match count (0 = not found).
    pub fn setEnabledByName(self: *Library, name: []const u8, enabled: bool) usize {
        var matched: usize = 0;
        for (self.sets) |*set| {
            if (std.mem.eql(u8, set.name, name)) {
                set.enabled = enabled;
                matched += 1;
            }
        }
        return matched;
    }

    /// Enables or disables every set at once.
    pub fn enableAll(self: *Library, enabled: bool) void {
        for (self.sets) |*set| set.enabled = enabled;
    }

    /// Applies every enabled set in file order; disabled sets are skipped.
    pub fn apply(self: *const Library, core: *Core) void {
        for (self.sets) |*set| {
            if (set.enabled) set.cheats.apply(core);
        }
    }

    /// Applies static ROM patches from every enabled set to a caller-owned ROM before `Core.init`.
    /// This method has no target-platform information and applies every enabled
    /// set's patches to any ROM; callers targeting a known platform should use
    /// `patchRomFor` so a foreign-platform set leaves the image untouched.
    pub fn patchRom(self: *const Library, rom: []u8) void {
        for (self.sets) |*set| {
            if (set.enabled) set.cheats.patchRom(rom);
        }
    }

    /// Applies static ROM patches from every enabled set whose platform matches
    /// `gb` (`true` = Game Boy family, `false` = GBA) to a caller-owned ROM.
    /// Sets from the other platform are skipped, so their patches cannot
    /// rewrite a foreign ROM image.
    pub fn patchRomFor(self: *const Library, rom: []u8, gb: bool) void {
        for (self.sets) |*set| {
            if (set.enabled and set.cheats.gb == gb) set.cheats.patchRom(rom);
        }
    }

    /// Merges all enabled decoded sets into `out` atomically. On overflow or platform
    /// mismatch, `out` keeps its previous contents.
    pub fn toCheats(self: *const Library, out: *Cheats) !void {
        var merged: Cheats = .{};
        for (self.sets) |*set| {
            if (set.enabled) try merged.appendSet(&set.cheats);
        }
        out.* = merged;
    }
};

/// Auto-detects the file kind and parses it into an owned `Library`.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) !Library {
    var lib = Library.init(allocator);
    errdefer lib.deinit();
    // Tolerate a UTF-8 byte-order mark at the start of either text format.
    const body = if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) text[3..] else text;
    lib.kind = detectKind(body);
    var list: std.ArrayList(Set) = .empty;
    errdefer freeSetList(allocator, &list);
    switch (lib.kind) {
        .text => try parseTextFile(allocator, &list, body),
        .libretro => try parseLibretroFile(allocator, &list, body),
        .ezflash => try parseEzFlashFile(allocator, &list, body),
    }
    lib.sets = try list.toOwnedSlice(allocator);
    return lib;
}

/// Loads every enabled set from `text` into one `Cheats`, replacing `out` only
/// after the whole file parses and fits. Uses the page allocator; call
/// `loadIntoAlloc` when a specific allocator (for example testing) is wanted.
pub fn loadInto(out: *Cheats, text: []const u8) !Info {
    return loadIntoAlloc(std.heap.page_allocator, out, text);
}

/// Allocator-taking form of `loadInto`.
pub fn loadIntoAlloc(allocator: std.mem.Allocator, out: *Cheats, text: []const u8) !Info {
    var lib = try parse(allocator, text);
    defer lib.deinit();
    try lib.toCheats(out);
    return lib.info();
}

fn freeSetList(allocator: std.mem.Allocator, list: *std.ArrayList(Set)) void {
    for (list.items) |*set| allocator.free(set.name);
    list.deinit(allocator);
}

fn detectKind(text: []const u8) Kind {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        if (line[0] == '[') return .ezflash;
        if (std.mem.startsWith(u8, line, "cheats") and (line.len == 6 or line[6] == ' ' or line[6] == '\t' or line[6] == '=')) return .libretro;
        if (std.mem.startsWith(u8, line, "cheat") and line.len > 5 and (line[5] == '_' or std.ascii.isDigit(line[5]))) return .libretro;
        return .text;
    }
    return .text;
}

/// Copies the cipher keys, CodeBreaker state and auto-detected format. The
/// platform flag is deliberately not inherited: a set only becomes GB after
/// one of its own lines selected a GB format, so a GBA set that follows a GB
/// set is not misclassified as GB.
fn copyCipherState(destination: *Cheats, source: *const Cheats) void {
    destination.gameshark_key = source.gameshark_key;
    destination.action_replay_key = source.action_replay_key;
    destination.codebreaker_cipher = source.codebreaker_cipher;
    destination.auto_format = source.auto_format;
}

fn addNamedSet(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Set),
    name: []const u8,
    enabled: bool,
    inherited: ?*const Cheats,
    explicit: ?Format,
) !*Set {
    if (list.items.len >= max_sets) return error.TooManySets;
    var set: Set = .{ .enabled = enabled };
    if (inherited) |source| copyCipherState(&set.cheats, source);
    if (explicit) |format| {
        // A format directive selects how following lines decode. A master
        // code in an earlier set may already have reseeded the inherited
        // device key, so only the format lock changes here.
        set.cheats.auto_format = format;
    }
    if (name.len != 0) set.name = try allocator.dupe(u8, name);
    errdefer allocator.free(set.name);
    try list.append(allocator, set);
    return &list.items[list.items.len - 1];
}

const HookSpec = struct { start: u32, end: ?u32 };

fn parseHookRange(raw: []const u8) !HookSpec {
    if (std.mem.indexOfScalar(u8, raw, '-')) |dash| {
        const start = std.fmt.parseInt(u32, std.mem.trim(u8, raw[0..dash], " \t"), 16) catch return error.InvalidConfigValue;
        const end = std.fmt.parseInt(u32, std.mem.trim(u8, raw[dash + 1 ..], " \t"), 16) catch return error.InvalidConfigValue;
        if (end < start) return error.InvalidConfigValue;
        return .{ .start = start, .end = end };
    }
    return .{ .start = std.fmt.parseInt(u32, raw, 16) catch return error.InvalidConfigValue, .end = null };
}

fn parseTextFile(allocator: std.mem.Allocator, list: *std.ArrayList(Set), text: []const u8) !void {
    var tokens = std.mem.tokenizeAny(u8, text, "\r\n");
    var format_override: ?Format = null;
    var pending_hook: ?HookSpec = null;
    var disable_next_set = false;
    var current_set: ?*Set = null;
    while (tokens.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        if (line[0] == '#') {
            const name = std.mem.trim(u8, line[1..], " \t");
            const inherited: ?*const Cheats = if (current_set) |c| &c.cheats else null;
            current_set = try addNamedSet(allocator, list, name, !disable_next_set, inherited, format_override);
            if (pending_hook) |hook| try current_set.?.cheats.setHookRange(hook.start, hook.end);
            pending_hook = null;
            disable_next_set = false;
            continue;
        }
        if (line[0] == '!') {
            const directive = std.mem.trim(u8, line[1..], " \t");
            if (std.ascii.eqlIgnoreCase(directive, "disabled")) {
                disable_next_set = true;
            } else if (std.mem.startsWith(u8, directive, "hook ")) {
                const raw_pc = std.mem.trim(u8, directive[5..], " \t");
                const hook = try parseHookRange(raw_pc);
                if (current_set) |set| {
                    try set.cheats.setHookRange(hook.start, hook.end);
                } else pending_hook = hook;
            } else if (std.ascii.eqlIgnoreCase(directive, "reset")) {
                format_override = null;
            } else if (std.ascii.eqlIgnoreCase(directive, "GSAv1")) {
                format_override = .gameshark;
            } else if (std.ascii.eqlIgnoreCase(directive, "GSAv1 raw")) {
                format_override = .gameshark_raw;
            } else if (std.ascii.eqlIgnoreCase(directive, "PARv3")) {
                format_override = .action_replay;
            } else if (std.ascii.eqlIgnoreCase(directive, "PARv3 raw")) {
                format_override = .action_replay_raw;
            } else {
                return error.UnsupportedDirective;
            }
            continue;
        }
        if (current_set == null) {
            current_set = try addNamedSet(allocator, list, "", !disable_next_set, null, format_override);
            disable_next_set = false;
            if (pending_hook) |hook| try current_set.?.cheats.setHookRange(hook.start, hook.end);
            pending_hook = null;
        }
        try current_set.?.cheats.addAuto(line);
    }
    for (list.items) |*set| {
        if (!set.cheats.complete()) return error.IncompleteCode;
    }
}

/// libretro `.cht`: `cheats = N` declares N unnamed sets; `cheatN_desc`,
/// `cheatN_code` (+-joined) and `cheatN_enable` configure them. Code lines are
/// added as they appear and cipher state is copied to all later sets. Missing
/// enables default to true.
fn parseLibretroFile(allocator: std.mem.Allocator, list: *std.ArrayList(Set), text: []const u8) !void {
    var tokens = std.mem.tokenizeAny(u8, text, "\r\n");
    var have_header = false;
    while (tokens.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "cheats")) {
            if (line.len > 6 and line[6] != ' ' and line[6] != '\t' and line[6] != '=') return error.MalformedLibretro;
            if (have_header) return error.MalformedLibretro;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.MalformedLibretro;
            if (std.mem.trim(u8, line[6..eq], " \t").len != 0) return error.MalformedLibretro;
            const count_text = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (count_text.len == 0) return error.MalformedLibretro;
            const set_count = std.fmt.parseInt(usize, count_text, 10) catch return error.MalformedLibretro;
            if (set_count > max_sets) return error.TooManySets;
            for (0..set_count) |_| _ = try addNamedSet(allocator, list, "", true, null, null);
            have_header = true;
            continue;
        }
        if (!std.mem.startsWith(u8, line, "cheat") or line.len < 7) return error.MalformedLibretro;
        if (!have_header) return error.MissingLibretroHeader;
        const sub = line[5..];
        const open = std.mem.indexOfScalar(u8, sub, '_') orelse return error.MalformedLibretro;
        if (open == 0) return error.MalformedLibretro;
        const index = std.fmt.parseInt(usize, sub[0..open], 10) catch return error.MalformedLibretro;
        if (index >= list.items.len) return error.MalformedLibretro;
        const rest = sub[open + 1 ..];
        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return error.MalformedLibretro;
        const key = std.mem.trim(u8, rest[0..eq], " \t");
        const value = std.mem.trim(u8, rest[eq + 1 ..], " \t");
        const set = &list.items[index];
        if (std.mem.eql(u8, key, "desc")) {
            const description = try decodeQuoted(allocator, value);
            if (set.name.len != 0) allocator.free(set.name);
            set.name = description;
        } else if (std.mem.eql(u8, key, "enable")) {
            set.enabled = try parseBool(value);
        } else if (std.mem.eql(u8, key, "hook")) {
            const hook = try parseHookRange(value);
            try set.cheats.setHookRange(hook.start, hook.end);
        } else if (std.mem.eql(u8, key, "code")) {
            const code = try decodeQuoted(allocator, value);
            defer if (code.len != 0) allocator.free(code);
            var parts = std.mem.splitScalar(u8, code, '+');
            while (parts.next()) |part| {
                const code_line = std.mem.trim(u8, part, " \t");
                if (code_line.len == 0) return error.InvalidCode;
                try set.cheats.addAuto(code_line);
            }
            for (list.items[index + 1 ..]) |*later| copyCipherState(&later.cheats, &set.cheats);
        } else {
            return error.UnsupportedLibretroKey;
        }
    }
    if (!have_header) return error.MissingLibretroHeader;
    for (list.items) |*set| {
        if (!set.cheats.complete()) return error.IncompleteCode;
    }
}

/// Decodes a libretro value: either a single- or double-quoted string with
/// backslash escapes or an unquoted token. Returns an owned slice (or a static
/// empty slice for an empty quoted string).
fn decodeQuoted(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0) return error.MalformedLibretro;
    if (s[0] != '"' and s[0] != '\'') return allocator.dupe(u8, s);
    const quote = s[0];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 1;
    var closed = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == quote) {
            closed = true;
            i += 1;
            break;
        }
        if (c == '\\') {
            i += 1;
            if (i >= s.len) return error.InvalidQuote;
            try out.append(allocator, switch (s[i]) {
                'n' => '\n',
                'r' => '\r',
                '\\' => '\\',
                '\'' => '\'',
                '"' => '"',
                else => return error.InvalidQuote,
            });
            continue;
        }
        try out.append(allocator, c);
    }
    if (!closed) return error.InvalidQuote;
    if (std.mem.trim(u8, s[i..], " \t").len != 0) return error.MalformedLibretro;
    if (out.items.len == 0) {
        out.deinit(allocator);
        return "";
    }
    return out.toOwnedSlice(allocator);
}

fn parseBool(raw: []const u8) !bool {
    const v = std.mem.trim(u8, raw, " \t");
    if (std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1")) return true;
    if (std.ascii.eqlIgnoreCase(v, "false") or std.mem.eql(u8, v, "0")) return false;
    return error.MalformedLibretro;
}

// Two little-endian code points per GBK/CP936 double-byte code, indexed by lead
// byte 0x81..0xFE and trail byte 0x40..0xFE (0x7F excluded).
const gbk_codepage = @embedFile("gbk_table.bin");

/// Converts an EZ Flash CHT name from GBK/CP936 to UTF-8. Invalid or
/// truncated double-byte sequences become U+FFFD. ASCII passes unchanged.
fn gbkToUtf8(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        const lead = input[i];
        if (lead < 0x80) {
            try out.append(allocator, lead);
            i += 1;
            continue;
        }
        var code_point: u16 = 0;
        if (lead >= 0x81 and lead <= 0xfe and i + 1 < input.len) {
            const trail = input[i + 1];
            if (trail >= 0x40 and trail <= 0xfe and trail != 0x7f) {
                const col: usize = trail - (if (trail < 0x7f) @as(u8, 0x40) else 0x41);
                const idx = ((@as(usize, lead - 0x81) * 190) + col) * 2;
                code_point = std.mem.readInt(u16, gbk_codepage[idx..][0..2], .little);
                if (code_point != 0) {
                    i += 2;
                    if (code_point < 0x800) {
                        try out.append(allocator, 0xc0 | @as(u8, @intCast(code_point >> 6)));
                        try out.append(allocator, 0x80 | @as(u8, @intCast(code_point & 0x3f)));
                    } else {
                        try out.append(allocator, 0xe0 | @as(u8, @intCast(code_point >> 12)));
                        try out.append(allocator, 0x80 | @as(u8, @intCast((code_point >> 6) & 0x3f)));
                        try out.append(allocator, 0x80 | @as(u8, @intCast(code_point & 0x3f)));
                    }
                    continue;
                }
            }
        }
        try out.appendSlice(allocator, "\xef\xbf\xbd");
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// EZ Flash CHT: `[name]` sections, then `ON=addr,byte,...;...` or `OFF=...`.
/// Addresses < 0x40000 map to EWRAM, others to IWRAM. `ON` starts enabled;
/// other prefixes become `section: prefix`, starting disabled. `[GameInfo]` ends the list.
fn parseEzFlashFile(allocator: std.mem.Allocator, list: *std.ArrayList(Set), text: []const u8) !void {
    var tokens = std.mem.tokenizeAny(u8, text, "\r\n");
    var section_buf: std.ArrayList(u8) = .empty;
    defer section_buf.deinit(allocator);
    var section: []const u8 = "";
    while (tokens.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse return error.MalformedEzFlash;
            const name = std.mem.trim(u8, line[1..end], " \t");
            if (std.mem.eql(u8, name, "GameInfo")) break;
            const utf8 = try gbkToUtf8(allocator, name);
            defer allocator.free(utf8);
            section_buf.clearRetainingCapacity();
            try section_buf.appendSlice(allocator, utf8);
            section = section_buf.items;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const prefix = std.mem.trim(u8, line[0..eq], " \t");
        const is_on = std.mem.eql(u8, prefix, "ON");
        var owned_name: ?[]u8 = null;
        const set_name: []const u8 = if (is_on)
            section
        else if (section.len == 0)
            prefix
        else blk: {
            owned_name = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ section, prefix });
            break :blk owned_name.?;
        };
        defer if (owned_name) |name| allocator.free(name);
        const inherited: ?*const Cheats = if (list.items.len != 0) &list.items[list.items.len - 1].cheats else null;
        const set = try addNamedSet(allocator, list, set_name, is_on, inherited, null);
        var write_address: ?u32 = null;
        var accumulator: u32 = 0;
        var digits: u8 = 0;
        for (line[eq + 1 ..]) |c| {
            switch (c) {
                ',' => {
                    if (write_address) |address| {
                        if (accumulator > 0xff) return error.InvalidValue;
                        try addEzFlashCode(set, address, @intCast(accumulator));
                        // Continuation bytes advance past the first field's
                        // address; keep every byte inside the mapped window
                        // instead of wrapping into a RAM mirror.
                        const next = address + 1;
                        if (!inEzFlashWindow(next)) return error.InvalidValue;
                        write_address = next;
                    } else write_address = try mapEzFlashAddress(accumulator);
                    accumulator = 0;
                    digits = 0;
                },
                ';' => {
                    if (write_address) |address| {
                        if (accumulator > 0xff) return error.InvalidValue;
                        try addEzFlashCode(set, address, @intCast(accumulator));
                        write_address = null;
                    }
                    accumulator = 0;
                    digits = 0;
                },
                '0'...'9', 'a'...'f', 'A'...'F' => {
                    // Fields are at most eight hex digits; reject overflow
                    // instead of silently truncating a longer address.
                    if (digits == 8) return error.InvalidValue;
                    const nibble: u32 = if (c <= '9') c - '0' else if (c <= 'F') c - 'A' + 10 else c - 'a' + 10;
                    accumulator = (accumulator << 4) | nibble;
                    digits += 1;
                },
                else => return error.InvalidCode,
            }
        }
        if (write_address) |address| {
            if (accumulator > 0xff) return error.InvalidValue;
            try addEzFlashCode(set, address, @intCast(accumulator));
        }
    }
    for (list.items) |*set| {
        if (!set.cheats.complete()) return error.IncompleteCode;
    }
}

/// Maps an EZ Flash CHT address to GBA memory: below 0x40000 is EWRAM, the rest
/// starts at IWRAM (0x03000000). Addresses that would land outside the 256 KiB
/// EWRAM or 32 KiB IWRAM window fail with `error.InvalidValue` rather than
/// overflowing or wrapping into another region.
fn mapEzFlashAddress(address: u32) !u32 {
    if (address < 0x40000) return address + 0x02000000;
    if (address - 0x40000 >= 0x8000) return error.InvalidValue;
    return 0x03000000 + (address - 0x40000);
}

/// True when `address` is inside the EWRAM or IWRAM windows exposed by the EZ
/// Flash CHT address mapping.
fn inEzFlashWindow(address: u32) bool {
    return (address >= 0x02000000 and address < 0x02040000) or
        (address >= 0x03000000 and address < 0x03008000);
}

/// Appends one EZ Flash byte as a VBA `AAAAAAAA:VV` line to `set`.
fn addEzFlashCode(set: *Set, address: u32, value: u8) !void {
    const digits = "0123456789ABCDEF";
    var buf: [11]u8 = undefined;
    for (0..8) |i| {
        const shift: u5 = @intCast((7 - i) * 4);
        buf[i] = digits[@intCast((address >> shift) & 0xf)];
    }
    buf[8] = ':';
    buf[9] = digits[value >> 4];
    buf[10] = digits[value & 0xf];
    try set.cheats.addAuto(&buf);
}

test "text .cheats sets, directives, disabled, VBA and raw" {
    const text =
        "!GSAv1 raw\n" ++
        "# Infinite money\n" ++
        "22000000 12345678\n" ++
        "\n" ++
        "!disabled\n" ++
        "# Off\n" ++
        "22000004 aabbccdd\n" ++
        "!PARv3 raw\n" ++
        "# PAR write\n" ++
        "00300000 00000078\n" ++
        "!GSAv1 raw\n" ++
        "# VBA and CB\n" ++
        "02000010:CAFE\n" ++
        "02000014:12\n" ++
        "02000018:11223344\n" ++
        "08000002:CAFE\n" ++
        "# CodeBreaker\n" ++
        "82000020 FFFF\n";
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    _ = try lib.load(text);
    try std.testing.expectEqual(Kind.text, lib.kind);
    const info = lib.info();
    try std.testing.expectEqual(@as(usize, 5), info.sets);
    try std.testing.expectEqual(@as(usize, 4), info.enabled_sets);
    try std.testing.expectEqual(@as(usize, 7), info.codes);
    try std.testing.expectEqualStrings("Infinite money", lib.sets[0].name);
    try std.testing.expectEqualStrings("Off", lib.sets[1].name);
    try std.testing.expect(!lib.sets[1].enabled);
    try std.testing.expectEqual(@as(usize, 1), lib.sets[1].cheats.count);
    try std.testing.expectEqual(Format.gameshark_raw, lib.sets[0].cheats.auto_format.?);
    try std.testing.expectEqual(Format.action_replay_raw, lib.sets[2].cheats.auto_format.?);
    try std.testing.expectEqual(Format.gameshark_raw, lib.sets[3].cheats.auto_format.?);
    // A 4-digit CodeBreaker line does not change the inherited 32-bit crypto.
    try std.testing.expectEqual(Format.gameshark_raw, lib.sets[4].cheats.auto_format.?);
    var merged: Cheats = .{};
    try lib.toCheats(&merged);
    try std.testing.expectEqual(@as(usize, 7), merged.count);
    var core = try Core.init(.gba, "test");
    merged.apply(&core);
    const bus = &core.gba.bus;
    try std.testing.expectEqual(@as(u32, 0x12345678), bus.read32(0x02000000));
    try std.testing.expectEqual(@as(u32, 0), bus.read32(0x02000004));
    try std.testing.expectEqual(@as(u8, 0x78), bus.read8(0x03000000));
    try std.testing.expectEqual(@as(u16, 0xCAFE), bus.read16(0x02000010));
    try std.testing.expectEqual(@as(u8, 0x12), bus.read8(0x02000014));
    try std.testing.expectEqual(@as(u32, 0x11223344), bus.read32(0x02000018));
    try std.testing.expectEqual(@as(u16, 0xFFFF), bus.read16(0x02000020));
    var rom: [16]u8 = @splat(0);
    merged.patchRom(&rom);
    try std.testing.expectEqual(@as(u8, 0xFE), rom[2]);
    try std.testing.expectEqual(@as(u8, 0xCA), rom[3]);
}

test "merged cheat sets retain up to eight distinct PC hook ranges" {
    const a = std.testing.allocator;
    var lib = try parse(a, "# A\n!hook C100\n015A34C1\n# B\n!hook C200-C2FF\n015A34C1\n");
    defer lib.deinit();
    var merged: Cheats = .{};
    try lib.toCheats(&merged);
    try std.testing.expectEqual(@as(?u32, 0xC100), merged.hook_pc);
    try std.testing.expectEqual(@as(usize, 1), merged.extra_hook_len);
    try std.testing.expectEqual(@as(u32, 0xC200), merged.extra_hooks[0].start);
    try std.testing.expectEqual(@as(u32, 0xC2FF), merged.extra_hooks[0].end);
}

test "text and libretro hook directives accept exact and inclusive ranges" {
    const a = std.testing.allocator;
    var lib = try parse(a, "# Walk\n!hook C134-C140\n015A34C1\n");
    defer lib.deinit();
    try std.testing.expectEqual(@as(?u32, 0xC134), lib.sets[0].cheats.hook_pc);
    try std.testing.expectEqual(@as(?u32, 0xC140), lib.sets[0].cheats.hook_end);
    var lr = try parse(a, "cheats = 1\ncheat0_desc = \"R\"\ncheat0_code = \"015A34C1\"\ncheat0_hook = C100-C1FF\n");
    defer lr.deinit();
    try std.testing.expectEqual(@as(?u32, 0xC100), lr.sets[0].cheats.hook_pc);
    try std.testing.expectEqual(@as(?u32, 0xC1FF), lr.sets[0].cheats.hook_end);
    try std.testing.expectError(error.InvalidConfigValue, parse(a, "# Bad\n!hook C140-C100\n015A34C1\n"));
}

test "text cheat files accept a host PC hook directive" {
    const a = std.testing.allocator;
    var lib = try parse(a, "# Walk\n!hook C134\n015A34C1\n");
    defer lib.deinit();
    try std.testing.expectEqual(@as(?u32, 0xC134), lib.sets[0].cheats.hook_pc);
    var merged: Cheats = .{};
    try lib.toCheats(&merged);
    try std.testing.expectEqual(@as(?u32, 0xC134), merged.hook_pc);
}

test "GB cheat files auto-detect Game Genie, GameShark, CodeBreaker and VBA lines" {
    const a = std.testing.allocator;
    var lib = try parse(a, "!disabled\n# Off\naa0-01b-000\n# On\n015A34C1\nC123:AF\n00C124-12\n");
    defer lib.deinit();
    try std.testing.expectEqual(Kind.text, lib.kind);
    try std.testing.expectEqual(@as(usize, 2), lib.sets.len);
    try std.testing.expect(!lib.sets[0].enabled and lib.sets[0].cheats.gb);
    try std.testing.expect(lib.sets[1].enabled and lib.sets[1].cheats.gb);
    try std.testing.expectEqual(@as(usize, 3), lib.sets[1].cheats.count);
    var rom: [0x8000]u8 = @splat(0);
    rom[0x0123] = 0xaa;
    lib.patchRom(&rom);
    try std.testing.expectEqual(@as(u8, 0xaa), rom[0x0123]); // disabled Genie set skipped
    var merged: Cheats = .{};
    try lib.toCheats(&merged);
    try std.testing.expect(merged.gb and merged.count == 3);
    var libretro = try parse(a, "cheats = 2\ncheat0_desc = \"Shield\"\ncheat0_code = \"015A34C1\"\ncheat0_enable = true\ncheat1_desc = \"Genie\"\ncheat1_code = \"aa0-01b-000\"\ncheat1_enable = false\n");
    defer libretro.deinit();
    try std.testing.expectEqual(Kind.libretro, libretro.kind);
    try std.testing.expect(libretro.sets[0].cheats.gb and libretro.sets[0].cheats.count == 1);
    try std.testing.expect(libretro.sets[1].cheats.gb and libretro.sets[1].cheats.operations[0].kind == .patch);
}

test "GBA autodetection: encrypted GSA/PAR, raw, VBA and CodeBreaker" {
    var core = try Core.init(.gba, "test");
    const bus = &core.gba.bus;
    var gsa: Cheats = .{};
    try gsa.addAuto("19e3e574 0c5d7b68");
    try std.testing.expectEqual(Format.gameshark, gsa.auto_format.?);
    gsa.apply(&core);
    try std.testing.expectEqual(@as(u32, 0x12345678), bus.read32(0x02000000));
    var par: Cheats = .{};
    try par.addAuto("77ca6aee 30b086cf");
    try std.testing.expectEqual(Format.action_replay, par.auto_format.?);
    par.apply(&core);
    try std.testing.expectEqual(@as(u32, 0xabcdabcd), bus.read32(0x02000004));
    var raw: Cheats = .{};
    try raw.addAuto("22000000 12345678");
    try std.testing.expectEqual(Format.gameshark_raw, raw.auto_format.?);
    var rawpar: Cheats = .{};
    try rawpar.addAuto("00300000 00000078");
    try std.testing.expectEqual(Format.action_replay_raw, rawpar.auto_format.?);
    rawpar.apply(&core);
    try std.testing.expectEqual(@as(u8, 0x78), bus.read8(0x03000000));
    var vba: Cheats = .{};
    try vba.addAuto("02000000:1234");
    try std.testing.expect(vba.auto_format == null);
    vba.apply(&core);
    try std.testing.expectEqual(@as(u16, 0x1234), bus.read16(0x02000000));
    var cb: Cheats = .{};
    try cb.addAuto("82000008 FFFF");
    try std.testing.expect(cb.auto_format == null);
    cb.apply(&core);
    try std.testing.expectEqual(@as(u16, 0xFFFF), bus.read16(0x02000008));
    // The first 32-bit decode locks the cipher for later lines in the set.
    var lock: Cheats = .{};
    try lock.addAuto("22000000 12345678");
    try lock.addAuto("22000004 aabbccdd");
    try std.testing.expectEqual(Format.gameshark_raw, lock.auto_format.?);
    lock.apply(&core);
    try std.testing.expectEqual(@as(u32, 0xaabbccdd), bus.read32(0x02000004));
    try std.testing.expectError(error.InvalidCode, lock.addAuto("02000008 12"));
}

test "libretro .cht parses sets, joins plus codes and skips disabled" {
    const text =
        "cheats = 3\n" ++
        "cheat0_desc = \"Always 99\"\n" ++
        "cheat0_code = \"02000000:0063+02000002:1234\"\n" ++
        "cheat0_enable = true\n" ++
        "cheat1_desc = \"Disabled Code\"\n" ++
        "cheat1_code = \"02000010:1234\"\n" ++
        "cheat1_enable = false\n" ++
        "cheat2_desc = \"PAR Write\"\n" ++
        "cheat2_code = \"00300000 00000078\"\n" ++
        "cheat2_enable = true\n";
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    _ = try lib.load(text);
    try std.testing.expectEqual(Kind.libretro, lib.kind);
    const info = lib.info();
    try std.testing.expectEqual(@as(usize, 3), info.sets);
    try std.testing.expectEqual(@as(usize, 2), info.enabled_sets);
    try std.testing.expectEqual(@as(usize, 3), info.codes);
    try std.testing.expectEqualStrings("Always 99", lib.sets[0].name);
    try std.testing.expectEqualStrings("Disabled Code", lib.sets[1].name);
    try std.testing.expectEqualStrings("PAR Write", lib.sets[2].name);
    try std.testing.expect(!lib.sets[1].enabled);
    try std.testing.expectEqual(Format.action_replay_raw, lib.sets[2].cheats.auto_format.?);
    var merged: Cheats = .{};
    try lib.toCheats(&merged);
    try std.testing.expectEqual(@as(usize, 3), merged.count);
    var core = try Core.init(.gba, "test");
    lib.apply(&core);
    const bus = &core.gba.bus;
    try std.testing.expectEqual(@as(u16, 0x0063), bus.read16(0x02000000));
    try std.testing.expectEqual(@as(u16, 0x1234), bus.read16(0x02000002));
    try std.testing.expectEqual(@as(u16, 0), bus.read16(0x02000010));
    try std.testing.expectEqual(@as(u8, 0x78), bus.read8(0x03000000));
}

test "libretro .cht inherits auto-detected cipher state across sets" {
    const text =
        "cheats = 2\n" ++
        "cheat0_desc = \"Raw GS\"\n" ++
        "cheat0_code = \"22000000 12345678\"\n" ++
        "cheat0_enable = true\n" ++
        "cheat1_desc = \"Inherited\"\n" ++
        "cheat1_code = \"22000004 AABBCCDD\"\n" ++
        "cheat1_enable = true\n";
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    _ = try lib.load(text);
    try std.testing.expectEqual(Format.gameshark_raw, lib.sets[0].cheats.auto_format.?);
    try std.testing.expectEqual(Format.gameshark_raw, lib.sets[1].cheats.auto_format.?);
    var merged: Cheats = .{};
    try lib.toCheats(&merged);
    var core = try Core.init(.gba, "test");
    merged.apply(&core);
    try std.testing.expectEqual(@as(u32, 0x12345678), core.gba.bus.read32(0x02000000));
    try std.testing.expectEqual(@as(u32, 0xaabbccdd), core.gba.bus.read32(0x02000004));
}

test "libretro .cht malformed and unsupported input fails clearly" {
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    try std.testing.expectError(error.MissingLibretroHeader, lib.load("cheat0_desc = \"x\"\ncheat0_code = \"02000000:01\"\ncheat0_enable = true\n"));
    try std.testing.expectError(error.MalformedLibretro, lib.load("cheats = 1\ncheat1_desc = \"x\"\n"));
    try std.testing.expectError(error.UnsupportedLibretroKey, lib.load("cheats = 1\ncheat0_foo = 1\n"));
    try std.testing.expectError(error.InvalidCode, lib.load("cheats = 1\ncheat0_code = \"ZZZZ\"\n"));
    try std.testing.expectError(error.InvalidQuote, lib.load("cheats = 1\ncheat0_desc = \"unterminated\n"));
    try std.testing.expectError(error.MalformedLibretro, lib.load("cheats = 1\ncheat0_enable = maybe\n"));
    try std.testing.expectError(error.TooManySets, lib.load("cheats = 1001\n"));
    try std.testing.expectError(error.MalformedLibretro, lib.load("cheats = nope\n"));
}

test "EZ Flash CHT GBK section names convert to UTF-8 with replacement on invalid bytes" {
    const a = std.testing.allocator;
    // CP936 for 金钱 is BD F0 C7 AE. The second name ends in a truncated lead.
    var lib = try parse(a, "[\xbd\xf0\xc7\xae]\r\nON=000000,01;\r\n[Bad\x81]\r\nON=000001,02;\r\n[GameInfo]\r\n");
    defer lib.deinit();
    try std.testing.expectEqual(Kind.ezflash, lib.kind);
    try std.testing.expectEqualStrings("\xe9\x87\x91\xe9\x92\xb1", lib.sets[0].name);
    try std.testing.expectEqualStrings("Bad\xef\xbf\xbd", lib.sets[1].name);
    try std.testing.expect(lib.sets[0].cheats.count == 1 and lib.sets[1].cheats.count == 1);
}

test "EZ Flash CHT sections, address mapping and GameInfo stop" {
    const text =
        "[Shiny]\n" ++
        "ON=0047D,8,C6,15,48\n" ++
        "[Infinite Health]\n" ++
        "ON=02B62C,64\n" ++
        "[IWRAM]\n" ++
        "ON=40000,AA\n" ++
        "[Off Code]\n" ++
        "OFF=00000,FF\n" ++
        "[GameInfo]\n" ++
        "Name=Test\n" ++
        "[Ignored]\n" ++
        "ON=ZZZZ\n";
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    _ = try lib.load(text);
    try std.testing.expectEqual(Kind.ezflash, lib.kind);
    const info = lib.info();
    try std.testing.expectEqual(@as(usize, 4), info.sets);
    try std.testing.expectEqual(@as(usize, 3), info.enabled_sets);
    try std.testing.expectEqual(@as(usize, 6), info.codes);
    try std.testing.expectEqual(@as(usize, 7), info.total_codes);
    try std.testing.expectEqualStrings("Shiny", lib.sets[0].name);
    try std.testing.expectEqualStrings("Infinite Health", lib.sets[1].name);
    try std.testing.expectEqualStrings("IWRAM", lib.sets[2].name);
    try std.testing.expectEqualStrings("Off Code: OFF", lib.sets[3].name);
    try std.testing.expect(lib.sets[0].enabled and lib.sets[1].enabled and lib.sets[2].enabled);
    try std.testing.expect(!lib.sets[3].enabled);
    var core = try Core.init(.gba, "test");
    lib.apply(&core);
    const bus = &core.gba.bus;
    try std.testing.expectEqual(@as(u8, 0x08), bus.read8(0x0200047D));
    try std.testing.expectEqual(@as(u8, 0xC6), bus.read8(0x0200047E));
    try std.testing.expectEqual(@as(u8, 0x15), bus.read8(0x0200047F));
    try std.testing.expectEqual(@as(u8, 0x48), bus.read8(0x02000480));
    try std.testing.expectEqual(@as(u8, 0x64), bus.read8(0x0202B62C));
    try std.testing.expectEqual(@as(u8, 0xAA), bus.read8(0x03000000));
    try std.testing.expectEqual(@as(u8, 0), bus.read8(0x02000000));
    // Toggling an OFF set on makes its codes active without re-parsing.
    _ = lib.setEnabledByName("Off Code: OFF", true);
    lib.apply(&core);
    try std.testing.expectEqual(@as(u8, 0xFF), bus.read8(0x02000000));
}

test "EZ Flash CHT malformed input fails clearly" {
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    try std.testing.expectError(error.MalformedEzFlash, lib.load("[Bad\nON=1,2\n"));
    try std.testing.expectError(error.InvalidCode, lib.load("[Name]\nON=ZZ,1\n"));
    try std.testing.expectError(error.InvalidValue, lib.load("[Name]\nON=02000000,1FF\n"));
}

test "EZ Flash CHT rejects out-of-range addresses and oversized fields" {
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    // High addresses used to overflow `address + 0x03000000` and panic;
    // addresses beyond the EWRAM/IWRAM windows must be rejected, not wrapped.
    try std.testing.expectError(error.InvalidValue, lib.load("[Name]\nON=FFFFFFFF,00;\n"));
    try std.testing.expectError(error.InvalidValue, lib.load("[Name]\nON=03000000,00;\n"));
    try std.testing.expectError(error.InvalidValue, lib.load("[Name]\nON=48000,00;\n"));
    // Nine or more hex digits no longer truncate silently to a valid address.
    try std.testing.expectError(error.InvalidValue, lib.load("[Name]\nON=000000000,00;\n"));
    // The last IWRAM byte remains valid.
    var ok = try parse(std.testing.allocator, "[Name]\nON=047FFF,00;\n");
    defer ok.deinit();
    try std.testing.expectEqual(@as(usize, 1), ok.sets[0].cheats.count);
    try std.testing.expectEqual(@as(u32, 0x03007FFF), ok.sets[0].cheats.operations[0].address);
}

test "text .cheats malformed and unsupported input fails clearly" {
    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    try std.testing.expectError(error.UnsupportedDirective, lib.load("!Nope\n# x\n02000000 12345678\n"));
    try std.testing.expectError(error.InvalidCode, lib.load("# x\nnonsense\n"));
    try std.testing.expectError(error.IncompleteCode, lib.load("!GSAv1 raw\n# x\n30000003 aabbccdd\n"));
}

test "loadInto merges enabled sets and keeps old Cheats on failure" {
    const text =
        "!GSAv1 raw\n" ++
        "# One\n" ++
        "22000000 12345678\n" ++
        "!disabled\n" ++
        "# Two\n" ++
        "22000004 aabbccdd\n";
    var set: Cheats = .{};
    try set.load(.vba, "02000010:1234");
    try std.testing.expectError(error.InvalidCode, loadIntoAlloc(std.testing.allocator, &set, "# bad\nnonsense\n"));
    try std.testing.expectEqual(@as(usize, 1), set.count);
    const info = try loadIntoAlloc(std.testing.allocator, &set, text);
    try std.testing.expectEqual(Kind.text, info.kind);
    try std.testing.expectEqual(@as(usize, 2), info.sets);
    try std.testing.expectEqual(@as(usize, 1), info.enabled_sets);
    try std.testing.expectEqual(@as(usize, 1), info.codes);
    try std.testing.expectEqual(@as(usize, 1), set.count);
    var core = try Core.init(.gba, "test");
    set.apply(&core);
    try std.testing.expectEqual(@as(u32, 0x12345678), core.gba.bus.read32(0x02000000));
    try std.testing.expectEqual(@as(u32, 0), core.gba.bus.read32(0x02000004));
    // The allocator-free entry point works with the same fixture.
    var plain: Cheats = .{};
    const plain_info = try loadInto(&plain, text);
    try std.testing.expectEqual(@as(usize, 1), plain_info.codes);
    try std.testing.expectEqual(@as(usize, 1), plain.count);
    // A plain VBA code file without # still loads into one Cheats.
    const vba_info = try loadInto(&plain, "02000000:CAFE\n");
    try std.testing.expectEqual(@as(usize, 1), vba_info.sets);
    try std.testing.expectEqual(@as(usize, 1), plain.count);
}

test "GBA VBA format: load, widths, IO, ROM patches and invalid 3-byte values" {
    var core = try Core.init(.gba, "test");
    var set: Cheats = .{};
    try set.load(.vba, "02000000:1234\n03000000:AB\n02000004:11223344\n04000000:1234");
    set.apply(&core);
    const bus = &core.gba.bus;
    try std.testing.expectEqual(@as(u16, 0x1234), bus.read16(0x02000000));
    try std.testing.expectEqual(@as(u8, 0xAB), bus.read8(0x03000000));
    try std.testing.expectEqual(@as(u32, 0x11223344), bus.read32(0x02000004));
    try std.testing.expectEqual(@as(u16, 0x1234), bus.read16(0x04000000));
    // Three-byte VBA values are rejected as well.
    try std.testing.expectError(error.InvalidCode, set.load(.vba, "02000000:112233"));
    var rom: [12]u8 = @splat(0);
    try set.load(.vba, "08000000:CAFE\n08000004:11223344\n0A000008:99");
    set.patchRom(&rom);
    try std.testing.expectEqualSlices(u8, "\xFE\xCA\x00\x00\x44\x33\x22\x11\x99\x00\x00\x00", &rom);
}

test "native PC-hit codes merge across sets and hook-only sets are retained" {
    const a = std.testing.allocator;
    // A hook-only first set must survive merging so its hook still gates the
    // operations in the second set.
    var solo = try parse(a, "!GSAv1 raw\n# Master\nF0000300 00000000\n# Ops\n02000000:12345678\n");
    defer solo.deinit();
    try std.testing.expectEqual(@as(usize, 1), solo.info().codes);
    try std.testing.expectEqual(@as(?u32, 0x08000300), solo.sets[0].cheats.hook_pc);
    var merged: Cheats = .{};
    try solo.toCheats(&merged);
    try std.testing.expectEqual(@as(?u32, 0x08000300), merged.hook_pc);
    try std.testing.expectEqual(@as(usize, 1), merged.count);
    try std.testing.expectEqual(@as(usize, 0), merged.extra_hook_len);

    // Distinct hooks from two sets become a primary hook plus an extra range.
    var two = try parse(a, "# First\n10000100 0000\n82000000 FFFF\n!PARv3 raw\n# Second\nC4000200 00000000\n02000004:87654321\n");
    defer two.deinit();
    try std.testing.expectEqual(@as(usize, 2), two.info().codes);
    try std.testing.expectEqual(@as(usize, 2), two.info().sets);
    var both: Cheats = .{};
    try two.toCheats(&both);
    try std.testing.expectEqual(@as(?u32, 0x08000100), both.hook_pc);
    try std.testing.expectEqual(@as(?u32, null), both.hook_end);
    try std.testing.expectEqual(@as(usize, 1), both.extra_hook_len);
    try std.testing.expectEqual(@as(u32, 0x08000200), both.extra_hooks[0].start);
    try std.testing.expectEqual(@as(u32, 0x08000200), both.extra_hooks[0].end);
    try std.testing.expectEqual(@as(usize, 2), both.count);

    // A host hook range plus a native hook in one set: a disjoint hook is a
    // clear conflict, while a native hook inside the range is accepted.
    try std.testing.expectError(error.MultipleHooks, parse(a, "# Bad\n!hook 08000400\n10000100 0000\n"));
    var covered = try parse(a, "# Fine\n!hook 08000100-08000104\n10000102 0000\n");
    defer covered.deinit();
    var only_one: Cheats = .{};
    try covered.toCheats(&only_one);
    try std.testing.expectEqual(@as(?u32, 0x08000100), only_one.hook_pc);
    try std.testing.expectEqual(@as(?u32, 0x08000104), only_one.hook_end);
}

test "GB and GBA sets keep their own platform in a mixed library" {
    const a = std.testing.allocator;
    var lib = try parse(a, "# GB\n015A34C1\n# GBA\n82000000 FFFF\n");
    defer lib.deinit();
    try std.testing.expect(lib.sets[0].cheats.gb);
    try std.testing.expect(!lib.sets[1].cheats.gb);
    try std.testing.expectEqual(@as(usize, 1), lib.sets[1].cheats.count);
    var gba = try Core.init(.gba, "test");
    lib.apply(&gba);
    try std.testing.expectEqual(@as(u16, 0xffff), gba.gba.bus.read16(0x02000000));
    var gb = try Core.init(.gb, &@as([0x150]u8, @splat(0)));
    lib.apply(&gb);
    try std.testing.expectEqual(@as(u8, 0x5a), gb.gb.bus.read(0xc134));
    var merged: Cheats = .{};
    try std.testing.expectError(error.MixedPlatforms, lib.toCheats(&merged));
}

test "libretro sets keep their own platform after inherited cipher state" {
    const a = std.testing.allocator;
    var lib = try parse(a, "cheats = 2\n" ++
        "cheat0_code = \"015A34C1\"\n" ++
        "cheat1_code = \"82000000 FFFF\"\n");
    defer lib.deinit();
    try std.testing.expect(lib.sets[0].cheats.gb);
    try std.testing.expect(!lib.sets[1].cheats.gb);
    try std.testing.expectEqual(@as(usize, 1), lib.sets[1].cheats.count);
    var gba = try Core.init(.gba, "test");
    lib.apply(&gba);
    try std.testing.expectEqual(@as(u16, 0xffff), gba.gba.bus.read16(0x02000000));
    var gb = try Core.init(.gb, &@as([0x150]u8, @splat(0)));
    lib.apply(&gb);
    try std.testing.expectEqual(@as(u8, 0x5a), gb.gb.bus.read(0xc134));
}

test "format directives keep inherited master-code keys across sets" {
    const a = std.testing.allocator;
    var gsa = try parse(a, "!GSAv1 raw\n# Master\ndeadface 00001234\n!GSAv1\n# Codes\n");
    defer gsa.deinit();
    try std.testing.expectEqual(crypto.reseedKey(false, 0x1234), gsa.sets[1].cheats.gameshark_key);
    try std.testing.expectEqual(Format.gameshark, gsa.sets[1].cheats.auto_format.?);
    var par = try parse(a, "!PARv3 raw\n# Master\ndeadface 0000abcd\n!PARv3\n# Codes\n");
    defer par.deinit();
    try std.testing.expectEqual(crypto.reseedKey(true, 0xabcd), par.sets[1].cheats.action_replay_key);
    try std.testing.expectEqual(Format.action_replay, par.sets[1].cheats.auto_format.?);
}

test "EZ Flash CHT rejects comma continuations past the RAM windows" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidValue, parse(a, "[Name]\nON=047FFF,01,02;\n"));
    try std.testing.expectError(error.InvalidValue, parse(a, "[Name]\nON=03FFFF,01,02;\n"));
    var ok = try parse(a, "[Name]\nON=047FFF,01;\nON=03FFFF,01;\n");
    defer ok.deinit();
    try std.testing.expectEqual(@as(usize, 2), ok.sets.len);
    try std.testing.expectEqual(@as(u32, 0x03007FFF), ok.sets[0].cheats.operations[0].address);
    try std.testing.expectEqual(@as(u32, 0x0203FFFF), ok.sets[1].cheats.operations[0].address);
}

test "Library.patchRomFor skips sets from the other platform" {
    const a = std.testing.allocator;
    var lib = try parse(a, "# Genie\naa0-01b\n");
    defer lib.deinit();
    var gba_rom: [0x5000]u8 = @splat(0);
    lib.patchRomFor(&gba_rom, false);
    try std.testing.expectEqual(@as(u8, 0), gba_rom[0x4001]);
    var gb_rom: [0x8000]u8 = @splat(0);
    lib.patchRomFor(&gb_rom, true);
    try std.testing.expectEqual(@as(u8, 0xaa), gb_rom[0x4001]);
}
