// SPDX-License-Identifier: MPL-2.0
//! Breakpoint and watchpoint condition storage, validation and evaluation.
//! Conditions are fixed-size copies of trimmed source text and are parsed on
//! demand without allocation or side effects.
//!
//! Grammar, lowest to highest precedence:
//!   or      := and ('||' and)*
//!   and     := not ('&&' not)*
//!   not     := '!' not | comparison
//!   compare := primary (('==' | '!=' | '<' | '<=' | '>' | '>=') primary)?
//!   primary := number | register | 'value' | 'address' | '(' or ')'
//!
//! Numeric operands are unsigned 64-bit values: registers are zero-extended
//! 32-bit (GB 16-bit) register contents, literals are decimal or 0x hex, and
//! comparisons are unsigned. A bare numeric primary is truthy when nonzero.
//! `value` and `address` are only allowed in watchpoint conditions. Both sides
//! of `&&`/`||` are always parsed, so short-circuiting cannot hide invalid
//! text; evaluation of malformed text is false rather than an error.

const std = @import("std");
const Core = @import("../core.zig").Core;
const registers = @import("registers.zig");

/// Maximum stored condition length in bytes, after trimming surrounding ASCII
/// whitespace.
pub const max_bytes = 64;

/// Errors from installing a condition. `InvalidCondition` covers syntax errors,
/// unknown register names and `value`/`address` outside a watchpoint condition;
/// `ConditionTooLong` is returned above `max_bytes`.
pub const Error = error{ InvalidCondition, ConditionTooLong };

/// Fixed-size condition storage; no allocation. Empty (`len == 0`) means
/// unconditional. Text is copied and trimmed on install.
pub const Condition = struct {
    text: [max_bytes]u8 = @splat(0),
    len: u8 = 0,

    /// Stored condition text (trimmed); empty when unconditional.
    pub fn slice(self: *const Condition) []const u8 {
        return self.text[0..self.len];
    }

    /// Whether no condition is installed, which every breakpoint check treats
    /// as true.
    pub fn isEmpty(self: *const Condition) bool {
        return self.len == 0;
    }
};

const ParseError = error{InvalidCondition};

/// Condition operand: a boolean subexpression or an unsigned numeric value.
const Value = union(enum) {
    boolean: bool,
    number: u64,

    fn truthy(self: Value) bool {
        return switch (self) {
            .boolean => |b| b,
            .number => |n| n != 0,
        };
    }

    fn asNumber(self: Value) u64 {
        return switch (self) {
            .boolean => |b| @intFromBool(b),
            .number => |n| n,
        };
    }
};

const CompareOp = enum { eq, ne, lt, le, gt, ge };

