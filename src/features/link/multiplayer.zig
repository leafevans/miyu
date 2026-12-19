// SPDX-License-Identifier: MPL-2.0
//! Instruction-interleaved GBA multiplayer cable for two to four machines. Port
//! zero supplies the clock, and every port borrows its core until disconnect.
//! Received slots are published only after all machines pass the deadline.
const std = @import("std");
const core_module = @import("../../core.zig");
const Core = core_module.Core;
const Frame = core_module.Frame;
const Self = @This();

ports: [4]*Core,
state: State,

/// Scheduler state for a cable, saved and restored with the Core snapshots.
pub const State = struct {
    /// Number of connected ports, from 2 to 4.
    count: usize,
    /// True for GBA. A cable mixing this state with GB cores is rejected.
    gba: bool = true,
    /// Per-port elapsed clock units (GBA T-cycles or GB dots), indexed by player.
    elapsed: [4]u64 = @splat(0),
    /// Elapsed-cycle deadline set by runCycles.
    target: u64 = 0,
    /// In-flight transfer, when one has started and not yet completed.
    transfer: Transfer = .{},

    /// Check that the state fits `count` ports for the platform selected by
    /// `gba` and that its clocks differ by at most 255 units. Return
    /// `error.InvalidLinkState` when the port count, platform or timeline
    /// doesn't match.
    pub fn validate(self: State, count: usize, gba: bool) !void {
        // Reject impossible port counts before slicing `elapsed`; host-supplied
        // link state used to panic here instead of returning the documented error.
        if (count < 2 or count > 4 or self.count != count or self.gba != gba) return error.InvalidLinkState;
        const oldest = std.mem.min(u64, self.elapsed[0..count]);
        for (self.elapsed[0..count]) |time| {
            if (time - oldest > 255) return error.InvalidLinkState;
        }
        if (self.target > oldest or oldest - self.target > 255) return error.InvalidLinkState;
        if (self.transfer.deadline) |deadline| {
            if (!gba or deadline <= oldest or deadline - oldest > 125829 + 255) return error.InvalidLinkState;
        }
    }
};

// Transfer periods in GBA T-cycles, indexed by SIOCNT baud rate and player
// count minus two.
const transfer_periods = [4][3]u32{
    .{ 63427, 94884, 125829 },
    .{ 16241, 24104, 31457 },
    .{ 10998, 16241, 20972 },
    .{ 5755, 8376, 10486 },
};

/// Completed transfer slots and the deadline that gates their publication.
pub const Transfer = struct {
    /// Elapsed cycles at which the in-flight transfer completes; null when idle.
    deadline: ?u64 = null,
    /// Two bytes per port in player order; unused slots stay 0xFF.
    data: [8]u8 = @splat(0xff),

    /// Recomputes link pins and control bits, starts a multiplayer transfer once
    /// every port is ready, and publishes receive slots after all deadlines pass.
    pub fn sync(self: *Transfer, ports: []const *Core, elapsed: []const u64) void {
        // A cable has two to four players; ignore a malformed slice instead of
        // indexing the period table or `elapsed` out of bounds.
        if (ports.len < 2 or ports.len > 4 or elapsed.len < ports.len) {
            self.deadline = null;
            return;
        }
        const host = &ports[0].gba.bus.sio;
        const ready = for (ports) |port| {
            const s = &port.gba.bus.sio;
            if (s.rcnt & 0x80 != 0 or s.config & 0x30 != 0x20) break false;
        } else true;

        if (!ready or host.control & 0x80 == 0) {
            self.deadline = null;
        } else if (self.deadline == null) {
            self.deadline = elapsed[0] + transfer_periods[host.control & 3][ports.len - 2];
            self.data = @splat(0xff);
            for (ports, 0..) |port, i| {
                const s = &port.gba.bus.sio;
                self.data[i * 2 ..][0..2].* = s.send;
                s.multi = @splat(0xff);
            }
        }

        // Publish only after every machine crosses the deadline.
        const publish = if (self.deadline) |deadline| std.mem.min(u64, elapsed) >= deadline else false;
        if (publish) self.deadline = null;
        for (ports, 0..) |port, i| {
            const bus = &port.gba.bus;
            const s = &bus.sio;
            s.linked = s.rcnt & 0x80 == 0 and s.config & 0x30 == 0x20;
            if (s.config & 0x30 != 0x20) continue;
            const role: u8 = if (i == 0) 0 else @intCast(i * 16 + 4);
            s.control = (s.control & 3) | role;
            if (ready) s.control |= 8;
            if (self.deadline != null) s.control |= 0x80;
            if (publish) {
                s.multi = self.data;
                if (s.config & 0x40 != 0) bus.io[0x202] |= 0x80;
            }
        }
    }
};

