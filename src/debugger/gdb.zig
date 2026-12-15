// SPDX-License-Identifier: MPL-2.0
//! Transport-agnostic GDB RSP stub for GBA ARM cores: the host feeds `$...#xx`
//! payloads to `handle`/`poll` and sends the framed replies over its transport.
const std = @import("std");
const Debugger = @import("debug.zig");

const target_xml = "<target version=\"1.0\"><architecture>armv4t</architecture><osabi>none</osabi><feature name=\"org.gnu.gdb.arm.core\"><reg name=\"r0\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r1\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r2\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r3\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r4\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r5\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r6\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r7\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r8\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r9\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r10\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r11\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r12\" bitsize=\"32\" type=\"uint32\"/><reg name=\"sp\" bitsize=\"32\" type=\"data_ptr\"/><reg name=\"lr\" bitsize=\"32\"/><reg name=\"pc\" bitsize=\"32\" type=\"code_ptr\"/><flags id=\"cpsr_flags\" size=\"4\"><field name=\"N\" start=\"31\" end=\"31\"/><field name=\"Z\" start=\"30\" end=\"30\"/><field name=\"C\" start=\"29\" end=\"29\"/><field name=\"V\" start=\"28\" end=\"28\"/><field name=\"I\" start=\"7\" end=\"7\"/><field name=\"F\" start=\"6\" end=\"6\"/><field name=\"T\" start=\"5\" end=\"5\"/><field name=\"M\" start=\"0\" end=\"4\"/></flags><reg name=\"cpsr\" bitsize=\"32\" regnum=\"25\" type=\"cpsr_flags\"/></feature></target>";

fn digit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn parseHex(bytes: []const u8, pos: *usize) ?u32 {
    const start = pos.*;
    var value: u32 = 0;
    while (pos.* < bytes.len) {
        const d = digit(bytes[pos.*]) orelse break;
        value = (value << 4) | d;
        pos.* += 1;
    }
    if (pos.* == start) return null;
    return value;
}

fn parseHexFixed(bytes: []const u8, pos: *usize, count: usize) ?u32 {
    var value: u32 = 0;
    for (0..count) |_| {
        if (pos.* >= bytes.len) return null;
        const d = digit(bytes[pos.*]) orelse return null;
        value = (value << 4) | d;
        pos.* += 1;
    }
    return value;
}

fn hexChar(value: u4) u8 {
    return "0123456789abcdef"[value];
}

fn appendHex8(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u8) !void {
    try out.append(allocator, hexChar(@truncate(value >> 4)));
    try out.append(allocator, hexChar(@truncate(value & 15)));
}

fn appendHex32(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u32) !void {
    var shift: u5 = 28;
    while (true) {
        try out.append(allocator, hexChar(@truncate(value >> shift & 15)));
        if (shift == 0) break;
        shift -= 4;
    }
}

pub const Decoded = struct { payload: []const u8, consumed: usize };

/// Decodes one `$payload#xx` frame (no binary escaping; payloads are ASCII hex).
pub fn decodeFrame(bytes: []const u8) ?Decoded {
    if (bytes.len < 4 or bytes[0] != '$') return null;
    const hash = std.mem.indexOfScalarPos(u8, bytes, 1, '#') orelse return null;
    if (hash + 2 >= bytes.len) return null;
    const hi = digit(bytes[hash + 1]) orelse return null;
    const lo = digit(bytes[hash + 2]) orelse return null;
    var sum: u8 = 0;
    for (bytes[1..hash]) |byte| sum +%= byte;
    if (sum != (hi << 4 | lo)) return null;
    return .{ .payload = bytes[1..hash], .consumed = hash + 3 };
}

pub fn encodeFrame(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '$');
    try out.appendSlice(allocator, payload);
    try out.append(allocator, '#');
    var sum: u8 = 0;
    for (payload) |byte| sum +%= byte;
    try appendHex8(&out, allocator, sum);
    return out.toOwnedSlice(allocator);
}

