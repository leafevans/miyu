// SPDX-License-Identifier: MPL-2.0
//! Categorized, level-filtered host logger for the CLI and embedders. The
//! default sink writes `level: category: message` lines to stderr; a host can
//! install a callback instead. Messages are formatted into a stack buffer and
//! only valid for the duration of the callback.
const std = @import("std");

/// Severity order; a logger emits records at or below its configured level.
pub const Level = enum(u8) {
    err = 0,
    warn = 1,
    info = 2,
    debug = 3,
    trace = 4,

    pub fn label(self: Level) []const u8 {
        return switch (self) {
            .err => "error",
            .warn => "warn",
            .info => "info",
            .debug => "debug",
            .trace => "trace",
        };
    }

    /// Parses `err`/`error`, `warn`/`warning`, `info`, `debug` or `trace`,
    /// case-insensitively.
    pub fn parse(text: []const u8) ?Level {
        if (std.ascii.eqlIgnoreCase(text, "err") or std.ascii.eqlIgnoreCase(text, "error")) return .err;
        if (std.ascii.eqlIgnoreCase(text, "warn") or std.ascii.eqlIgnoreCase(text, "warning")) return .warn;
        if (std.ascii.eqlIgnoreCase(text, "info")) return .info;
        if (std.ascii.eqlIgnoreCase(text, "debug")) return .debug;
        if (std.ascii.eqlIgnoreCase(text, "trace")) return .trace;
        return null;
    }
};

/// Coarse feature areas for filtering and callbacks.
pub const Category = enum(u8) {
    core,
    cli,
    config,
    media,
    input,
    video,
    audio,
    save,
    rtc,
    ereader,
    cheats,
    script,
    debugger,
    search,
    gdb,
    system,
};

const category_count = @typeInfo(Category).@"enum".field_names.len;
const all_categories: u32 = (@as(u32, 1) << @as(u5, @intCast(category_count))) - 1;

/// One emitted record. `message` is borrowed and valid only inside the callback.
pub const Record = struct {
    level: Level,
    category: Category,
    message: []const u8,
};

/// Host sink: receives every record that passes the level/category filter.
pub const Callback = *const fn (context: ?*anyopaque, record: Record) void;

/// Small, copyable logger value. Configure `level`, `categories` and a callback
/// directly or through the setter helpers.
pub const Logger = struct {
    /// Minimum severity emitted (records with a higher numeric level are dropped).
    level: Level = .info,
    /// Host sink; null uses the default stderr formatter.
    callback: ?Callback = null,
    /// Borrowed opaque pointer passed to `callback`.
    context: ?*anyopaque = null,
    /// Bitmask of enabled categories; all are on by default.
    categories: u32 = all_categories,

    pub fn init() Logger {
        return .{};
    }

    pub fn setLevel(self: *Logger, level: Level) void {
        self.level = level;
    }

    /// Installs `callback` (or clears it with null to restore stderr output).
    pub fn setCallback(self: *Logger, callback: ?Callback, context: ?*anyopaque) void {
        self.callback = callback;
        self.context = context;
    }

    pub fn setCategory(self: *Logger, category: Category, on: bool) void {
        const bit: u32 = @as(u32, 1) << @as(u5, @intCast(@backingInt(category)));
        if (on) self.categories |= bit else self.categories &= ~bit;
    }

    pub fn enabled(self: *const Logger, level: Level, category: Category) bool {
        if (@backingInt(level) > @backingInt(self.level)) return false;
        const bit: u32 = @as(u32, 1) << @as(u5, @intCast(@backingInt(category)));
        return self.categories & bit != 0;
    }

    /// Emits a preformatted message if the level and category are enabled.
    pub fn write(self: *const Logger, level: Level, category: Category, message: []const u8) void {
        if (!self.enabled(level, category)) return;
        if (self.callback) |callback| {
            callback(self.context, .{ .level = level, .category = category, .message = message });
        } else {
            std.debug.print("{s}: {s}: {s}\n", .{ level.label(), @tagName(category), message });
        }
    }

    /// Formats and emits one record; long messages are replaced by a marker.
    pub fn log(self: *const Logger, level: Level, category: Category, comptime format: []const u8, args: anytype) void {
        if (!self.enabled(level, category)) return;
        var buffer: [1024]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, format, args) catch "<log message truncated>";
        self.write(level, category, message);
    }

    pub fn err(self: *const Logger, category: Category, comptime format: []const u8, args: anytype) void {
        self.log(.err, category, format, args);
    }
    pub fn warn(self: *const Logger, category: Category, comptime format: []const u8, args: anytype) void {
        self.log(.warn, category, format, args);
    }
    pub fn info(self: *const Logger, category: Category, comptime format: []const u8, args: anytype) void {
        self.log(.info, category, format, args);
    }
    pub fn debug(self: *const Logger, category: Category, comptime format: []const u8, args: anytype) void {
        self.log(.debug, category, format, args);
    }
    pub fn trace(self: *const Logger, category: Category, comptime format: []const u8, args: anytype) void {
        self.log(.trace, category, format, args);
    }
};

