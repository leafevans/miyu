// SPDX-License-Identifier: MPL-2.0
//! TCP transport and packet pump for the GDB RSP stub in `gdb_stub.zig`.
//!
//! `Server` listens on loopback by default and accepts one client at a time.
//! A dedicated reader thread performs blocking socket reads into a bounded
//! in-memory buffer, so `pump(stub, budget)` never blocks the emulation loop
//! waiting for GDB input. While the stub is running, `pump` advances the
//! target by up to `budget` debugger steps and sends a stop reply when one
//! occurs; while it is stopped, `pump` only services RSP traffic.
//!
//! Suggested CLI wiring (GBA only):
//!     var server = try miyu.Gdb.Server.init(arena, init.io, port);
//!     defer server.deinit();
//!     var dbg = miyu.Debugger.init(core);
//!     var stub = miyu.Gdb.GdbStub.init(&dbg);
//!     try server.accept(); // blocking: waits for the one GDB client
//!     while (true) {
//!         const r = try server.pump(&stub, 200_000);
//!         if (r == .disconnected) break; // client gone; resume normal run
//!         if (r == .paused) std.Io.sleep(init.io, .fromMilliseconds(1), .awake) catch {};
//!     }
//! `pump` returns `.idle` when no client was accepted, so it is also safe to
//! call from a normal run loop. Before the first client connects `accept()`
//! blocks by design (GDB attaches before the first instruction is retired);
//! after a disconnect the listener stays open and `accept()` may be called
//! again for a new session, or the CLI can leave debug mode.
//!
//! This module intentionally does not import `gdb_stub.zig`: `pump` is generic over
//! the stub and only needs `running`, `no_ack_supported`, `no_ack_mode`,
//! `handle(allocator, payload, *ArrayList(u8))`, `poll(allocator, *ArrayList(u8), budget)`
//! and `interrupt(allocator, *ArrayList(u8))`.
const std = @import("std");