pub const GdbStub = struct {
    debugger: *Debugger,
    running: bool = false,

    pub fn init(debugger: *Debugger) GdbStub {
        return .{ .debugger = debugger };
    }

    fn hexPayload(self: *GdbStub, allocator: std.mem.Allocator, out: *std.ArrayList(u8), payload: []const u8) !void {
        _ = self;
        out.clearRetainingCapacity();
        try out.append(allocator, '$');
        try out.appendSlice(allocator, payload);
        try out.append(allocator, '#');
        var sum: u8 = 0;
        for (payload) |byte| sum +%= byte;
        try appendHex8(out, allocator, sum);
    }

    fn readRegister(self: *GdbStub, reg: u32) ?u32 {
        if (self.debugger.core.* != .gba) return null;
        const cpu = &self.debugger.core.gba.cpu;
        if (reg < 15) return cpu.r[reg];
        if (reg == 15) return cpu.r[15];
        if (reg == 25) return cpu.cpsr;
        return null;
    }

    fn writeRegister(self: *GdbStub, reg: u32, value: u32) bool {
        if (self.debugger.core.* != .gba) return false;
        const cpu = &self.debugger.core.gba.cpu;
        if (reg < 15) {
            cpu.r[reg] = value;
            return true;
        }
        if (reg == 15) {
            cpu.r[15] = value;
            return true;
        }
        if (reg == 25) {
            cpu.cpsr = value;
            return true;
        }
        return false;
    }

    /// Handles one request payload (no `$`/`#`), appending framed replies to `out`.
    /// `c` produces no immediate reply and switches to running mode until
    /// `poll` observes a stop.
    pub fn handle(self: *GdbStub, allocator: std.mem.Allocator, packet: []const u8, out: *std.ArrayList(u8)) !void {
        out.clearRetainingCapacity();
        if (self.running or packet.len == 0 or self.debugger.core.* != .gba) return;
        switch (packet[0]) {
            '?' => try self.hexPayload(allocator, out, "S05"),
            'g' => {
                out.clearRetainingCapacity();
                try out.append(allocator, '$');
                for (0..16) |reg| try appendHex32(out, allocator, self.readRegister(@intCast(reg)).?);
                try appendHex32(out, allocator, self.readRegister(25).?);
                var sum: u8 = 0;

                for (out.items[1..]) |byte| sum +%= byte;

                try out.append(allocator, '#');

                try appendHex8(out, allocator, sum);
            },
            'G' => {
                var pos: usize = 1;
                var ok = true;
                for (0..16) |reg| {
                    const value = parseHexFixed(packet, &pos, 8) orelse {
                        ok = false;
                        break;
                    };
                    if (!self.writeRegister(@intCast(reg), value)) ok = false;
                }
                try self.hexPayload(allocator, out, if (ok) "OK" else "E01");
            },
            'p' => {
                var pos: usize = 1;
                const reg = parseHex(packet, &pos) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                const value = self.readRegister(reg) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                var hex: [8]u8 = undefined;
                for (0..8) |i| hex[i] = hexChar(@truncate(value >> @intCast(28 - i * 4) & 15));
                try self.hexPayload(allocator, out, &hex);
            },
            'P' => {
                var pos: usize = 1;
                const reg = parseHex(packet, &pos) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                if (pos >= packet.len or packet[pos] != '=') {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                pos += 1;
                const value = parseHex(packet, &pos) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                try self.hexPayload(allocator, out, if (self.writeRegister(reg, value)) "OK" else "E01");
            },
            'm' => {
                var pos: usize = 1;
                const address = parseHex(packet, &pos) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                if (pos >= packet.len or packet[pos] != ',') {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                pos += 1;
                const length = parseHex(packet, &pos) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                if (length > 512) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                out.clearRetainingCapacity();
                try out.append(allocator, '$');
                for (0..length) |i| try appendHex8(out, allocator, self.debugger.peek(address +% @as(u32, @intCast(i))));
                var sum: u8 = 0;

                for (out.items[1..]) |byte| sum +%= byte;

                try out.append(allocator, '#');

                try appendHex8(out, allocator, sum);
            },
            'M' => {
                var pos: usize = 1;
                const address = parseHex(packet, &pos) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                if (pos >= packet.len or packet[pos] != ',') {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                pos += 1;
                const length = parseHex(packet, &pos) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                if (length > 512 or pos >= packet.len or packet[pos] != ':') {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                pos += 1;
                if (packet.len - pos < length * 2) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                for (0..length) |i| {
                    const hi = digit(packet[pos + i * 2]) orelse {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                    const lo = digit(packet[pos + i * 2 + 1]) orelse {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                    self.debugger.poke(address +% @as(u32, @intCast(i)), hi << 4 | lo);
                }
                try self.hexPayload(allocator, out, "OK");
            },
            'Z', 'z' => {
                if (packet.len < 2) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                const kind = packet[1];
                var pos: usize = 2;
                if (pos >= packet.len or packet[pos] != ',') {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                pos += 1;
                const address = parseHex(packet, &pos) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                if (kind != '0' and kind != '1') {
                    try self.hexPayload(allocator, out, "");
                    return;
                }
                if (packet[0] == 'Z') {
                    try self.debugger.addBreakpoint(address);
                } else _ = self.debugger.removeBreakpoint(address);
                try self.hexPayload(allocator, out, "OK");
            },
            'c' => self.running = true,
            's' => {
                _ = self.debugger.step() catch {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                try self.hexPayload(allocator, out, "S05");
            },
            'q' => {
                if (std.mem.startsWith(u8, packet, "qSupported")) {
                    // No-ack mode is not implemented, so do not advertise it:
                    // the transport keeps framing every reply with `$...#xx`.
                    try self.hexPayload(allocator, out, "PacketSize=2000;swbreak+;hwbreak+;qXfer:features:read+");
                } else if (std.mem.startsWith(u8, packet, "qXfer:features:read:target.xml:")) {
                    const args = packet["qXfer:features:read:target.xml:".len..];
                    const comma = std.mem.indexOfScalar(u8, args, ',') orelse {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                    var p: usize = 0;
                    const offset = parseHex(args[0..comma], &p) orelse {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                    var p2: usize = comma + 1;
                    const length = parseHex(args, &p2) orelse {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                    if (offset >= target_xml.len) {
                        try self.hexPayload(allocator, out, "l");
                        return;
                    }
                    const start_offset: usize = @intCast(offset);
                    const end = @min(target_xml.len, start_offset + @as(usize, length));
                    out.clearRetainingCapacity();
                    try out.append(allocator, '$');
                    try out.append(allocator, if (end == target_xml.len) 'l' else 'm');
                    try out.appendSlice(allocator, target_xml[start_offset..end]);
                    var sum: u8 = 0;

                    for (out.items[1..]) |byte| sum +%= byte;

                    try out.append(allocator, '#');

                    try appendHex8(out, allocator, sum);
                } else if (std.mem.eql(u8, packet, "qAttached")) {
                    try self.hexPayload(allocator, out, "1");
                } else if (std.mem.eql(u8, packet, "qC")) {
                    try self.hexPayload(allocator, out, "QC1");
                } else try self.hexPayload(allocator, out, "");
            },
            'Q' => if (std.mem.eql(u8, packet, "QStartNoAckMode"))
                try self.hexPayload(allocator, out, "")
            else
                try self.hexPayload(allocator, out, "OK"),
            'H', 'T', 'D' => try self.hexPayload(allocator, out, "OK"),
            'k' => try self.hexPayload(allocator, out, "OK"),
            else => try self.hexPayload(allocator, out, ""),
        }
    }

    /// Advances a running `c` request by up to `budget` steps; a breakpoint or
    /// watchpoint appends a stop reply to `out` and leaves running mode. Empty
    /// `out` means still running.
    pub fn poll(self: *GdbStub, allocator: std.mem.Allocator, out: *std.ArrayList(u8), budget: usize) !void {
        out.clearRetainingCapacity();
        if (!self.running) return;
        const stop = self.debugger.run(budget) catch {
            self.running = false;
            try self.hexPayload(allocator, out, "E01");
            return;
        };
        if (stop.reason != .budget) {
            self.running = false;
            try self.hexPayload(allocator, out, "S05");
        }
    }
};

const testing = std.testing;

fn payloadOf(out: *std.ArrayList(u8)) []const u8 {
    return decodeFrame(out.items).?.payload;
}

test "GDB stub registers, memory and breakpoint stepping" {
    const rom = [_]u8{ 0x2a, 0x00, 0xa0, 0xe3, 0x01, 0x10, 0xa0, 0xe3, 0x01, 0x00, 0x80, 0xe0, 0xfe, 0xff, 0xff, 0xea };
    var core = try @import("../core.zig").Core.init(.gba, &rom);
    var dbg = Debugger.init(&core);
    var stub = GdbStub.init(&dbg);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try stub.handle(testing.allocator, "qSupported", &out);
    try testing.expect(std.mem.indexOf(u8, payloadOf(&out), "swbreak+") != null);
    try testing.expect(std.mem.indexOf(u8, payloadOf(&out), "QStartNoAckMode") == null);
    try stub.handle(testing.allocator, "QStartNoAckMode", &out);
    try testing.expectEqual(@as(usize, 0), payloadOf(&out).len);
    try stub.handle(testing.allocator, "g", &out);
    try testing.expectEqual(@as(usize, 17 * 8), payloadOf(&out).len);
    try testing.expectEqualSlices(u8, "08000000", payloadOf(&out)[15 * 8 ..][0..8]);
    try stub.handle(testing.allocator, "M02000000,2:abcd", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "m02000000,2", &out);
    try testing.expectEqualSlices(u8, "abcd", payloadOf(&out));
    try stub.handle(testing.allocator, "Z0,8000004,2", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "c", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try stub.poll(testing.allocator, &out, 100);
    try testing.expectEqualSlices(u8, "S05", payloadOf(&out));
    try stub.handle(testing.allocator, "p0", &out);
    try testing.expectEqualSlices(u8, "0000002a", payloadOf(&out));
    try stub.handle(testing.allocator, "s", &out);
    try testing.expectEqualSlices(u8, "S05", payloadOf(&out));
    try stub.handle(testing.allocator, "z0,8000004,2", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
}

test "GDB frame codec validates checksums" {
    const frame = try encodeFrame(testing.allocator, "qSupported");
    defer testing.allocator.free(frame);
    const decoded = decodeFrame(frame).?;
    try testing.expectEqualStrings("qSupported", decoded.payload);
    try testing.expectEqual(frame.len, decoded.consumed);
    var corrupt = frame;
    corrupt[1] ^= 1;
    try testing.expect(decodeFrame(corrupt) == null);
}
