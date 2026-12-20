// SPDX-License-Identifier: MPL-2.0
//! Transport-agnostic GDB RSP stub for GBA ARM cores: the host feeds `$...#xx`
//! payloads to `handle`/`poll` and sends the framed replies over its transport.
//! `gdb_tcp.zig` provides the TCP transport and packet pump (`Server`).
const std = @import("std");
const Debugger = @import("debugger.zig");

/// TCP transport and packet pump, re-exported here so `miyu.Gdb.Server` works
/// without a separate root export. `gdb_tcp.zig` is generic over the stub.
pub const Server = @import("gdb_tcp.zig").Server;

const target_xml = "<target version=\"1.0\"><architecture>armv4t</architecture><osabi>none</osabi><feature name=\"org.gnu.gdb.arm.core\"><reg name=\"r0\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r1\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r2\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r3\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r4\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r5\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r6\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r7\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r8\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r9\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r10\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r11\" bitsize=\"32\" type=\"uint32\"/><reg name=\"r12\" bitsize=\"32\" type=\"uint32\"/><reg name=\"sp\" bitsize=\"32\" type=\"data_ptr\"/><reg name=\"lr\" bitsize=\"32\"/><reg name=\"pc\" bitsize=\"32\" type=\"code_ptr\"/><flags id=\"cpsr_flags\" size=\"4\"><field name=\"N\" start=\"31\" end=\"31\"/><field name=\"Z\" start=\"30\" end=\"30\"/><field name=\"C\" start=\"29\" end=\"29\"/><field name=\"V\" start=\"28\" end=\"28\"/><field name=\"I\" start=\"7\" end=\"7\"/><field name=\"F\" start=\"6\" end=\"6\"/><field name=\"T\" start=\"5\" end=\"5\"/><field name=\"M\" start=\"0\" end=\"4\"/></flags><reg name=\"cpsr\" bitsize=\"32\" regnum=\"25\" type=\"cpsr_flags\"/></feature></target>";

/// GBA address-space regions advertised through `qXfer:memory-map:read`.
/// Mirrors the mapped blocks for a plain GBA (no save-type variants).
const gba_memory_map = "<memory-map version=\"1.0\">" ++
    "<memory type=\"rom\" start=\"0x00000000\" length=\"0x00004000\"/>" ++ // BIOS
    "<memory type=\"ram\" start=\"0x02000000\" length=\"0x00040000\"/>" ++ // EWRAM
    "<memory type=\"ram\" start=\"0x03000000\" length=\"0x00008000\"/>" ++ // IWRAM
    "<memory type=\"ram\" start=\"0x04000000\" length=\"0x00000400\"/>" ++ // I/O
    "<memory type=\"ram\" start=\"0x05000000\" length=\"0x00000400\"/>" ++ // palette
    "<memory type=\"ram\" start=\"0x06000000\" length=\"0x00018000\"/>" ++ // VRAM
    "<memory type=\"ram\" start=\"0x07000000\" length=\"0x00000400\"/>" ++ // OAM
    "<memory type=\"rom\" start=\"0x08000000\" length=\"0x02000000\"/>" ++ // ROM
    "<memory type=\"rom\" start=\"0x0a000000\" length=\"0x02000000\"/>" ++ // ROM WS1
    "<memory type=\"rom\" start=\"0x0c000000\" length=\"0x02000000\"/>" ++ // ROM WS2
    "<memory type=\"ram\" start=\"0x0e000000\" length=\"0x00010000\"/>" ++ // SRAM
    "</memory-map>";

/// Largest `m` read / `M` or `X` write handled in one request. `PacketSize` is
/// 0x2000 so GDB segments larger transfers well below this cap.
const max_transfer = 8192;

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
        // Reject values wider than 32 bits instead of silently wrapping the
        // address, length or register number they encode.
        if (value > std.math.maxInt(u32) >> 4) return null;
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

/// `addr,length` prefix shared by the `m`, `M` and `X` packets; `pos` points
/// just past the length when present.
const Range = struct { address: u32, length: u32, pos: usize };