/// RSP transport: a loopback TCP listener with one client at a time, a
/// background reader thread and a framed reply buffer. Calls are non-blocking
/// once a client is attached; see `pump` for the emulation-loop contract.
pub const Server = struct {
    const io_buffer_size = 32 * 1024;
    const read_chunk_size = 4096;
    const max_rx = 64 * 1024;

    allocator: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    client: ?std.Io.net.Stream = null,
    io_state: ?*IoState = null,
    reader_thread: ?std.Thread = null,
    /// Bytes read from the client but not yet consumed by the frame scanner.
    rx: std.ArrayList(u8) = .empty,
    /// Scratch reply buffer handed to the stub (also used for stop replies).
    tx: std.ArrayList(u8) = .empty,
    /// Last framed reply, resent when the client answers `-` (bad checksum)
    /// in acknowledged mode.
    last_reply: std.ArrayList(u8) = .empty,
    fresh_connection: bool = false,
    detach_after_reply: bool = false,
    remote_closed: bool = false,

    /// Outcome of one `pump` call; see each value for what was serviced.
    pub const PumpResult = enum {
        /// No client is connected; nothing was read or stepped.
        idle,
        /// Client connected and target stopped: only RSP traffic was serviced.
        paused,
        /// Client connected and target running: `budget` steps were attempted.
        running,
        /// The client disconnected (EOF, write error or detach) and was cleaned up.
        disconnected,
    };

    const IoState = struct {
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        stop: bool = false,
        eof: bool = false,
        buf: [io_buffer_size]u8 = undefined,
        len: usize = 0,
    };

    /// Listens on 127.0.0.1:`listen_port`. Port 0 picks an ephemeral port
    /// (query it with `port()`). Address reuse is enabled so a quick restart
    /// can bind the same port.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, listen_port: u16) !Server {
        return initOn(allocator, io, "127.0.0.1", listen_port);
    }

    /// Like `init` with an explicit IP literal or `"localhost"` as the bind host.
    pub fn initOn(allocator: std.mem.Allocator, io: std.Io, host: []const u8, listen_port: u16) !Server {
        const address: std.Io.net.IpAddress = if (std.ascii.eqlIgnoreCase(host, "localhost"))
            .{ .ip4 = std.Io.net.Ip4Address.loopback(listen_port) }
        else
            try std.Io.net.IpAddress.resolve(io, host, listen_port);
        var listener = try address.listen(io, .{ .reuse_address = true, .kernel_backlog = 1 });
        errdefer listener.deinit(io);
        return .{ .allocator = allocator, .io = io, .listener = listener };
    }

    /// Actual bound port (useful when `init` was called with port 0).
    pub fn port(self: *const Server) u16 {
        return self.listener.socket.address.getPort();
    }

    /// Stops listening, closes any client and joins the reader thread.
    pub fn deinit(self: *Server) void {
        self.dropClient();
        self.listener.deinit(self.io);
        self.rx.deinit(self.allocator);
        self.tx.deinit(self.allocator);
        self.last_reply.deinit(self.allocator);
    }

    /// Blocks until a GDB client connects. Until then no emulation runs under
    /// the debugger, which is the usual GDB attach semantics. Returns
    /// `error.AlreadyConnected` if a client is already attached.
    pub fn accept(self: *Server) !void {
        if (self.client != null) return error.AlreadyConnected;
        const stream = try self.listener.accept(self.io);
        const state = self.allocator.create(IoState) catch |err| {
            stream.close(self.io);
            return err;
        };
        state.* = .{};
        const thread = std.Thread.spawn(.{}, readerLoop, .{ state, self.io, stream }) catch |err| {
            self.allocator.destroy(state);
            stream.close(self.io);
            return err;
        };
        self.client = stream;
        self.io_state = state;
        self.reader_thread = thread;
        self.fresh_connection = true;
        self.detach_after_reply = false;
        self.remote_closed = false;
        self.rx.clearRetainingCapacity();
        self.last_reply.clearRetainingCapacity();
    }

    /// Services RSP traffic and, while the stub is running, advances the target
    /// by up to `budget` steps. Never blocks waiting for the client: reads are
    /// done by the reader thread. Returns promptly; call it from the CLI loop.
    ///
    /// When the target is paused at the GDB prompt `.paused` is returned, so a
    /// CLI that wants to avoid spinning can sleep briefly (for example 1 ms)
    /// before calling again. `.running` means progress was made. Disconnects
    /// are reported as `.disconnected` after cleanup, not as errors.
    pub fn pump(self: *Server, stub: anytype, budget: usize) !PumpResult {
        if (self.client == null) return .idle;
        if (self.fresh_connection) {
            self.fresh_connection = false;
            // A new session starts stopped, in ACK mode, with no-ack advertised.
            stub.running = false;
            stub.no_ack_mode = false;
            stub.no_ack_supported = true;
            self.rx.clearRetainingCapacity();
            self.last_reply.clearRetainingCapacity();
        }
        try self.drainInput();
        if (self.rx.items.len > max_rx) {
            self.dropClient();
            return .disconnected;
        }
        const still_connected = try self.processInput(stub);
        if (!still_connected or self.detach_after_reply) {
            self.dropClient();
            return .disconnected;
        }
        if (self.remote_closed) {
            self.dropClient();
            return .disconnected;
        }
        if (stub.running) {
            self.tx.clearRetainingCapacity();
            try stub.poll(self.allocator, &self.tx, budget);
            if (self.tx.items.len > 0) {
                if (!try self.rememberAndSend(self.tx.items)) {
                    self.dropClient();
                    return .disconnected;
                }
            }
        }
        if (self.detach_after_reply or self.remote_closed) {
            self.dropClient();
            return .disconnected;
        }
        return if (stub.running) .running else .paused;
    }

    /// Asks the running target to stop (for a CLI that drives emulation itself
    /// while a client is attached). Sends `S02` and clears running. The normal
    /// `pump` path handles GDB's raw 0x03 interrupt byte on its own.
    pub fn interrupt(self: *Server, stub: anytype) !void {
        if (self.client == null or !stub.running) return;
        self.tx.clearRetainingCapacity();
        try stub.interrupt(self.allocator, &self.tx);
        if (self.tx.items.len > 0) {
            if (!try self.rememberAndSend(self.tx.items)) self.dropClient();
        }
    }

    fn drainInput(self: *Server) !void {
        const state = self.io_state orelse return;
        state.mutex.lockUncancelable(self.io);
        defer state.mutex.unlock(self.io);
        if (state.len > 0) {
            try self.rx.appendSlice(self.allocator, state.buf[0..state.len]);
            state.len = 0;
            state.cond.signal(self.io);
        }
        if (state.eof) self.remote_closed = true;
    }

    fn rememberAndSend(self: *Server, bytes: []const u8) !bool {
        self.last_reply.clearRetainingCapacity();
        try self.last_reply.appendSlice(self.allocator, bytes);
        return self.sendAll(bytes);
    }

    /// Writes all bytes; false means the connection failed and the caller must
    /// drop the client. Only the main thread writes.
    fn sendAll(self: *Server, bytes: []const u8) bool {
        const stream = self.client orelse return false;
        var remaining = bytes;
        while (remaining.len > 0) {
            // std.Io's Windows netWrite path indexes `data[len - 1]`, so the
            // slice list must never be empty; the payload rides in `header`.
            const result = self.io.operate(.{ .net_write = .{
                .socket_handle = stream.socket.handle,
                .header = remaining,
                .data = &.{""},
                .splat = 0,
                .control = &.{},
            } }) catch return false;
            const n = result.net_write catch return false;
            if (n == 0) return false;
            remaining = remaining[n..];
        }
        return true;
    }

    fn processInput(self: *Server, stub: anytype) !bool {
        var offset: usize = 0;
        while (offset < self.rx.items.len) {
            const b = self.rx.items[offset];
            if (b == '+') {
                // ACK for a previous reply; nothing to do (we resend on `-` only).
                offset += 1;
                continue;
            }
            if (b == '-') {
                offset += 1;
                if (!stub.no_ack_mode and self.last_reply.items.len > 0) {
                    if (!self.sendAll(self.last_reply.items)) return false;
                }
                continue;
            }
            if (b == 0x03) {
                // GDB's out-of-band interrupt; valid even while running.
                offset += 1;
                if (stub.running) {
                    self.tx.clearRetainingCapacity();
                    try stub.interrupt(self.allocator, &self.tx);
                    if (self.tx.items.len > 0 and !try self.rememberAndSend(self.tx.items)) return false;
                }
                continue;
            }
            if (b != '$') {
                offset += 1;
                continue;
            }
            const frame = scanFrame(self.rx.items[offset..]) orelse break; // incomplete: wait
            offset += frame.consumed;
            if (!frame.valid) {
                if (!stub.no_ack_mode and !self.sendAll("-")) return false;
                continue;
            }
            if (!stub.no_ack_mode and !self.sendAll("+")) return false;
            self.tx.clearRetainingCapacity();
            try stub.handle(self.allocator, frame.payload, &self.tx);
            const detach = std.mem.eql(u8, frame.payload, "D") or
                std.mem.startsWith(u8, frame.payload, "D;") or
                std.mem.eql(u8, frame.payload, "k");
            if (self.tx.items.len > 0) {
                if (!try self.rememberAndSend(self.tx.items)) return false;
            }
            if (detach) {
                self.detach_after_reply = true;
                break;
            }
        }
        if (offset > 0) {
            const remain = self.rx.items.len - offset;
            std.mem.copyForwards(u8, self.rx.items[0..remain], self.rx.items[offset..]);
            self.rx.shrinkRetainingCapacity(remain);
        }
        return true;
    }

    fn dropClient(self: *Server) void {
        if (self.io_state) |state| {
            state.mutex.lockUncancelable(self.io);
            state.stop = true;
            state.cond.broadcast(self.io);
            state.mutex.unlock(self.io);
        }
        // Wake a reader blocked in recv (POSIX shutdown; Windows AFD disconnect).
        if (self.client) |stream| stream.shutdown(self.io, .both) catch {};
        if (self.reader_thread) |thread| {
            thread.join();
            self.reader_thread = null;
        }
        if (self.client) |stream| stream.close(self.io);
        if (self.io_state) |state| self.allocator.destroy(state);
        self.io_state = null;
        self.client = null;
        self.rx.clearRetainingCapacity();
        self.tx.clearRetainingCapacity();
        self.last_reply.clearRetainingCapacity();
        self.fresh_connection = false;
        self.detach_after_reply = false;
        self.remote_closed = false;
    }

    fn readerLoop(state: *IoState, io: std.Io, stream: std.Io.net.Stream) void {
        var chunk: [read_chunk_size]u8 = undefined;
        var iovecs: [1][]u8 = .{&chunk};
        while (true) {
            const n = stream.read(io, &iovecs) catch {
                state.mutex.lockUncancelable(io);
                state.eof = true;
                state.cond.broadcast(io);
                state.mutex.unlock(io);
                return;
            };
            if (n == 0) {
                state.mutex.lockUncancelable(io);
                state.eof = true;
                state.cond.broadcast(io);
                state.mutex.unlock(io);
                return;
            }
            var written: usize = 0;
            state.mutex.lockUncancelable(io);
            defer state.mutex.unlock(io);
            while (written < n) {
                while (state.len == state.buf.len and !state.stop) state.cond.waitUncancelable(io, &state.mutex);
                if (state.stop) return;
                const take = @min(n - written, state.buf.len - state.len);
                @memcpy(state.buf[state.len..][0..take], chunk[written..][0..take]);
                state.len += take;
                written += take;
            }
        }
    }
};