/// Borrows two to four distinct GBA cores in player order until disconnect.
/// Returns `error.InvalidLinkPorts` for a count outside 2..4, a non-GBA core or a
/// duplicate port.
pub fn init(ports: []const *Core) !Self {
    if (ports.len < 2 or ports.len > 4) return error.InvalidLinkPorts;
    var self: Self = .{ .ports = @splat(ports[0]), .state = .{ .count = ports.len } };
    for (ports, 0..) |port, i| {
        if (port.* != .gba) return error.InvalidLinkPorts;
        for (ports[0..i]) |prior| if (prior == port) return error.InvalidLinkPorts;
        self.ports[i] = port;
    }
    self.syncPins();
    return self;
}

/// Detaches the borrowed ports and invalidates this object. SIO registers fall
/// back to standalone behavior.
pub fn disconnect(self: *Self) void {
    for (self.ports[0..self.state.count]) |port| {
        const s = &port.gba.bus.sio;
        s.linked = false;
        if (s.config & 0x30 == 0x20) s.control &= 3;
    }
    self.* = undefined;
}

/// Returns the scheduler state only; save each Core separately and restore them
/// in the same port order.
pub fn saveState(self: *const Self) State {
    return self.state;
}

/// Restores a schedule captured by saveState. Returns `error.InvalidLinkState`
/// when the state was taken for a different port count or an impossible timeline.
pub fn loadState(self: *Self, state: State) !void {
    try state.validate(self.state.count, true);
    self.state = state;
}

fn syncPins(self: *Self) void {
    const n = self.state.count;
    self.state.transfer.sync(self.ports[0..n], self.state.elapsed[0..n]);
}

/// Index of the least advanced port, breaking ties in player order.
fn leastAdvancedPort(self: *const Self) usize {
    return std.mem.indexOfMin(u64, self.state.elapsed[0..self.state.count]);
}

fn advancePort(self: *Self, port_index: usize) !void {
    self.state.elapsed[port_index] += try self.ports[port_index].step();
    self.syncPins();
}

/// Runs the least advanced port by one step, breaking ties in port order, then
/// sets the target to the new minimum.
pub fn step(self: *Self) !void {
    self.syncPins();
    try self.advancePort(self.leastAdvancedPort());
    self.state.target = self.state.elapsed[self.leastAdvancedPort()];
}

/// Advances ports in least-elapsed order until the least advanced one reaches
/// target cycles. Cycle counts are GBA T-cycles returned by Core.step.
pub fn runCycles(self: *Self, cycles: u64) !void {
    self.syncPins();
    self.state.target += cycles;
    while (true) {
        const port_index = self.leastAdvancedPort();
        if (self.state.elapsed[port_index] >= self.state.target) return;
        try self.advancePort(port_index);
    }
}

/// Runs to the next frame boundary and returns one frame per connected port.
/// Unused entries are null; pixels are borrowed until the port steps again.
pub fn runFrame(self: *Self) ![4]?Frame {
    try self.runCycles(280896 - self.state.target % 280896);
    var frames: [4]?Frame = @splat(null);
    for (self.ports[0..self.state.count], 0..) |port, i| frames[i] = port.frame();
    return frames;
}

const testing = std.testing;

fn setup(ports: []*Core) !void {
    for (ports, 0..) |*slot, i| {
        slot.* = try testing.allocator.create(Core);
        const core = slot.*;
        core.* = try .init(.gba, &.{ 0xfe, 0xff, 0xff, 0xea });
        core.gba.bus.write16(0x04000134, 0);
        core.gba.bus.write16(0x04000128, if (i % 2 == 0) 0x6003 else 0x2003);
        core.gba.bus.write16(0x0400012a, @intCast(0x4000 + i));
    }
}