/// Recursive-descent parser for the grammar in the module summary. `validation`
/// checks register names without reading their values. Parser instances are
/// cheap and single-use; a fresh one is created per validation or evaluation.
const Parser = struct {
    core: *const Core,
    text: []const u8,
    pos: usize = 0,
    allow_access: bool,
    value: u64 = 0,
    address: u64 = 0,
    validation: bool = false,

    fn skip(self: *Parser) void {
        while (self.pos < self.text.len and std.ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
    }

    fn take(self: *Parser, token: []const u8) bool {
        self.skip();
        if (std.mem.startsWith(u8, self.text[self.pos..], token)) {
            self.pos += token.len;
            return true;
        }
        return false;
    }

    fn parseOr(self: *Parser) ParseError!Value {
        var result = try self.parseAnd();
        while (self.take("||")) {
            const left = result.truthy();
            const right = (try self.parseAnd()).truthy();
            result = .{ .boolean = left or right };
        }
        return result;
    }

    fn parseAnd(self: *Parser) ParseError!Value {
        var result = try self.parseNot();
        while (self.take("&&")) {
            const left = result.truthy();
            const right = (try self.parseNot()).truthy();
            result = .{ .boolean = left and right };
        }
        return result;
    }

    fn parseNot(self: *Parser) ParseError!Value {
        self.skip();
        if (self.pos < self.text.len and self.text[self.pos] == '!' and
            !(self.pos + 1 < self.text.len and self.text[self.pos + 1] == '='))
        {
            self.pos += 1;
            const inner = try self.parseNot();
            return .{ .boolean = !inner.truthy() };
        }
        return self.parseComparison();
    }

    fn parseComparison(self: *Parser) ParseError!Value {
        const left = try self.parsePrimary();
        self.skip();
        const rest = self.text[self.pos..];
        const op: ?CompareOp = if (std.mem.startsWith(u8, rest, "=="))
            .eq
        else if (std.mem.startsWith(u8, rest, "!="))
            .ne
        else if (std.mem.startsWith(u8, rest, "<="))
            .le
        else if (std.mem.startsWith(u8, rest, ">="))
            .ge
        else if (std.mem.startsWith(u8, rest, "<"))
            .lt
        else if (std.mem.startsWith(u8, rest, ">"))
            .gt
        else
            null;
        const comparison = op orelse return left;
        self.pos += switch (comparison) {
            .lt, .gt => 1,
            else => 2,
        };
        const right = try self.parsePrimary();
        const a = left.asNumber();
        const b = right.asNumber();
        return .{ .boolean = switch (comparison) {
            .eq => a == b,
            .ne => a != b,
            .lt => a < b,
            .le => a <= b,
            .gt => a > b,
            .ge => a >= b,
        } };
    }

    fn parsePrimary(self: *Parser) ParseError!Value {
        self.skip();
        if (self.pos >= self.text.len) return error.InvalidCondition;
        const c = self.text[self.pos];
        if (c == '(') {
            self.pos += 1;
            const inner = try self.parseOr();
            if (!self.take(")")) return error.InvalidCondition;
            return inner;
        }
        if (std.ascii.isDigit(c)) return .{ .number = try self.parseLiteral() };
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = self.pos;
            while (self.pos < self.text.len and (std.ascii.isAlphanumeric(self.text[self.pos]) or self.text[self.pos] == '_')) self.pos += 1;
            const name = self.text[start..self.pos];
            if (std.ascii.eqlIgnoreCase(name, "value")) {
                if (!self.allow_access) return error.InvalidCondition;
                return .{ .number = self.value };
            }
            if (std.ascii.eqlIgnoreCase(name, "address")) {
                if (!self.allow_access) return error.InvalidCondition;
                return .{ .number = self.address };
            }
            const register = registers.conditionValue(self.core, name, self.validation) orelse return error.InvalidCondition;
            return .{ .number = register };
        }
        return error.InvalidCondition;
    }

    fn parseLiteral(self: *Parser) ParseError!u64 {
        const start = self.pos;
        if (self.text[self.pos] == '0' and self.pos + 1 < self.text.len and
            (self.text[self.pos + 1] == 'x' or self.text[self.pos + 1] == 'X'))
        {
            self.pos += 2;
            const digits_start = self.pos;
            while (self.pos < self.text.len and std.ascii.isHex(self.text[self.pos])) self.pos += 1;
            if (self.pos == digits_start) return error.InvalidCondition;
            if (self.pos < self.text.len and (std.ascii.isAlphabetic(self.text[self.pos]) or self.text[self.pos] == '_')) return error.InvalidCondition;
            return std.fmt.parseInt(u64, self.text[digits_start..self.pos], 16) catch error.InvalidCondition;
        }
        while (self.pos < self.text.len and std.ascii.isDigit(self.text[self.pos])) self.pos += 1;
        if (self.pos == start) return error.InvalidCondition;
        if (self.pos < self.text.len and (std.ascii.isAlphabetic(self.text[self.pos]) or self.text[self.pos] == '_')) return error.InvalidCondition;
        return std.fmt.parseInt(u64, self.text[start..self.pos], 10) catch error.InvalidCondition;
    }
};

fn validate(core: *const Core, text: []const u8, allow_access: bool) ParseError!void {
    var parser: Parser = .{ .core = core, .text = text, .allow_access = allow_access, .validation = true };
    _ = try parser.parseOr();
    parser.skip();
    if (parser.pos != parser.text.len) return error.InvalidCondition;
}

/// Copies a validated, trimmed condition into `dest`; empty or whitespace-only
/// text clears it. `dest` is only written after validation succeeds. `core`
/// supplies the active CPU mode and register values for validation.
pub fn store(core: *const Core, dest: *Condition, text: []const u8, allow_access: bool) Error!void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len > max_bytes) return error.ConditionTooLong;
    if (trimmed.len == 0) {
        dest.* = .{};
        return;
    }
    try validate(core, trimmed, allow_access);
    var stored: Condition = .{};
    stored.len = @intCast(trimmed.len);
    @memcpy(stored.text[0..trimmed.len], trimmed);
    dest.* = stored;
}

/// Evaluates a condition; empty is true. `address`/`value` are the accessed
/// byte's address and value for watchpoint conditions. A malformed expression
/// or unknown operand evaluates false (never stops and never surfaces an error);
/// stored conditions were validated on install, so this only guards against
/// misuse.
pub fn evaluate(core: *const Core, condition: *const Condition, address: u64, value: u64, allow_access: bool) bool {
    if (condition.isEmpty()) return true;
    var parser: Parser = .{ .core = core, .text = condition.slice(), .allow_access = allow_access, .value = value, .address = address };
    const result = parser.parseOr() catch return false;
    parser.skip();
    if (parser.pos != parser.text.len) return false;
    return result.truthy();
}