fn digit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

const Frame = struct { payload: []const u8, consumed: usize, valid: bool };

/// Streaming RSP frame scanner used by the server. Escaped bytes (`}` followed
/// by any byte) cannot terminate a frame; the checksum covers them verbatim.
/// Returns null when more bytes are needed.
fn scanFrame(bytes: []const u8) ?Frame {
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
    // Both checksum bytes are present: a non-hex checksum marks a complete
    // bad frame instead of looking like an incomplete one forever.
    const hi = digit(bytes[i + 1]) orelse return .{ .payload = bytes[1..i], .consumed = i + 3, .valid = false };
    const lo = digit(bytes[i + 2]) orelse return .{ .payload = bytes[1..i], .consumed = i + 3, .valid = false };
    var sum: u8 = 0;
    for (bytes[1..i]) |byte| sum +%= byte;
    return .{ .payload = bytes[1..i], .consumed = i + 3, .valid = sum == ((hi << 4) | lo) };
}

fn testEncode(payload: []const u8, out: []u8) []const u8 {
    out[0] = '$';
    @memcpy(out[1..][0..payload.len], payload);
    var sum: u8 = 0;
    for (payload) |b| sum +%= b;
    const tail = 1 + payload.len;
    out[tail] = '#';
    out[tail + 1] = "0123456789abcdef"[sum >> 4];
    out[tail + 2] = "0123456789abcdef"[sum & 15];
    return out[0 .. tail + 3];
}