test "local cable: GBA multiplayer role, timing, missing slots and IRQ" {
    var ports: [4]*Core = undefined;
    try setup(&ports);
    defer for (ports) |p| testing.allocator.destroy(p);
    try testing.expectError(error.InvalidLinkPorts, init(ports[0..1]));
    try testing.expectError(error.InvalidLinkPorts, init(&.{ ports[0], ports[0] }));
    for (2..5, [_]u64{ 5755, 8376, 10486 }) |n, duration| {
        var link = try init(ports[0..n]);
        defer link.disconnect();
        ports[1].gba.bus.write8(0x04000128, 0x83);
        try link.step();
        try testing.expectEqual(null, link.state.transfer.deadline);
        const start = link.state.elapsed[0];
        ports[0].gba.bus.write8(0x04000128, 0x83);
        try link.runCycles(duration - 100);
        try testing.expectEqual(start + duration, link.state.transfer.deadline.?);
        for (ports[0..n], 0..) |p, i| {
            const role: u8 = if (i == 0) 0 else @intCast(i * 16 + 4);
            try testing.expectEqual(0x8b | role, p.gba.bus.read8(0x04000128));
            try testing.expectEqual(0xffffffff, p.gba.bus.read32(0x04000120));
        }
        try link.runCycles(200);
        for (ports[0..n], 0..) |p, i| {
            for (0..4) |j| {
                const value: u16 = if (j < n) @intCast(0x4000 + j) else 0xffff;
                try testing.expectEqual(value, p.gba.bus.read16(@intCast(0x04000120 + 2 * j)));
            }
            try testing.expectEqual(@as(u8, if (i % 2 == 0) 0x80 else 0), p.gba.bus.io[0x202] & 0x80);
            p.gba.bus.write16(0x04000202, 0x80);
        }
    }
}

test "link state validation rejects impossible port counts without panicking" {
    // `State` is public serialized state: malformed port counts must return
    // InvalidLinkState rather than slicing `elapsed` out of bounds or calling
    // min on an empty slice.
    const zero: State = .{ .count = 0, .gba = true };
    try testing.expectError(error.InvalidLinkState, zero.validate(0, true));
    const five: State = .{ .count = 5, .gba = true };
    try testing.expectError(error.InvalidLinkState, five.validate(5, true));
    try testing.expectError(error.InvalidLinkState, zero.validate(2, true));
    var transfer: Transfer = .{};
    var one_port: [1]*Core = .{undefined};
    var elapsed = [_]u64{0};
    transfer.sync(&one_port, &elapsed);
    try testing.expectEqual(@as(?u64, null), transfer.deadline);
}

test "local cable: replay a three-player in-flight snapshot" {
    var ports: [3]*Core = undefined;
    try setup(&ports);
    defer for (ports) |p| testing.allocator.destroy(p);
    var link = try init(&ports);
    defer link.disconnect();
    ports[0].gba.bus.write8(0x04000128, 0x83);
    try link.runCycles(1001);
    ports[2].gba.bus.write16(0x0400012a, 0xbeef);
    const saved = link.saveState();
    var bad = saved;
    bad.count = 2;
    try testing.expectError(error.InvalidLinkState, link.loadState(bad));
    try testing.expectEqualDeep(saved, link.saveState());
    var snapshots: [3][]u8 = undefined;
    for (ports, &snapshots) |p, *buf| buf.* = try p.saveState(testing.allocator);
    defer for (snapshots) |buf| testing.allocator.free(buf);
    try link.runCycles(7500);
    const result = link.saveState();
    for (ports, snapshots) |p, buf| try p.loadState(testing.allocator, buf);
    try link.loadState(saved);
    try link.runCycles(7300);
    try testing.expectEqual(0xffff, ports[0].gba.bus.read16(0x04000124));
    try link.runCycles(200);
    try testing.expectEqualDeep(result, link.saveState());
    for (ports) |p| try testing.expectEqual(0x4002, p.gba.bus.read16(0x04000124));
    const frames = try link.runFrame();
    try testing.expectEqual(240, frames[2].?.width);
    try testing.expectEqual(null, frames[3]);
}