const Collector = struct {
    messages: [8][96]u8 = undefined,
    lengths: [8]usize = @splat(0),
    levels: [8]Level = undefined,
    categories: [8]Category = undefined,
    count: usize = 0,

    fn callback(context: ?*anyopaque, record: Record) void {
        const self: *Collector = @ptrCast(@alignCast(context.?));
        if (self.count >= self.messages.len) return;
        const n = @min(record.message.len, self.messages[self.count].len);
        @memcpy(self.messages[self.count][0..n], record.message[0..n]);
        self.lengths[self.count] = n;
        self.levels[self.count] = record.level;
        self.categories[self.count] = record.category;
        self.count += 1;
    }

    fn message(self: *const Collector, index: usize) []const u8 {
        return self.messages[index][0..self.lengths[index]];
    }
};

test "logger filters levels and categories and delivers callback records" {
    var collector: Collector = .{};
    var logger = Logger.init();
    try std.testing.expect(logger.enabled(.info, .cli));
    try std.testing.expect(!logger.enabled(.debug, .cli));
    try std.testing.expect(logger.enabled(.err, .audio));
    logger.setCallback(Collector.callback, &collector);
    logger.info(.cli, "hello {d}", .{3});
    logger.debug(.cli, "hidden debug", .{});
    logger.setLevel(.debug);
    logger.debug(.cli, "debug {s}", .{"on"});
    logger.trace(.cli, "hidden trace", .{});
    logger.setCategory(.cli, false);
    logger.err(.cli, "hidden category", .{});
    try std.testing.expectEqual(@as(usize, 2), collector.count);
    logger.setCategory(.cli, true);
    logger.warn(.config, "config {s}", .{"warn"});
    logger.err(.audio, "audio error", .{});
    try std.testing.expectEqual(@as(usize, 4), collector.count);
    try std.testing.expectEqualSlices(u8, "hello 3", collector.message(0));
    try std.testing.expectEqual(Level.info, collector.levels[0]);
    try std.testing.expectEqual(Category.cli, collector.categories[0]);
    try std.testing.expectEqualSlices(u8, "debug on", collector.message(1));
    try std.testing.expectEqual(Level.debug, collector.levels[1]);
    try std.testing.expectEqualSlices(u8, "config warn", collector.message(2));
    try std.testing.expectEqual(Category.config, collector.categories[2]);
    try std.testing.expectEqualSlices(u8, "audio error", collector.message(3));
    // Clearing the callback restores the default sink; nothing reaches the collector.
    logger.setCallback(null, null);
    logger.setCategory(.cli, false);
    logger.info(.cli, "to stderr", .{});
    try std.testing.expectEqual(@as(usize, 4), collector.count);
}

test "logger parses level names and truncates oversized messages" {
    try std.testing.expectEqual(Level.err, Level.parse("error").?);
    try std.testing.expectEqual(Level.err, Level.parse("ERR").?);
    try std.testing.expectEqual(Level.warn, Level.parse("warning").?);
    try std.testing.expectEqual(Level.info, Level.parse("Info").?);
    try std.testing.expectEqual(Level.debug, Level.parse("debug").?);
    try std.testing.expectEqual(Level.trace, Level.parse("trace").?);
    try std.testing.expect(Level.parse("loud") == null);
    var collector: Collector = .{};
    var logger = Logger.init();
    logger.setCallback(Collector.callback, &collector);
    var long: [1100]u8 = @splat('x');
    logger.info(.cli, "{s}", .{long[0..]});
    try std.testing.expectEqual(@as(usize, 1), collector.count);
    try std.testing.expectEqualSlices(u8, "<log message truncated>", collector.message(0));
}