test "server frame scanner waits for complete frames and handles escapes" {
    const testing = std.testing;
    var buf: [64]u8 = undefined;
    const frame = testEncode("qSupported", &buf);
    try testing.expect(scanFrame(frame[0 .. frame.len - 1]) == null);
    const scanned = scanFrame(frame).?;
    try testing.expect(scanned.valid);
    try testing.expectEqualStrings("qSupported", scanned.payload);
    try testing.expectEqual(frame.len, scanned.consumed);

    // Escaped '#' inside binary data does not terminate the frame.
    const bin = testEncode("X0,2:}#", &buf);
    const bin_scanned = scanFrame(bin).?;
    try testing.expect(bin_scanned.valid);
    try testing.expectEqualSlices(u8, "X0,2:}#", bin_scanned.payload);
    try testing.expectEqual(bin.len, bin_scanned.consumed);

    // Bad checksum: same consumed length, valid == false so the pump can NAK.
    var bad = buf;
    bad[1] ^= 1;
    const bad_scanned = scanFrame(bad[0..bin.len]).?;
    try testing.expect(!bad_scanned.valid);
    try testing.expectEqual(bin.len, bad_scanned.consumed);

    // Non-hex checksum bytes still form a complete bad frame (not "wait for
    // more data"), so the pump can NAK it and continue with the next packet.
    const nonhex = scanFrame("$p0#zz").?;
    try testing.expect(!nonhex.valid);
    try testing.expectEqualStrings("p0", nonhex.payload);
    try testing.expectEqual(@as(usize, 6), nonhex.consumed);
    try testing.expect(scanFrame("$p0#z") == null);
}
