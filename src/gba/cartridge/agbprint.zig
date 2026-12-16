// SPDX-License-Identifier: MPL-2.0
//! AGB Print: the ROM-tail protocol used by the AGB Print library. A 64 KiB
//! ring lives at ROM-tail 0xFD0000-0xFDFFFF, with a protect word at 0xFE2FFE
//! and a 4-word context at 0xFE20F8 (request, bank, get, put). Writes are
//! accepted only after protect becomes 0x20; SWI 0xFA drains get..put through
//! the debug sink. The borrowed ROM is never patched. The ring is heap-allocated
//! on the first protect write so Gba/Core values stay small on the stack.
const std = @import("std");
const Self = @This();

pub const base: u32 = 0x00fd0000;
pub const top: u32 = 0x00fe0000;
pub const protect_addr: u32 = 0x00fe2ffe;
pub const struct_addr: u32 = 0x00fe20f8;
pub const flush_addr: u32 = 0x00fe209c;
pub const size: u32 = 0x10000;

/// Callback used for flushed text (matches Gba.DebugSink); level 0.
pub const Sink = *const fn (ctx: ?*anyopaque, level: u8, text: []const u8) void;

protect: u16 = 0,
/// The buffer is allocated lazily by the first protect write, like the
/// reference; snapshots only carry the 64 KiB bytes once this is true.
allocated: bool = false,
/// request, bank, get, put at 0xFE20F8 + 0/2/4/6.
ctx: [4]u16 = @splat(0),
buffer: ?*[size]u8 = null,

pub fn ensureAllocated(self: *Self) bool {
    if (self.buffer == null) {
        const ptr = std.heap.page_allocator.create([size]u8) catch return false;
        ptr.* = @splat(0);
        self.buffer = ptr;
    }
    self.allocated = true;
    return true;
}

pub fn release(self: *Self) void {
    if (self.buffer) |ptr| std.heap.page_allocator.destroy(ptr);
    self.buffer = null;
    self.allocated = false;
}

/// Handles a 16-bit ROM-tail write; returns true when the tail intercepted it.
pub fn write16(self: *Self, address: u32, value: u16) bool {
    // Only ROM-region stores (0x08-0x0D) can carry the AGB Print tail; never
    // intercept unmapped/high addresses with the same low 24 bits.
    if (address < 0x08000000 or address >= 0x0e000000) return false;
    const low = address & 0x00ffffff;
    if (low < base) return false;
    if (low == protect_addr) {
        self.protect = value;
        _ = self.ensureAllocated();
        if (value == 0x20) self.store(address, value);
        return true;
    }
    if (self.protect == 0x20 and (low < top or (low & 0x00fffff8) == struct_addr)) {
        self.store(address, value);
    }
    return true;
}

fn store(self: *Self, address: u32, value: u16) void {
    const low = address & 0x00ffffff;
    if (low < top) {
        const buf = self.buffer orelse return;
        const i: usize = @intCast(low & (size - 2));
        buf[i] = @truncate(value);
        buf[i + 1] = @truncate(value >> 8);
    } else if ((low & 0x00fffff8) == struct_addr) {
        self.ctx[(low & 7) >> 1] = value;
    }
}

/// Returns the halfword a ROM-tail read should see, or null to leave the
/// ordinary out-of-range ROM fallback in charge. Only reads outside the
/// cartridge image (or while the print buffer is active) reach this path.
pub fn load16(self: *const Self, address: u32) ?u16 {
    const low = address & 0x00ffffff;
    if (low < base) return null;
    if (low == protect_addr) return self.protect;
    if (low < top) {
        const buf = self.buffer orelse return null;
        const i: usize = @intCast(low & 0xffff);
        return @as(u16, buf[i]) | (@as(u16, buf[(i + 1) & 0xffff]) << 8);
    }
    if ((low & 0x00fffff8) == struct_addr) return self.ctx[(low & 7) >> 1];
    return null;
}

/// SWI 0xFA: drain up to 0x100 bytes from get..put, advance get and emit.
pub fn flush(self: *Self, sink: ?Sink, sink_ctx: ?*anyopaque) void {
    const buf = self.buffer orelse return;
    var text: [0x100]u8 = undefined;
    var len: usize = 0;
    while (self.ctx[2] != self.ctx[3] and len < text.len) : (len += 1) {
        const get = self.ctx[2];
        const i: usize = @intCast(get & (size - 2));
        var value: u16 = @as(u16, buf[i]) | (@as(u16, buf[i + 1]) << 8);
        value = if (get & 1 != 0) value >> 8 else value & 0xff;
        text[len] = @truncate(value);
        self.ctx[2] +%= 1;
    }
    if (len != 0) if (sink) |s| s(sink_ctx, 0, text[0..len]);
}

test "AGB Print protect, buffer, context and flush" {
    var p: Self = .{};
    defer p.release();
    try std.testing.expectEqual(@as(?u16, 0), p.load16(0x08fe2ffe));
    try std.testing.expect(p.write16(0x08fd0010, 0x6948)); // ignored before protect
    _ = p.write16(0x08fe2ffe, 0x20);
    try std.testing.expectEqual(@as(?u16, 0x20), p.load16(0x08fe2ffe));
    try std.testing.expect(p.allocated and p.buffer != null);
    _ = p.write16(0x08fd0010, 0x6948);
    try std.testing.expectEqual(@as(?u16, 0x6948), p.load16(0x08fd0010));
    _ = p.write16(0x08fe20fc, 0x10); // get
    _ = p.write16(0x08fe20fe, 0x12); // put
    try std.testing.expectEqual(@as(?u16, 0x10), p.load16(0x08fe20fc));
    p.flush(testSink, null);
    try std.testing.expectEqualSlices(u8, "Hi", captured[0..captured_len]);
    try std.testing.expectEqual(@as(u16, 0x12), p.ctx[2]);
    // Non-0x20 protect blocks further stores but still reads back.
    _ = p.write16(0x08fe2ffe, 0x21);
    _ = p.write16(0x08fd0010, 0x4142);
    try std.testing.expectEqual(@as(?u16, 0x6948), p.load16(0x08fd0010));
    try std.testing.expectEqual(@as(?u16, 0x21), p.load16(0x08fe2ffe));
}

var captured: [256]u8 = undefined;
var captured_len: usize = 0;
fn testSink(_: ?*anyopaque, level: u8, text: []const u8) void {
    _ = level;
    captured_len = @min(text.len, captured.len);
    @memcpy(captured[0..captured_len], text[0..captured_len]);
}