fn parseRange(packet: []const u8) ?Range {
    var pos: usize = 1;
    const address = parseHex(packet, &pos) orelse return null;
    if (pos >= packet.len or packet[pos] != ',') return null;
    pos += 1;
    const length = parseHex(packet, &pos) orelse return null;
    return .{ .address = address, .length = length, .pos = pos };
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

/// One decoded RSP frame: payload without the `$`/`#xx` wrapper and the number
/// of input bytes it consumed.
pub const Decoded = struct { payload: []const u8, consumed: usize };

/// Frame scan result, including checksum validity. `consumed` is the number of
/// bytes making up the frame, valid or not, so a transport can discard a bad
/// frame and continue with the next one. `payload` is raw (escaped) bytes.
pub const Scanned = struct { payload: []const u8, consumed: usize, valid: bool };

/// Locates one `$payload#xx` frame. Escaped bytes (`}` + byte, as used by
/// binary `X` writes) are skipped when looking for the terminating `#`, but
/// the checksum covers the bytes exactly as transmitted (including `}`).
pub fn scanFrame(bytes: []const u8) ?Scanned {
    if (bytes.len < 4 or bytes[0] != '$') return null;
    var i: usize = 1;
    while (i < bytes.len) : (i += 1) {
        const b = bytes[i];
        if (b == '}') {
            if (i + 1 >= bytes.len) return null;
            i += 1;
            continue;
        }
        if (b == '#') break;
    }
    if (i >= bytes.len) return null;
    if (i + 2 >= bytes.len) return null;
    // Both checksum bytes are present. A non-hex checksum is a complete bad
    // frame (consumed so a transport can discard/NAK it), not an incomplete
    // frame that would stall the stream waiting for more bytes.
    const hi = digit(bytes[i + 1]) orelse return .{ .payload = bytes[1..i], .consumed = i + 3, .valid = false };
    const lo = digit(bytes[i + 2]) orelse return .{ .payload = bytes[1..i], .consumed = i + 3, .valid = false };
    var sum: u8 = 0;
    for (bytes[1..i]) |byte| sum +%= byte;
    return .{ .payload = bytes[1..i], .consumed = i + 3, .valid = sum == ((hi << 4) | lo) };
}

/// Decodes one valid `$payload#xx` frame; null if incomplete, malformed or the
/// checksum is wrong. `payload` is raw (binary escapes are left to `X`).
pub fn decodeFrame(bytes: []const u8) ?Decoded {
    const scanned = scanFrame(bytes) orelse return null;
    if (!scanned.valid) return null;
    return .{ .payload = scanned.payload, .consumed = scanned.consumed };
}

/// Wraps `payload` in `$...#xx` with a checksum; returns an owned slice the
/// caller frees with `allocator`.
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

/// RSP stub over `Debugger`. `running` is true between a continue request and
/// the stop reply; the host calls `poll` with an instruction budget while it
/// is true. A transport supporting acknowledgements and `QStartNoAckMode`
/// sets `no_ack_supported` before `handle` (the TCP `Server` does this when a
/// client connects), so raw single-shot users keep the old ack-only replies.
pub const GdbStub = struct {
    debugger: *Debugger,
    running: bool = false,
    /// Transport can honour the QStartNoAckMode handshake; checked by qSupported.
    no_ack_supported: bool = false,
    /// Set after QStartNoAckMode was accepted; the transport stops ACK/NAK then.
    no_ack_mode: bool = false,

    /// Creates a stopped stub (in ACK mode) over a borrowed debugger.
    pub fn init(debugger: *Debugger) GdbStub {
        return .{ .debugger = debugger };
    }

    fn finishFrame(self: *GdbStub, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        _ = self;
        var sum: u8 = 0;
        for (out.items[1..]) |byte| sum +%= byte;
        try out.append(allocator, '#');
        try appendHex8(out, allocator, sum);
    }

    fn hexPayload(self: *GdbStub, allocator: std.mem.Allocator, out: *std.ArrayList(u8), payload: []const u8) !void {
        out.clearRetainingCapacity();
        try out.append(allocator, '$');
        try out.appendSlice(allocator, payload);
        try self.finishFrame(allocator, out);
    }

    fn readRegister(self: *GdbStub, reg: u32) ?u32 {
        if (self.debugger.core.* != .gba) return null;
        const cpu = &self.debugger.core.gba.cpu;
        if (reg <= 15) return cpu.r[reg];
        if (reg == 25) return cpu.cpsr;
        return null;
    }

    fn writeRegister(self: *GdbStub, reg: u32, value: u32) bool {
        if (self.debugger.core.* != .gba) return false;
        const cpu = &self.debugger.core.gba.cpu;
        if (reg <= 15) {
            cpu.r[reg] = value;
            return true;
        }
        if (reg == 25) {
            cpu.cpsr = value;
            return true;
        }
        return false;
    }

    /// `qXfer:...:read:` body: `offset,length` hex; reply `m`/`l` + data.
    fn xfer(self: *GdbStub, allocator: std.mem.Allocator, out: *std.ArrayList(u8), data: []const u8, args: []const u8) !void {
        const comma = std.mem.indexOfScalar(u8, args, ',') orelse {
            try self.hexPayload(allocator, out, "E01");
            return;
        };
        const offset_text = args[0..comma];
        var p: usize = 0;
        const offset = parseHex(offset_text, &p) orelse {
            try self.hexPayload(allocator, out, "E01");
            return;
        };
        if (p != offset_text.len) {
            try self.hexPayload(allocator, out, "E01");
            return;
        }
        const length_text = args[comma + 1 ..];
        var p2: usize = 0;
        const length = parseHex(length_text, &p2) orelse {
            try self.hexPayload(allocator, out, "E01");
            return;
        };
        if (p2 != length_text.len) {
            try self.hexPayload(allocator, out, "E01");
            return;
        }
        const start = std.math.cast(usize, offset) orelse {
            try self.hexPayload(allocator, out, "l");
            return;
        };
        if (start >= data.len) {
            try self.hexPayload(allocator, out, "l");
            return;
        }
        const want = start +| @as(usize, @intCast(length));
        const end = @min(data.len, want);
        out.clearRetainingCapacity();
        try out.append(allocator, '$');
        try out.append(allocator, if (end == data.len) 'l' else 'm');
        try out.appendSlice(allocator, data[start..end]);
        try self.finishFrame(allocator, out);
    }

    /// `vCont;<action>[:thread]` for a single thread: `c` continues (no reply),
    /// `s` steps (`S05`). Any thread suffix is accepted because there is one
    /// thread. Unknown actions reply empty (unsupported), as does `C`/`S`.
    fn handleVCont(self: *GdbStub, allocator: std.mem.Allocator, actions: []const u8, out: *std.ArrayList(u8)) !void {
        var it = std.mem.splitScalar(u8, actions, ';');
        const action = it.first();
        if (action.len == 0 or (action.len > 1 and action[1] != ':')) {
            try self.hexPayload(allocator, out, "");
            return;
        }
        switch (action[0]) {
            'c' => {
                self.running = true;
                out.clearRetainingCapacity();
            },
            's' => {
                _ = self.debugger.step() catch {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                try self.hexPayload(allocator, out, "S05");
            },
            else => try self.hexPayload(allocator, out, ""),
        }
    }

    /// Asks a running target to stop (GDB's raw 0x03 interrupt byte). Emits
    /// `S02` (SIGINT) and clears `running`; no-op when already stopped.
    pub fn interrupt(self: *GdbStub, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        out.clearRetainingCapacity();
        if (!self.running) return;
        self.running = false;
        try self.hexPayload(allocator, out, "S02");
    }

    /// Handles one request payload (no `$`/`#`), appending framed replies to `out`.
    /// `c`, `vCont;c` and friends produce no immediate reply and switch to
    /// running mode until `poll` observes a stop; see `interrupt` for Ctrl-C.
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
                try self.finishFrame(allocator, out);
            },
            'G' => {
                // `g` replies with r0..r15 then CPSR, so `G` carries the same
                // 17 words. Decode every word and reject short/long packets
                // before touching the CPU, so a malformed write changes nothing.
                var values: [17]u32 = undefined;
                var pos: usize = 1;
                for (0..values.len) |reg| {
                    values[reg] = parseHexFixed(packet, &pos, 8) orelse {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                }
                if (pos != packet.len) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                for (0..16) |reg| _ = self.writeRegister(@intCast(reg), values[reg]);
                _ = self.writeRegister(25, values[16]);
                try self.hexPayload(allocator, out, "OK");
            },
            'p' => {
                var pos: usize = 1;
                const reg = parseHex(packet, &pos) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                if (pos != packet.len) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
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
                if (pos != packet.len) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                try self.hexPayload(allocator, out, if (self.writeRegister(reg, value)) "OK" else "E01");
            },
            'm' => {
                const range = parseRange(packet) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                if (range.pos != packet.len) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                if (range.length > max_transfer) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                out.clearRetainingCapacity();
                try out.append(allocator, '$');
                for (0..range.length) |i| try appendHex8(out, allocator, self.debugger.peek(range.address +% @as(u32, @intCast(i))));
                try self.finishFrame(allocator, out);
            },
            'M' => {
                const range = parseRange(packet) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                const n: usize = @intCast(range.length);
                var pos = range.pos;
                if (n > max_transfer or pos >= packet.len or packet[pos] != ':') {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                pos += 1;
                if (packet.len - pos != n * 2) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                // Decode into scratch first: a bad hex digit later in the
                // packet must not leave the earlier bytes written to memory.
                var decoded: [max_transfer]u8 = undefined;
                for (0..n) |i| {
                    const hi = digit(packet[pos + i * 2]) orelse {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                    const lo = digit(packet[pos + i * 2 + 1]) orelse {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                    decoded[i] = hi << 4 | lo;
                }
                for (0..n) |i| self.debugger.poke(range.address +% @as(u32, @intCast(i)), decoded[i]);
                try self.hexPayload(allocator, out, "OK");
            },
            'X' => {
                // Binary write: X addr,len:data. Bytes in `data` escape '#', '$',
                // '}' and '*' as '}' followed by byte ^ 0x20. Validate and decode
                // fully before poking anything, so a malformed packet has no effect.
                const range = parseRange(packet) orelse {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                };
                const n: usize = @intCast(range.length);
                var pos = range.pos;
                if (n > max_transfer or pos >= packet.len or packet[pos] != ':') {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                pos += 1;
                var decoded: [max_transfer]u8 = undefined;
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    if (pos >= packet.len) {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    }
                    var byte = packet[pos];
                    pos += 1;
                    if (byte == '}') {
                        if (pos >= packet.len) {
                            try self.hexPayload(allocator, out, "E01");
                            return;
                        }
                        byte = packet[pos] ^ 0x20;
                        pos += 1;
                    }
                    decoded[i] = byte;
                }
                if (pos != packet.len) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                for (0..n) |j| self.debugger.poke(range.address +% @as(u32, @intCast(j)), decoded[j]);
                try self.hexPayload(allocator, out, "OK");
            },
            'Z', 'z' => {
                if (packet.len < 2) {
                    try self.hexPayload(allocator, out, "E01");
                    return;
                }
                const kind = packet[1];
                // Z0/Z1 breakpoints plus Z2/Z3/Z4 write/read/access watchpoints.
                // Other Z types stay unsupported and reply empty (RSP convention).
                if (kind < '0' or kind > '4') {
                    try self.hexPayload(allocator, out, "");
                    return;
                }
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
                if (kind == '0' or kind == '1') {
                    // Breakpoints accept either `addr` or `addr,kind`, but not
                    // trailing junk or an empty kind: a malformed packet must
                    // not add or remove a breakpoint before reporting E01.
                    if (pos < packet.len) {
                        if (packet[pos] != ',') {
                            try self.hexPayload(allocator, out, "E01");
                            return;
                        }
                        pos += 1;
                        _ = parseHex(packet, &pos) orelse {
                            try self.hexPayload(allocator, out, "E01");
                            return;
                        };
                        if (pos != packet.len) {
                            try self.hexPayload(allocator, out, "E01");
                            return;
                        }
                    }
                    if (packet[0] == 'Z') {
                        self.debugger.addBreakpoint(address) catch {
                            try self.hexPayload(allocator, out, "E01");
                            return;
                        };
                    } else _ = self.debugger.removeBreakpoint(address);
                    try self.hexPayload(allocator, out, "OK");
                    return;
                }
                // Watchpoint packets: Z2/Z3/Z4,addr,kind where kind is the byte
                // length (1..32). Z2 = write, Z3 = read, Z4 = access.
                const watch_kind: Debugger.WatchpointKind = switch (kind) {
                    '2' => .write,
                    '3' => .read,
                    else => .access,
                };
                var length: ?u8 = null;
                if (pos < packet.len) {
                    if (packet[pos] != ',') {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    }
                    pos += 1;
                    const raw_length = parseHex(packet, &pos) orelse {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                    if (raw_length == 0 or raw_length > Debugger.max_watch_bytes or pos != packet.len) {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    }
                    length = @intCast(raw_length);
                }
                if (packet[0] == 'Z') {
                    const len = length orelse {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                    self.debugger.addWatchpointKind(address, len, watch_kind) catch {
                        try self.hexPayload(allocator, out, "E01");
                        return;
                    };
                } else {
                    // Remove returns OK even when nothing matched, like z0/z1 and
                    // like GDB expects for an absent watchpoint.
                    _ = self.debugger.removeWatchpointAt(address, watch_kind);
                }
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
            'v' => {
                if (std.mem.eql(u8, packet, "vCont?")) {
                    try self.hexPayload(allocator, out, "vCont;c;s");
                } else if (std.mem.startsWith(u8, packet, "vCont;")) {
                    try self.handleVCont(allocator, packet["vCont;".len..], out);
                } else try self.hexPayload(allocator, out, "");
            },
            'q' => {
                if (std.mem.startsWith(u8, packet, "qSupported")) {
                    const base = "PacketSize=2000;swbreak+;hwbreak+;vContSupported+;qXfer:features:read+;qXfer:memory-map:read+";
                    // QStartNoAckMode is only advertised when the transport can
                    // switch off ACK/NAK after the handshake (the TCP Server does).
                    if (self.no_ack_supported) {
                        try self.hexPayload(allocator, out, base ++ ";QStartNoAckMode+");
                    } else {
                        try self.hexPayload(allocator, out, base);
                    }
                } else if (std.mem.startsWith(u8, packet, "qXfer:features:read:target.xml:")) {
                    try self.xfer(allocator, out, target_xml, packet["qXfer:features:read:target.xml:".len..]);
                } else if (std.mem.startsWith(u8, packet, "qXfer:memory-map:read::")) {
                    try self.xfer(allocator, out, gba_memory_map, packet["qXfer:memory-map:read::".len..]);
                } else if (std.mem.startsWith(u8, packet, "qAttached")) {
                    try self.hexPayload(allocator, out, "1");
                } else if (std.mem.eql(u8, packet, "qC")) {
                    try self.hexPayload(allocator, out, "QC1");
                } else if (std.mem.eql(u8, packet, "qfThreadInfo")) {
                    try self.hexPayload(allocator, out, "m1");
                } else if (std.mem.eql(u8, packet, "qsThreadInfo")) {
                    try self.hexPayload(allocator, out, "l");
                } else if (std.mem.eql(u8, packet, "qOffsets")) {
                    try self.hexPayload(allocator, out, "");
                } else try self.hexPayload(allocator, out, "");
            },
            'Q' => {
                if (std.mem.eql(u8, packet, "QStartNoAckMode")) {
                    if (self.no_ack_supported) {
                        self.no_ack_mode = true;
                        try self.hexPayload(allocator, out, "OK");
                    } else try self.hexPayload(allocator, out, "");
                } else try self.hexPayload(allocator, out, "");
            },
            'H', 'T', 'D' => try self.hexPayload(allocator, out, "OK"),
            'k' => try self.hexPayload(allocator, out, "OK"),
            else => try self.hexPayload(allocator, out, ""),
        }
    }

    /// Advances a running continue by up to `budget` steps; a breakpoint or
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
            if (stop.reason == .watchpoint) {
                try self.watchStopReply(allocator, out, stop);
            } else {
                try self.hexPayload(allocator, out, "S05");
            }
        }
    }

    /// Builds the RSP stop reply for a watchpoint: `T05watch:<addr>;` for
    /// write watchpoints, `T05rwatch:<addr>;` for read and `T05awatch:<addr>;`
    /// for access. Address is the 32-bit watchpoint address as eight lowercase
    /// hex digits (for example `T05watch:02000000;`).
    fn watchStopReply(self: *GdbStub, allocator: std.mem.Allocator, out: *std.ArrayList(u8), stop: Debugger.Stop) !void {
        const address = stop.watch orelse 0;
        const name: []const u8 = switch (stop.watch_kind orelse .write) {
            .write => "watch:",
            .read => "rwatch:",
            .access => "awatch:",
        };
        out.clearRetainingCapacity();
        try out.append(allocator, '$');
        try out.appendSlice(allocator, "T05");
        try out.appendSlice(allocator, name);
        var shift: u5 = 28;
        while (true) {
            try out.append(allocator, hexChar(@truncate(address >> shift & 15)));
            if (shift == 0) break;
            shift -= 4;
        }
        try out.append(allocator, ';');
        try self.finishFrame(allocator, out);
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

test "GDB breakpoint packets reject trailing junk without changing the list" {
    const rom = [_]u8{ 0x2a, 0x00, 0xa0, 0xe3, 0x01, 0x10, 0xa0, 0xe3, 0x01, 0x00, 0x80, 0xe0, 0xfe, 0xff, 0xff, 0xea };
    var core = try @import("../core.zig").Core.init(.gba, &rom);
    var dbg = Debugger.init(&core);
    var stub = GdbStub.init(&dbg);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    // Malformed add packets reply E01 and install nothing: a continue with a
    // 100-step budget finds no breakpoint and produces no stop reply.
    for ([_][]const u8{ "Z0,800000cjunk", "Z0,800000c,2junk", "Z0,800000c,", "Z0,800000c,zz", "Z0,800000c,,2", "Z0,800000c,2," }) |bad| {
        try stub.handle(testing.allocator, bad, &out);
        try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
    }
    try stub.handle(testing.allocator, "c", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try stub.poll(testing.allocator, &out, 100);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expect(stub.running);
    try stub.interrupt(testing.allocator, &out);
    try testing.expectEqualSlices(u8, "S02", payloadOf(&out));

    // A valid breakpoint is installed; malformed remove packets leave it in
    // place (the next continue still stops there) and a valid z0 removes it.
    try stub.handle(testing.allocator, "Z0,800000c,2", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    for ([_][]const u8{ "z0,800000cjunk", "z0,800000c,2junk", "z0,800000c,", "z0,800000c,zz", "z0,800000c,,2" }) |bad| {
        try stub.handle(testing.allocator, bad, &out);
        try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
    }
    try stub.handle(testing.allocator, "c", &out);
    try stub.poll(testing.allocator, &out, 100);
    try testing.expectEqualSlices(u8, "S05", payloadOf(&out));

    try stub.handle(testing.allocator, "z0,800000c,2", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "c", &out);
    try stub.poll(testing.allocator, &out, 100);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expect(stub.running);
    try stub.interrupt(testing.allocator, &out);
}

test "GDB frame codec validates checksums and skips escaped terminators" {
    const frame = try encodeFrame(testing.allocator, "qSupported");
    defer testing.allocator.free(frame);
    const decoded = decodeFrame(frame).?;
    try testing.expectEqualStrings("qSupported", decoded.payload);
    try testing.expectEqual(frame.len, decoded.consumed);
    var corrupt = frame;
    corrupt[1] ^= 1;
    try testing.expect(decodeFrame(corrupt) == null);
    try testing.expect(scanFrame(corrupt).?.valid == false);

    // `}` escapes the following byte; the escaped '#' is data, not the end.
    const binary_payload = "X02000000,2:}#";
    const bin = try encodeFrame(testing.allocator, binary_payload);
    defer testing.allocator.free(bin);
    try testing.expectEqualSlices(u8, binary_payload, decodeFrame(bin).?.payload);
    try testing.expectEqual(bin.len, decodeFrame(bin).?.consumed);

    // A non-hex checksum is a complete bad frame, not an incomplete one: it is
    // consumed so a transport can NAK/discard it instead of stalling the stream.
    const bad_hex = scanFrame("$p0#zz").?;
    try testing.expect(!bad_hex.valid);
    try testing.expectEqualStrings("p0", bad_hex.payload);
    try testing.expectEqual(@as(usize, 6), bad_hex.consumed);
    try testing.expect(scanFrame("$p0#z") == null); // second checksum byte still missing
    try testing.expect(decodeFrame("$p0#zz") == null);
}

test "GDB qSupported/no-ack, vCont, X writes and memory map" {
    const rom = [_]u8{ 0x2a, 0x00, 0xa0, 0xe3, 0x01, 0x10, 0xa0, 0xe3, 0x01, 0x00, 0x80, 0xe0, 0xfe, 0xff, 0xff, 0xea };
    var core = try @import("../core.zig").Core.init(.gba, &rom);
    var dbg = Debugger.init(&core);
    var stub = GdbStub.init(&dbg);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    // Raw stub (no transport): no no-ack advertising, but vCont/memory-map are live.
    try stub.handle(testing.allocator, "qSupported", &out);
    try testing.expect(std.mem.indexOf(u8, payloadOf(&out), "QStartNoAckMode") == null);
    try testing.expect(std.mem.indexOf(u8, payloadOf(&out), "vContSupported+") != null);
    try testing.expect(std.mem.indexOf(u8, payloadOf(&out), "qXfer:memory-map:read+") != null);
    try testing.expect(std.mem.indexOf(u8, payloadOf(&out), "qXfer:features:read+") != null);
    try testing.expect(std.mem.indexOf(u8, payloadOf(&out), "watch") == null);

    // TCP transport sets no_ack_supported before dispatching qSupported.
    stub.no_ack_supported = true;
    try stub.handle(testing.allocator, "qSupported", &out);
    try testing.expect(std.mem.indexOf(u8, payloadOf(&out), "QStartNoAckMode+") != null);
    try stub.handle(testing.allocator, "QStartNoAckMode", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try testing.expect(stub.no_ack_mode);

    try stub.handle(testing.allocator, "vCont?", &out);
    try testing.expectEqualSlices(u8, "vCont;c;s", payloadOf(&out));
    try stub.handle(testing.allocator, "vCont;t", &out);
    try testing.expectEqual(@as(usize, 0), payloadOf(&out).len);
    try stub.handle(testing.allocator, "vCont;s:1", &out);
    try testing.expectEqualSlices(u8, "S05", payloadOf(&out));
    try stub.handle(testing.allocator, "vCont;c:1", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expect(stub.running);
    try stub.interrupt(testing.allocator, &out);
    try testing.expectEqualSlices(u8, "S02", payloadOf(&out));
    try testing.expect(!stub.running);

    // X binary write: '#', '$', '}' and '*' must arrive escaped as } + byte^0x20.
    try stub.handle(testing.allocator, "X02000000,4:}\x03}\x04}]}\x0a", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "m02000000,4", &out);
    try testing.expectEqualSlices(u8, "23247d2a", payloadOf(&out));
    // A malformed X packet is rejected before any byte is written.
    try stub.handle(testing.allocator, "X02000000,4:ab", &out);
    try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
    try stub.handle(testing.allocator, "m02000000,4", &out);
    try testing.expectEqualSlices(u8, "23247d2a", payloadOf(&out));

    // Watchpoint packets Z2/Z3/Z4 set and remove; other types stay unsupported.
    try stub.handle(testing.allocator, "Z2,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "Z3,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "Z4,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try testing.expectEqual(@as(usize, 3), dbg.watchpointCount());
    try testing.expectEqual(Debugger.WatchpointKind.write, dbg.watchpointAt(0).?.kind);
    try testing.expectEqual(Debugger.WatchpointKind.read, dbg.watchpointAt(1).?.kind);
    try testing.expectEqual(Debugger.WatchpointKind.access, dbg.watchpointAt(2).?.kind);
    try stub.handle(testing.allocator, "z2,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "z3,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "z4,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try testing.expectEqual(@as(usize, 0), dbg.watchpointCount());
    // Removing an absent watchpoint still reports OK, like z0/z1.
    try stub.handle(testing.allocator, "z2,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    // Invalid lengths, addresses and packet shapes are rejected without installing.
    for ([_][]const u8{ "Z2,02000000,0", "Z2,02000000,21", "Z2,02000000", "Z2,02000000,4x", "Z2,ffffffff,4", "Z3,02000000,", "Z4,02000000,21" }) |bad| {
        try stub.handle(testing.allocator, bad, &out);
        try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
    }
    try testing.expectEqual(@as(usize, 0), dbg.watchpointCount());
    try stub.handle(testing.allocator, "Z5,02000000,4", &out);
    try testing.expectEqual(@as(usize, 0), payloadOf(&out).len);
    // The 16-entry watchpoint limit surfaces as E01; removal frees slots.
    for (0..Debugger.max_watchpoints) |i| {
        var packet: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&packet, "Z2,{x},4", .{@as(u32, 0x02000000) + @as(u32, @intCast(i))});
        try stub.handle(testing.allocator, text, &out);
        try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    }
    try stub.handle(testing.allocator, "Z2,02000020,4", &out);
    try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
    for (0..Debugger.max_watchpoints) |i| {
        var packet: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&packet, "z2,{x},4", .{@as(u32, 0x02000000) + @as(u32, @intCast(i))});
        try stub.handle(testing.allocator, text, &out);
        try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    }
    try testing.expectEqual(@as(usize, 0), dbg.watchpointCount());

    // Memory map: chunked reads use m/l markers; whole map contains all regions.
    try stub.handle(testing.allocator, "qXfer:memory-map:read::0,20", &out);
    const first = payloadOf(&out);
    try testing.expectEqual(@as(u8, 'm'), first[0]);
    try testing.expect(std.mem.startsWith(u8, first[1..], "<memory-map version=\"1.0\">"));
    try stub.handle(testing.allocator, "qXfer:memory-map:read::0,4000", &out);
    const whole = payloadOf(&out);
    try testing.expectEqual(@as(u8, 'l'), whole[0]);
    try testing.expect(std.mem.indexOf(u8, whole, "<memory type=\"ram\" start=\"0x02000000\" length=\"0x00040000\"/>") != null);
    try testing.expect(std.mem.indexOf(u8, whole, "<memory type=\"rom\" start=\"0x08000000\" length=\"0x02000000\"/>") != null);
    try testing.expect(std.mem.endsWith(u8, whole, "</memory-map>"));
    try stub.handle(testing.allocator, "qXfer:memory-map:read::4000,10", &out);
    try testing.expectEqualSlices(u8, "l", payloadOf(&out));
    try stub.handle(testing.allocator, "qXfer:features:read:target.xml:0,10", &out);
    try testing.expectEqual(@as(u8, 'm'), payloadOf(&out)[0]);

    try stub.handle(testing.allocator, "qfThreadInfo", &out);
    try testing.expectEqualSlices(u8, "m1", payloadOf(&out));
    try stub.handle(testing.allocator, "qsThreadInfo", &out);
    try testing.expectEqualSlices(u8, "l", payloadOf(&out));
    try stub.handle(testing.allocator, "qC", &out);
    try testing.expectEqualSlices(u8, "QC1", payloadOf(&out));
    try stub.handle(testing.allocator, "qAttached", &out);
    try testing.expectEqualSlices(u8, "1", payloadOf(&out));
    try stub.handle(testing.allocator, "qOffsets", &out);
    try testing.expectEqual(@as(usize, 0), payloadOf(&out).len);
}

test "GDB G, M and X packets validate fully before changing CPU or memory" {
    const Core = @import("../core.zig").Core;
    const rom = [_]u8{ 0x2a, 0x00, 0xa0, 0xe3, 0xfe, 0xff, 0xff, 0xea };
    var core = try Core.init(.gba, &rom);
    var dbg = Debugger.init(&core);
    var stub = GdbStub.init(&dbg);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    // `G` carries r0..r15 followed by CPSR, matching the `g` reply.
    var packet: [1 + 17 * 8]u8 = undefined;
    packet[0] = 'G';
    for (0..16) |reg| {
        _ = std.fmt.bufPrint(packet[1 + reg * 8 ..][0..8], "{x:0>8}", .{@as(u32, @intCast(reg + 1))}) catch unreachable;
    }
    _ = std.fmt.bufPrint(packet[1 + 16 * 8 ..][0..8], "{x:0>8}", .{@as(u32, 0x6000001f)}) catch unreachable;
    try stub.handle(testing.allocator, &packet, &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    for (0..16) |reg| try testing.expectEqual(@as(u32, @intCast(reg + 1)), core.gba.cpu.r[reg]);
    try testing.expectEqual(@as(u32, 0x6000001f), core.gba.cpu.cpsr);

    // A bad CPSR digit, a short packet or a trailing byte replies E01 and leaves
    // every register (including the ones that preceded the error) untouched.
    const saved_regs = core.gba.cpu.r;
    const saved_cpsr = core.gba.cpu.cpsr;
    var bad = packet;
    for (0..16) |reg| {
        _ = std.fmt.bufPrint(bad[1 + reg * 8 ..][0..8], "{x:0>8}", .{@as(u32, 0xdeadbeef)}) catch unreachable;
    }
    bad[bad.len - 1] = 'z';
    try stub.handle(testing.allocator, &bad, &out);
    try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
    try testing.expectEqualSlices(u32, &saved_regs, &core.gba.cpu.r);
    try testing.expectEqual(saved_cpsr, core.gba.cpu.cpsr);
    try stub.handle(testing.allocator, bad[0 .. 1 + 16 * 8], &out);
    try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
    try testing.expectEqualSlices(u32, &saved_regs, &core.gba.cpu.r);
    try testing.expectEqual(saved_cpsr, core.gba.cpu.cpsr);
    var long: [packet.len + 1]u8 = undefined;
    @memcpy(long[0..packet.len], &packet);
    long[packet.len] = '0';
    try stub.handle(testing.allocator, &long, &out);
    try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
    try testing.expectEqualSlices(u32, &saved_regs, &core.gba.cpu.r);
    try testing.expectEqual(saved_cpsr, core.gba.cpu.cpsr);

    // M decodes the whole hex payload before poking: a bad later nibble or a
    // short/long payload leaves the existing bytes intact.
    try stub.handle(testing.allocator, "M02000000,4:01020304", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    for ([_][]const u8{ "M02000000,4:0a0bzz0c", "M02000000,4:0a0b0c", "M02000000,2:abcdff", "M100000000,1:aa" }) |malformed| {
        try stub.handle(testing.allocator, malformed, &out);
        try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
        try stub.handle(testing.allocator, "m02000000,4", &out);
        try testing.expectEqualSlices(u8, "01020304", payloadOf(&out));
    }
    // X likewise rejects trailing bytes and an incomplete escape before poking.
    for ([_][]const u8{ "X02000000,1:Aaextra", "X02000000,1:}" }) |malformed| {
        try stub.handle(testing.allocator, malformed, &out);
        try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
        try stub.handle(testing.allocator, "m02000000,4", &out);
        try testing.expectEqualSlices(u8, "01020304", payloadOf(&out));
    }

    // Hex fields wider than 32 bits are rejected rather than wrapped, and
    // trailing junk on read/xfer arguments fails the request.
    for ([_][]const u8{ "p100000000", "p0junk", "P0=1junk", "m100000000,1", "m02000000,2zz", "Z2,100000000,4", "qXfer:memory-map:read::0g,10", "qXfer:memory-map:read::0,10x" }) |malformed| {
        try stub.handle(testing.allocator, malformed, &out);
        try testing.expectEqualSlices(u8, "E01", payloadOf(&out));
    }
}

test "GDB Z2/Z3/Z4 watchpoint stop replies use watch/rwatch/awatch" {
    const rom = [_]u8{
        0x2a, 0x00, 0xa0, 0xe3, // mov r0, #42
        0x02, 0x14, 0xa0, 0xe3, // mov r1, #0x02000000
        0x00, 0x00, 0x81, 0xe5, // str r0, [r1]
        0x00, 0x20, 0x91, 0xe5, // ldr r2, [r1]
        0xfe, 0xff, 0xff, 0xea, // b .
    };
    const Core = @import("../core.zig").Core;
    var core = try Core.init(.gba, &rom);
    var dbg = Debugger.init(&core);
    var stub = GdbStub.init(&dbg);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    // Write watchpoint (Z2): stops on `str` with T05watch:<addr>;.
    try stub.handle(testing.allocator, "Z2,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try testing.expectEqual(@as(usize, 1), dbg.watchpointCount());
    try testing.expectEqual(Debugger.WatchpointKind.write, dbg.watchpointAt(0).?.kind);
    try stub.handle(testing.allocator, "c", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try stub.poll(testing.allocator, &out, 100);
    try testing.expectEqualSlices(u8, "T05watch:02000000;", payloadOf(&out));
    try testing.expect(!stub.running);
    try stub.handle(testing.allocator, "p0", &out);
    try testing.expectEqualSlices(u8, "0000002a", payloadOf(&out));

    // z2 removes the write watchpoint: continuing over the loop no longer stops.
    try stub.handle(testing.allocator, "z2,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "c", &out);
    try stub.poll(testing.allocator, &out, 50);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expect(stub.running);
    try stub.interrupt(testing.allocator, &out);
    try testing.expectEqualSlices(u8, "S02", payloadOf(&out));

    // Read watchpoint (Z3): the `str` does not stop; the `ldr` does.
    core = try Core.init(.gba, &rom);
    dbg = Debugger.init(&core);
    stub = GdbStub.init(&dbg);
    try stub.handle(testing.allocator, "Z3,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "c", &out);
    try stub.poll(testing.allocator, &out, 100);
    try testing.expectEqualSlices(u8, "T05rwatch:02000000;", payloadOf(&out));
    try testing.expect(dbg.watch_hit_kind.? == .read);

    // Access watchpoint (Z4): the first access is the write.
    core = try Core.init(.gba, &rom);
    dbg = Debugger.init(&core);
    stub = GdbStub.init(&dbg);
    try stub.handle(testing.allocator, "Z4,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "c", &out);
    try stub.poll(testing.allocator, &out, 100);
    try testing.expectEqualSlices(u8, "T05awatch:02000000;", payloadOf(&out));
    try testing.expect(dbg.watch_hit_kind.? == .access);

    // A watchpoint range in the middle of a word access reports the first
    // touched byte, and addresses are lowercase hex without leading zeros.
    core = try Core.init(.gba, &rom);
    dbg = Debugger.init(&core);
    stub = GdbStub.init(&dbg);
    try stub.handle(testing.allocator, "Z2,02000002,2", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "c", &out);
    try stub.poll(testing.allocator, &out, 100);
    try testing.expectEqualSlices(u8, "T05watch:02000002;", payloadOf(&out));

    // z3 removes the read watchpoint: after the stop at `ldr`, continuing over
    // the loop no longer stops. Removing it twice still returns OK.
    core = try Core.init(.gba, &rom);
    dbg = Debugger.init(&core);
    stub = GdbStub.init(&dbg);
    try stub.handle(testing.allocator, "Z3,02000000,4", &out);
    try stub.handle(testing.allocator, "c", &out);
    try stub.poll(testing.allocator, &out, 100);
    try testing.expectEqualSlices(u8, "T05rwatch:02000000;", payloadOf(&out));
    try stub.handle(testing.allocator, "z3,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "z3,02000000,4", &out);
    try testing.expectEqualSlices(u8, "OK", payloadOf(&out));
    try stub.handle(testing.allocator, "c", &out);
    try stub.poll(testing.allocator, &out, 50);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expect(stub.running);
    try stub.interrupt(testing.allocator, &out);
}

const TestClient = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    err: ?anyerror = null,
};

fn testClientWrite(io: std.Io, stream: std.Io.net.Stream, bytes: []const u8) !void {
    var remaining = bytes;
    while (remaining.len > 0) {
        // `data` must contain at least one slice (Windows netWrite indexes it).
        const result = try io.operate(.{ .net_write = .{
            .socket_handle = stream.socket.handle,
            .header = remaining,
            .data = &.{""},
            .splat = 0,
            .control = &.{},
        } });
        const n = try result.net_write;
        if (n == 0) return error.ConnectionResetByPeer;
        remaining = remaining[n..];
    }
}

fn testClientSendFrame(io: std.Io, stream: std.Io.net.Stream, payload: []const u8) !void {
    var buf: [16384]u8 = undefined;
    buf[0] = '$';
    @memcpy(buf[1..][0..payload.len], payload);
    var sum: u8 = 0;
    for (payload) |b| sum +%= b;
    const tail = 1 + payload.len;
    buf[tail] = '#';
    buf[tail + 1] = hexChar(@truncate(sum >> 4));
    buf[tail + 2] = hexChar(@truncate(sum & 15));
    try testClientWrite(io, stream, buf[0 .. tail + 3]);
}

/// Reads bytes until one valid frame is assembled, skipping ACK/NAK bytes in
/// front. Returns the payload slice of `raw` (which is overwritten per call).
fn testClientReadFrame(io: std.Io, stream: std.Io.net.Stream, raw: []u8, acks: *usize) ![]const u8 {
    var n: usize = 0;
    var leading: usize = 0;
    while (true) {
        var ch: [1]u8 = undefined;
        var iovecs: [1][]u8 = .{&ch};
        const got = try stream.read(io, &iovecs);
        if (got == 0) return error.EndOfStream;
        const b = ch[0];
        if (n == 0) {
            if (b == '+' or b == '-') {
                leading += 1;
                continue;
            }
            if (b != '$') continue;
        }
        if (n >= raw.len) return error.FrameTooLong;
        raw[n] = b;
        n += 1;
        if (n >= 4) {
            if (decodeFrame(raw[0..n])) |decoded| {
                acks.* = leading;
                return decoded.payload;
            }
            // A '#' followed by two checksum digits that does not decode means
            // the server sent a corrupt frame; don't wait for more bytes.
            var i: usize = 1;
            while (i < n) : (i += 1) {
                if (raw[i] == '}') {
                    i += 1;
                    continue;
                }
                if (raw[i] == '#') break;
            }
            if (i + 2 < n) return error.BadServerChecksum;
        }
    }
}

fn testClientWorker(ctx: *TestClient) void {
    testClientRun(ctx) catch |err| {
        ctx.err = err;
    };
    ctx.stream.close(ctx.io);
}

fn testClientRun(ctx: *TestClient) !void {
    const io = ctx.io;
    const stream = ctx.stream;
    var raw: [16384]u8 = undefined;
    var acks: usize = 0;

    // Plain ACK mode handshake first.
    try testClientSendFrame(io, stream, "qSupported:multiprocess+;swbreak+;hwbreak+");
    var reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqual(@as(usize, 1), acks);
    try testing.expect(std.mem.indexOf(u8, reply, "QStartNoAckMode+") != null);
    try testing.expect(std.mem.indexOf(u8, reply, "vContSupported+") != null);
    try testing.expect(std.mem.indexOf(u8, reply, "qXfer:memory-map:read+") != null);

    // A bad checksum in ACK mode gets NAKed; resending the same request then succeeds.
    // (Once no-ack mode is active the server drops bad frames silently: no NAK.)
    var bad = [_]u8{ '$', 'p', '0', '#', '0', '0' };
    try testClientWrite(io, stream, &bad);
    var ch: [1]u8 = undefined;
    var ch_iov: [1][]u8 = .{&ch};
    const got = try stream.read(io, &ch_iov);
    try testing.expectEqual(@as(usize, 1), got);
    try testing.expectEqual(@as(u8, '-'), ch[0]);
    try testClientSendFrame(io, stream, "p0");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqual(@as(usize, 1), acks);
    try testing.expectEqualStrings("00000000", reply);

    // No-ack handshake: the server ACKs the command, replies OK, then goes quiet.
    try testClientSendFrame(io, stream, "QStartNoAckMode");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqual(@as(usize, 1), acks);
    try testing.expectEqualStrings("OK", reply);

    try testClientSendFrame(io, stream, "vCont?");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqual(@as(usize, 0), acks);
    try testing.expectEqualStrings("vCont;c;s", reply);

    try testClientSendFrame(io, stream, "Z0,8000004,2");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqualStrings("OK", reply);

    // Continue: the pump steps the target until the breakpoint at 0x08000004.
    try testClientSendFrame(io, stream, "vCont;c:1");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqualStrings("S05", reply);

    try testClientSendFrame(io, stream, "p0");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqualStrings("0000002a", reply);

    // Binary write with escaped bytes, then read it back.
    try testClientSendFrame(io, stream, "X02000000,4:}\x03}\x04}]}\x0a");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqualStrings("OK", reply);
    try testClientSendFrame(io, stream, "m02000000,4");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqualStrings("23247d2a", reply);

    try testClientSendFrame(io, stream, "vCont;s:1");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqualStrings("S05", reply);

    try testClientSendFrame(io, stream, "qXfer:memory-map:read::0,4000");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expect(reply.len > 20 and reply[0] == 'l');
    try testing.expect(std.mem.indexOf(u8, reply, "<memory type=\"ram\" start=\"0x02000000\" length=\"0x00040000\"/>") != null);
    try testing.expect(std.mem.endsWith(u8, reply, "</memory-map>"));

    // Detach: OK reply, then the server closes the connection cleanly.
    try testClientSendFrame(io, stream, "D");
    reply = try testClientReadFrame(io, stream, &raw, &acks);
    try testing.expectEqualStrings("OK", reply);
}

test "GDB TCP server loopback handshake, no-ack, vCont, X and memory map" {
    const io = testing.io;
    var server = try Server.init(testing.allocator, io, 0);
    defer server.deinit();
    try testing.expect(server.port() != 0);

    const rom = [_]u8{ 0x2a, 0x00, 0xa0, 0xe3, 0x01, 0x10, 0xa0, 0xe3, 0x01, 0x00, 0x80, 0xe0, 0xfe, 0xff, 0xff, 0xea };
    var core = try @import("../core.zig").Core.init(.gba, &rom);
    var dbg = Debugger.init(&core);
    var stub = GdbStub.init(&dbg);

    const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(server.port()) };
    const stream = try address.connect(io, .{ .mode = .stream });
    var client: TestClient = .{ .io = io, .stream = stream };
    const client_thread = try std.Thread.spawn(.{}, testClientWorker, .{&client});
    var joined = false;
    defer if (!joined) client_thread.join();

    try server.accept();
    var result: Server.PumpResult = .idle;
    var iterations: usize = 0;
    while (iterations < 200_000) : (iterations += 1) {
        result = try server.pump(&stub, 50);
        if (result == .disconnected) break;
        if (result != .running) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try testing.expectEqual(Server.PumpResult.disconnected, result);
    client_thread.join();
    joined = true;
    if (client.err) |err| {
        std.debug.print("GDB test client failed: {s}\n", .{@errorName(err)});
        return err;
    }
}

test {
    _ = Server;
}
