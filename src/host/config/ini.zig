// SPDX-License-Identifier: MPL-2.0
//! Line-oriented INI scanner shared by the GBA and Game Boy override tables.
//!
//! The syntax is intentionally small: one `key = value` pair or `[section]`
//! header per line, blank lines and full-line `#`/`;` comments skipped, names
//! and values trimmed of ASCII spaces/tabs, and section/key matching left to
//! the callers (both tables match names case-insensitively). Inline `#`/`;`
//! text is not a comment and stays part of the value. Malformed lines fail
//! with `error.InvalidConfigLine`; the scanner borrows the source text and
//! never allocates.
const std = @import("std");

/// Validates `text` as UTF-8 and strips a leading UTF-8 BOM, returning the
/// body to scan. Non-UTF-8 input fails with `error.InvalidConfigEncoding`.
pub fn body(text: []const u8) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidConfigEncoding;
    return if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) text[3..] else text;
}

/// Trimmed `key = value` halves of an assignment line, borrowed from the
/// scanned text.
pub const Pair = struct {
    key: []const u8,
    value: []const u8,
};

/// One meaningful INI line: either a section header name (without brackets)
/// or a key/value assignment.
pub const Line = union(enum) {
    section: []const u8,
    pair: Pair,
};

/// Iterator over the meaningful lines of a validated INI body. Comments and
/// blank lines are skipped; slices returned by `next` borrow the body.
pub const Iterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    pub fn init(body_text: []const u8) Iterator {
        return .{ .lines = std.mem.splitScalar(u8, body_text, '\n') };
    }

    /// Returns the next section or assignment, or null at the end of the body.
    /// A `[` line without a closing `]`, an empty section name, an assignment
    /// without `=`, or an empty key fails with `error.InvalidConfigLine`.
    pub fn next(self: *Iterator) !?Line {
        while (self.lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
            if (line[0] == '[') {
                if (line[line.len - 1] != ']') return error.InvalidConfigLine;
                const name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
                if (name.len == 0) return error.InvalidConfigLine;
                return .{ .section = name };
            }
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidConfigLine;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            if (key.len == 0) return error.InvalidConfigLine;
            return .{ .pair = .{ .key = key, .value = std.mem.trim(u8, line[eq + 1 ..], " \t") } };
        }
        return null;
    }
};

/// Parses an unsigned 32-bit value written as decimal digits or as `0x`/`0X`
/// hexadecimal. Signs, whitespace, other prefixes, trailing text and values
/// that overflow 32 bits fail with `error.InvalidConfigValue`.
pub fn parseU32(value: []const u8) !u32 {
    if (value.len == 0) return error.InvalidConfigValue;
    if (value.len >= 2 and value[0] == '0' and (value[1] == 'x' or value[1] == 'X')) {
        return parseHexDigits(value[2..]);
    }
    for (value) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidConfigValue;
    return std.fmt.parseInt(u32, value, 10) catch error.InvalidConfigValue;
}

/// Parses an unsigned 32-bit hexadecimal value with an optional `0x`/`0X`
/// prefix (bare digits are hexadecimal). Used for address-valued keys such as
/// `idleLoop`. Signs, whitespace, non-hex digits and overflow fail with
/// `error.InvalidConfigValue`.
pub fn parseHexU32(value: []const u8) !u32 {
    var digits = value;
    if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) digits = digits[2..];
    return parseHexDigits(digits);
}

fn parseHexDigits(digits: []const u8) !u32 {
    if (!isHexDigits(digits)) return error.InvalidConfigValue;
    return std.fmt.parseInt(u32, digits, 16) catch error.InvalidConfigValue;
}

/// True when `digits` is non-empty and consists only of ASCII hexadecimal
/// digits in either case.
pub fn isHexDigits(digits: []const u8) bool {
    if (digits.len == 0) return false;
    for (digits) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}
