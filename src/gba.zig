// SPDX-License-Identifier: MPL-2.0
//! GBA bus and machine state: the memory map, IO registers and the LCD,
//! timer, DMA and IRQ timeline. Time advances in CPU cycles (1232 per
//! scanline) and peripherals change state only at edges found by `nextEvent`.
//! The ROM and firmware images are borrowed for the bus's lifetime.
const std = @import("std");
const bios = @import("gba/bios.zig");
const overrides = @import("gba/overrides.zig");
const Timing = @import("gba/timing.zig");
const EReader = @import("gba/ereader.zig").EReader;
const Self = @This();
// Frequently accessed execution state precedes the large backing stores.
reader: ?EReader = null,
rom: []const u8,
keypad: @import("gba/keypad.zig") = .{},
firmware: ?[]const u8 = null,
bios_prefetch: u32 = 0xe129f000, // Last BIOS fetch after boot.
timing: Timing = .{},
/// Scanline state: BG2/BG3 affine references, layer enable pipeline and
/// reference latches (see `gba/video.zig`).
affine: @import("gba/video.zig").Affine = .{},
io: [0x400]u8 = @splat(0),
/// Position in the current scanline in CPU cycles: 1232 per line, 1008
/// before HBlank starts.
dot: u16 = 0,
/// Fallthrough address of the instruction the CPU last fetched; a transfer
/// scheduled during that instruction keeps its data on the bus for the next
/// sequential instruction (see `Timing.View.openBus`).
cpu_fallthrough: u32 = 0,
halted: bool = false,
stopped: bool = false,
/// Cycles left before an interrupt already pending in IF is delivered.
irq_delay: u8 = 7,
/// IF flag mask that a suspended IntrWait or VBlankIntrWait waits for; null
/// when no call is suspended.
wait_mask: ?u16 = null,
/// CpuSet or CpuFastSet transfer advanced between CPU steps.
pending: ?bios.Transfer = null,
/// Free-running clock shared by the four timer prescalers.
timer_phase: u10 = 0,
/// Reload latches written through the TMxCNT_L registers, per channel.
timer_reload: [8]u8 = @splat(0),
/// Bitmask of running timers, one bit per channel.
timers_enabled: u8 = 0,
/// Bitmask of timers whose reload latch was fed by the current overflow.
timer_reloaded: u8 = 0,
/// One-cycle first-tick delay for a timer enabled from stopped (non-cascade).
/// Rendered as a prescaler-phase offset so `nextEvent` and `tickTimers` agree.
timer_offset: [4]u1 = @splat(0),
sio: @import("gba/sio.zig") = .{},
dma: @import("gba/dma.zig") = .{},

ewram: [0x40000]u8 = @splat(0),
iwram: [0x8000]u8 = @splat(0),
save: @import("gba/save.zig"),
gpio: @import("cartridge/devices.zig").Gpio = .{},
rtc: @import("gba/rtc.zig"),
audio: @import("gba/audio.zig") = .{},
vram: [0x18000]u8 = @splat(0),
palette: [0x400]u8 = @splat(0),
oam: [0x400]u8 = @splat(0),
video_cache: @import("gba/video/cache.zig") = .{},
pixels: [240 * 160]u16 = @splat(0),

/// Creates a bus around `rom`, which is borrowed for the bus's lifetime and
/// must be 4 B to 32 MiB; any other length returns `error.InvalidRom`. The
/// machine starts at the post-BIOS state, with identity BG2/BG3 transforms and
/// the LCD forced blank.
pub fn init(rom: []const u8) !Self {
    if (rom.len < 4 or rom.len > 0x2000000) return error.InvalidRom;
    var bus: Self = .{ .rom = rom, .save = .init(rom), .rtc = .init(rom) };
    const override = if (rom.len >= 0xb0) overrides.find(rom) else null;
    if (override) |o| {
        bus.save.kind = switch (o.save) {
            .auto => bus.save.kind,
            .none => .none,
            .sram => .sram,
            .flash64 => .flash64,
            .flash128 => .flash128,
            .eeprom512 => .eeprom512,
        };
        if (o.hardware.rtc) bus.rtc.enabled = true;
        if (o.hardware.solar) bus.gpio.solar = true;
        if (o.hardware.gyro) bus.gpio.gyro = true;
        if (o.hardware.tilt) bus.gpio.tilt = true;
        if (o.hardware.rumble) bus.gpio.rumble = true;
    }
    const ereader_id = rom.len >= 0xb0 and (std.mem.eql(u8, rom[0xac..0xb0], "PEAJ") or
        std.mem.eql(u8, rom[0xac..0xb0], "PSAJ") or std.mem.eql(u8, rom[0xac..0xb0], "PSAE"));
    if (ereader_id or (override != null and override.?.hardware.ereader)) {
        bus.reader = .{};
        bus.save.kind = .flash128;
        EReader.calibrate(bus.save.bytes());
    }
    bus.io[0] = 0x80;
    bus.io[4] = 4;
    for ([_]usize{ 0x21, 0x27, 0x31, 0x37, 0x300 }) |i| bus.io[i] = 1;
    bus.setKeys(0);
    return bus;
}

fn half(data: []const u8, i: usize) u16 {
    return data[i] | (@as(u16, data[i + 1]) << 8);
}

/// Presses the active-high buttons in `keys`, ordered A, B, Select, Start,
/// Right, Left, Up, Down, R and L. Bits above the tenth are ignored; a KEYCNT
/// match raises IRQ12.
pub fn setKeys(self: *Self, keys: u16) void {
    self.keypad.setKeys(&self.io, keys);
}

fn videoOffset(self: *Self, addr: u32) ?usize {
    const i = addr & 0x1ffff;
    if (i < 0x18000) return i;
    if (self.io[0] & 7 >= 3 and i < 0x1c000) return null;
    return i - 0x8000;
}

/// Delivers one received UART frame. Raises the serial IRQ (IF bit 7) when
/// the SIO unit reports a completed frame.
pub fn uartReceive(self: *Self, byte: u8) void {
    if (self.sio.uartReceive(byte)) self.io[0x202] |= 0x80;
}

/// Runs one JoyBus command packet against the SIO port and returns the reply,
/// or null when RCNT does not select JoyBus mode. A reply that asks for an
/// interrupt raises the serial IRQ.
pub fn joyCommand(self: *Self, packet: []const u8) ?@import("gba/sio.zig").JoyBus.Reply {
    const reply = self.sio.joyCommand(packet) orelse return null;
    if (reply.irq) self.io[0x202] |= 0x80;
    return reply;
}

/// Reads one byte at `addr`. Unmapped areas return zero or open bus rather
/// than failing; save, cartridge and E-Reader devices may have side effects.
pub fn read8(self: *Self, addr: u32) u8 {
    if (self.reader) |*reader| {
        if (addr >> 25 == 7 and addr & 0xff80 == 0xff80) return reader.readFlash(addr);
    }
    switch (addr) {
        0x04000120...0x0400012b, 0x04000134...0x04000135, 0x04000140...0x04000141, 0x04000150...0x04000159 => return self.sio.read(@truncate(addr)),
        else => {},
    }
    if (addr >= 0x04000060 and addr <= 0x040000a7) return self.audio.read(@truncate(addr));
    return switch (addr >> 24) {
        0 => if (self.firmware) |image| (if (addr < image.len) image[addr] else 0) else 0,
        2 => self.ewram[addr & 0x3ffff],
        3 => self.iwram[addr & 0x7fff],
        4 => if (addr < 0x04000400) self.io[addr & 0x3ff] else 0,
        5 => self.palette[addr & 0x3ff],
        6 => self.vram[self.videoOffset(addr) orelse return 0],
        7 => self.oam[addr & 0x3ff],
        8...13 => blk: {
            const i = addr & 0x1ffffff;
            if (i < self.rom.len) return self.rom[i];
            break :blk @truncate(i >> @as(u5, if (i & 1 == 0) 1 else 9));
        },
        14, 15 => if (self.gpio.tilt) self.gpio.tiltRead(@truncate(addr)) else self.save.read(addr),
        else => 0,
    };
}

/// Returns true when the cartridge drives the GPIO port for an RTC, solar,
/// gyro or rumble device. Those reads have side effects, so fast aligned loads fall
/// back to the byte bus.
pub fn hasGpio(self: *const Self) bool {
    return self.rtc.enabled or self.gpio.solar or self.gpio.gyro or self.gpio.rumble;
}

// Decode aligned linear accesses once. Cartridge peripherals and partial
// reads at the end of a ROM still use the byte/halfword bus below.
inline fn linear(self: *const Self, comptime T: type, addr: u32) ?T {
    if (self.reader != null and addr >> 19 == 0x1bf) return null;
    const width = @sizeOf(T);
    const a = addr & ~@as(u32, width - 1);
    const data: *const [width]u8 = switch (a >> 24) {
        2 => self.ewram[a & 0x3ffff ..][0..width],
        3 => self.iwram[a & 0x7fff ..][0..width],
        8...13 => blk: {
            if (a >= 0x080000c4 and a <= 0x080000c8 and self.hasGpio()) return null;
            if (a >> 24 == 13 and self.save.isEeprom(a)) return null;
            const offset = a & 0x1ffffff;
            if (offset + width > self.rom.len) return null;
            break :blk self.rom[offset..][0..width];
        },
        else => return null,
    };
    return std.mem.readInt(T, data, .little);
}

/// Reads the little-endian halfword containing `addr`. Unaligned addresses
/// select the aligned halfword and leave rotation to the CPU. EEPROM and RTC
/// cartridge reads can change device state.
pub inline fn read16(self: *Self, addr: u32) u16 {
    if (addr >> 19 == 0x1bf) {
        if (self.reader) |*reader| return reader.read(addr);
    }
    if (self.linear(u16, addr)) |value| return value;
    if (addr >> 24 == 13 and self.save.isEeprom(addr)) return self.save.readBit();
    if (addr >= 0x080000c4 and addr <= 0x080000c9 and self.hasGpio()) {
        if (self.rtc.readable) switch (addr & 0xfe) {
            0xc4 => return self.rtc.pins | ((self.gpio.read() | (if (self.rtc.enabled) self.rtc.sio else 0)) & ~self.rtc.direction),
            0xc6 => return self.rtc.direction,
            0xc8 => return 1,
            else => {},
        };
        if (self.rtc.read(addr & ~@as(u32, 1))) |v| return v;
    }
    if (addr >> 25 == 7) return @as(u16, self.read8(addr)) * 0x101;
    const a = addr & ~@as(u32, 1);
    return self.read8(a) | (@as(u16, self.read8(a + 1)) << 8);
}

// IRQ handlers acknowledge BIOS waits separately from the hardware IF register.
fn consumeFlags(self: *Self, mask: u16) bool {
    const flags = self.read16(0x03007ff8);
    if (flags & mask == 0) return false;
    self.write16(0x03007ff8, flags & ~mask);
    return true;
}

/// Dispatches BIOS call `id` with r0-r3 from `regs` and returns the CPU cycles
/// the call costs. Halt, Stop and IntrWait suspend the CPU; CpuSet and
/// CpuFastSet queue a `Transfer` that `pollInterrupt` advances. Unimplemented
/// services are safe no-op stubs.
pub fn swi(self: *Self, id: u8, regs: *[4]u32) !u32 {
    self.bios_prefetch = swi_prefetch;
    switch (id) {
        0x02, 0x03 => self.write8(0x04000301, if (id == 3) 0x80 else 0),
        0x04, 0x05 => { // IntrWait, VBlankIntrWait
            const mask: u16 = if (id == 0x05) 1 else @truncate(regs[1]);
            self.io[0x208] = 1;
            if (self.consumeFlags(mask) and id == 0x04 and regs[0] == 0) return 3;
            self.wait_mask = mask;
            self.halted = true;
        },
        0x0b, 0x0c => self.pending = bios.Transfer.init(self, regs, id == 0x0c),
        else => return bios.service(self, id, regs),
    }
    return 3;
}

/// Runs `cpu` for up to `budget` CPU cycles and advances `cycles` by the time
/// charged, servicing pending waits between instructions. Always stops at an
/// instruction boundary, so the last instruction can overshoot `budget`.
pub fn runUntil(self: *Self, cpu: anytype, cycles: *u64, budget: u64) !void {
    var batch: Timing.Batch = .{};
    const start = cycles.*;
    while (cycles.* -% start < budget) {
        if (try self.pollInterrupt(cpu)) |elapsed| {
            self.tick(elapsed);
            cycles.* +%= elapsed;
            continue;
        }
        const remaining = budget - (cycles.* -% start);
        const deadline = self.nextEvent(@intCast(@min(remaining, 255)));
        const single = self.irq_delay != 7 or self.irqPending() or self.wait_mask != null or self.dma.ready != 0;
        if (cpu.cpsr & 0x20 != 0) {
            try self.runBatch(cpu, cycles, &batch, deadline, single, true);
        } else {
            try self.runBatch(cpu, cycles, &batch, deadline, single, false);
        }
    }
}

// A mode switch ends the specialized loop before the next instruction fetch.
fn runBatch(self: *Self, cpu: anytype, cycles: *u64, batch: *Timing.Batch, deadline: u8, single: bool, comptime thumb: bool) !void {
    batch.barrier = false;
    var view: Timing.View(Self) = .{ .bus = self, .batch = batch };
    while (true) {
        view.beginInstruction();
        const elapsed = self.executeCpu(cpu, &view, thumb) catch |err| {
            batch.sync(self);
            return err;
        };
        cycles.* +%= elapsed;
        const due = elapsed - view.synced;
        const span = @as(u16, batch.pending) + due;
        if (batch.barrier or single or self.timing.debt != 0 or (cpu.cpsr & 0x20 != 0) != thumb or span >= deadline) {
            // No MMIO or pending IRQ: the deadline already accounts for every
            // peripheral edge. Only an instruction overrun needs another lookup.
            if (!single and !batch.barrier and span >= deadline) {
                self.advance(deadline);
                if (span > deadline) self.tick(@intCast(span - deadline));
            } else if (span <= 255) {
                if (span != 0) self.tick(@intCast(span));
            } else {
                batch.sync(self);
                self.tick(due);
            }
            batch.pending = 0;
            break;
        }
        batch.pending += due;
    }
}

/// Executes one instruction or wait step and returns the CPU cycles consumed.
/// Costs above 255 are capped and carried as timing debt.
pub fn step(self: *Self, cpu: anytype) !u8 {
    if (try self.pollInterrupt(cpu)) |elapsed| {
        self.tick(elapsed);
        return elapsed;
    }
    return self.stepCpu(cpu);
}

// The real SWI epilogue leaves MOV r2,#4 on the protected BIOS bus.
const swi_prefetch = 0xe3a02004;

/// Executes exactly one CPU instruction, never servicing a wait event, and
/// returns its cost in CPU cycles capped at 255.
pub fn stepCpu(self: *Self, cpu: anytype) !u8 {
    var view: Timing.View(Self) = .{ .bus = self };
    const elapsed = try self.executeCpu(cpu, &view, null);
    if (elapsed > view.synced) self.tick(elapsed - view.synced);
    return elapsed;
}

inline fn executeCpu(self: *Self, cpu: anytype, view: *Timing.View(Self), comptime mode: ?bool) !u8 {
    const pc = cpu.r[15];
    const elapsed = try view.executeMode(cpu, mode);
    if (pc < 0x4000 and cpu.r[15] >= 0x4000) {
        // Preserve the fetch stage on BIOS exit. Our synthetic IRQ stub
        // dispatches to the handler and returns without the real epilogue.
        self.bios_prefetch = if (self.firmware != null)
            self.read32(pc + if (view.thumb) @as(u32, 4) else 8)
        else if (pc == 0x24)
            0xe25ef004 // IRQ handler entry
        else
            0xe55ec002; // IRQ return
    }
    return elapsed;
}

/// Handles whatever must run between instructions: timing debt, DMA, a queued
/// BIOS transfer, an IntrWait wake or an IRQ. Returns the CPU cycles to charge
/// before the next step, or null when the CPU may execute normally.
pub fn pollInterrupt(self: *Self, cpu: anytype) !?u8 {
    if (self.timing.debt != 0) {
        const span = @min(self.timing.debt, 255);
        self.timing.debt -= span;
        return @intCast(span);
    }
    // An MSR that re-enables interrupts (the libgba dispatcher does this before
    // acknowledging IF) schedules the pending request again after the normal
    // seven-cycle propagation delay. Without this, a second IRQ would be taken
    // between the MSR and the following acknowledgement store.
    if (cpu.irq_unmasked) {
        cpu.irq_unmasked = false;
        if (self.irq_delay == 0 and self.irqPending()) self.irq_delay = 7;
    }
    if (self.stopped) {
        // Only serial, keypad and Game Pak interrupts restart the oscillator.
        if (half(&self.io, 0x200) & half(&self.io, 0x202) & 0x3080 == 0) return 255;
        self.stopped = false;
    }
    if (self.dma.ready != 0) {
        // The CPU keeps running from IWRAM while a DMA transfer uses other
        // buses; the transfer is advanced from `tick` in wall-clock time.
        const region = cpu.r[15] >> 24;
        const thumb_prefetch = cpu.cpsr & 0x20 != 0 and self.timing.prefetch and
            self.timing.seq[0] == 2 and region >= 8 and region <= 13;
        if (!self.halted and !self.stopped and self.pending == null and self.irq_delay == 7 and
            !self.irqPending() and ((region == 3 and self.dma.cpu_started) or thumb_prefetch))
        {
            self.dma.overlap = true;
            return null;
        }
        return self.dma.step(self);
    }
    self.dma.overlap = false;
    self.dma.cpu_started = false;
    if (self.pending) |*transfer_state| {
        const cycles = transfer_state.advance(self);
        if (transfer_state.remaining == 0) self.pending = null;
        return cycles;
    }
    if (self.wait_mask) |mask| {
        // Let the handler finish before resuming the suspended call.
        if (!self.halted and cpu.cpsr & 31 != 0x12) {
            self.io[0x208] = 1;
            if (self.consumeFlags(mask)) {
                self.wait_mask = null;
                self.bios_prefetch = swi_prefetch;
            } else self.halted = true;
        }
    }
    const flags = half(&self.io, 0x200) & half(&self.io, 0x202);
    // Once scheduled, the wake event survives IF acknowledgement.
    if (self.irq_delay == 7 and flags == 0) {
        return if (self.halted) self.nextEvent(255) else null;
    }
    // Timer requests overlap two pipeline clocks. External requests and HALT
    // retain the full propagation delay.
    if (self.irq_delay != 0 and self.halted) {
        // The real BIOS does its IntrWait bookkeeping and exception return after
        // the handler; HLE resumes directly. Keep the HLE wake aligned with the
        // documented hardware path (and with NanoBoyAdvance's timer timeline).
        return self.irq_delay + (if (self.wait_mask != null) hle_intr_wait_wake else 0);
    }
    const timer_irq = flags & 0x78 != 0;
    if (self.irq_delay > 2 or (self.irq_delay != 0 and !timer_irq)) return null;
    const waking = self.halted;
    self.halted = false;
    if (flags == 0) {
        self.irq_delay = 7;
        return if (waking and self.wait_mask != null) 1 else null;
    }
    if (self.io[0x208] == 0 or cpu.cpsr & 0x80 != 0) return if (waking and self.wait_mask != null) 1 else null;
    try cpu.irq();
    return @as(u8, if (!waking and timer_irq) 5 else 3) + self.timing.refill(cpu.r[15], 4);
}

inline fn irqPending(self: *const Self) bool {
    return half(&self.io, 0x200) & half(&self.io, 0x202) != 0;
}

const shifts = [_]u5{ 0, 6, 8, 10 };
/// IntrWait return-path clocks that the HLE wake has to account for.
const hle_intr_wait_wake: u8 = 43;

inline fn nextEvent(self: *const Self, limit: u8) u8 {
    const edge: u16 = if (self.dot < 1008) 1008 else 1232;
    var left: u32 = @min(limit, edge - self.dot);
    if (self.sio.remaining != 0) left = @min(left, self.sio.remaining);
    if (self.timers_enabled != 0) {
        var enabled = self.timers_enabled;
        while (enabled != 0) {
            const ch: usize = @ctz(enabled);
            enabled &= enabled - 1;
            const i = 0x100 + 4 * ch;
            const control = self.io[i + 2];
            // Cascades can only fire at an upstream overflow.
            if (control & 0x84 != 0x80) continue;
            const shift = shifts[control & 3];
            const ticks = 0x10000 - @as(u32, half(&self.io, i));
            const phase = (@as(u32, self.timer_phase) + 1024 - self.timer_offset[ch]) & ((@as(u32, 1) << shift) - 1);
            left = @min(left, (ticks << shift) - phase);
        }
    }
    return @intCast(left);
}

/// Reads the little-endian word containing `addr`. Unaligned addresses select
/// the aligned word. Without firmware, the low BIOS exception vectors are
/// synthesized so the ARM decoder can run them.
pub inline fn read32(self: *Self, addr: u32) u32 {
    if (self.linear(u32, addr)) |value| return value;
    // Synthetic IRQ vector for firmware-less runs. The normal ARM decoder
    // executes it, so stack and return semantics stay accurate.
    if (self.firmware == null and addr >= 0x18 and addr < 0x34) {
        const vector = [_]u32{
            0xe92d500f, // push {r0-r3,r12,lr}
            0xe3a00301, // mov r0, #0x04000000
            0xe1a0e00f, // mov lr, pc
            0xe510f004, // ldr pc, [r0, #-4]
            0xe8bd500f, // pop {r0-r3,r12,lr}
            0xe24ee004, // sub lr, lr, #4
            0xe1b0f00e, // movs pc, lr
        };
        return vector[(addr - 0x18) >> 2];
    }
    if (addr >> 25 == 7) return @as(u32, self.read8(addr)) * 0x01010101;
    const a = addr & ~@as(u32, 3);
    return self.read16(a) | (@as(u32, self.read16(a + 2)) << 16);
}

/// Clamps a WIN0H/WIN1H pair like the PPU: an end past the 240-pixel display
/// reads back as 240, and a start past it wraps to zero when it also lies
/// beyond the end. A halfword store lands the end byte first, so the pair is
/// resolved when the start byte arrives.
fn clampWindowH(io: *[0x400]u8, i: usize) void {
    if (i & 1 == 0) return;
    const base = i & ~@as(usize, 1);
    var end = io[base];
    var start = io[base + 1];
    if (start > 240 and start > end) start = 0;
    if (end > 240) {
        end = 240;
        if (start > 240) start = 240;
    }
    io[base] = end;
    io[base + 1] = start;
}

fn store(self: *Self, addr: u32, v: u8) void {
    if (self.reader) |*reader| {
        if (addr >> 25 == 7 and addr & 0xff80 == 0xff80) {
            reader.writeFlash(addr, v);
            if (reader.tick(0)) self.io[0x203] |= 0x20;
            return;
        }
    }
    switch (addr >> 24) {
        2 => self.ewram[addr & 0x3ffff] = v,
        3 => self.iwram[addr & 0x7fff] = v,
        4 => if (addr < 0x04000400) {
            const i = addr & 0x3ff;
            const old = self.io[i];
            switch (i) {
                // Reserved display bits must not survive a register readback.
                0 => {
                    self.io[i] = (v & 0xf7) | (old & 8);
                    self.affine.writeDispcnt(&self.io);
                },
                1 => {
                    self.io[i] = v;
                    self.affine.writeDispcnt(&self.io);
                },
                9, 11 => self.io[i] = v & 0xdf,
                // BGxHOFS/VOFS are nine bits wide; the high byte keeps bit 8.
                0x11, 0x13, 0x15, 0x17, 0x19, 0x1b, 0x1d, 0x1f => self.io[i] = v & 1,
                0x40...0x43 => {
                    self.io[i] = v;
                    clampWindowH(&self.io, i);
                },
                0x48...0x4b, 0x51 => self.io[i] = v & 0x3f,
                0x52, 0x53 => self.io[i] = v & 0x1f,
                // BLDY (EVY) reads back clamped to the 16/16 maximum; its
                // reserved upper byte is zero.
                0x54 => self.io[i] = @min(v & 0x1f, 0x10),
                0x55 => self.io[i] = 0,
                4 => self.io[i] = (old & 7) | (v & 0x38),
                5 => {
                    self.io[i] = v;
                    self.compareLine();
                },
                6, 7, 0x130, 0x131 => {},
                0x28...0x2f, 0x38...0x3f => {
                    self.io[i] = v;
                    self.affine.write(&self.io, i);
                },
                0x60...0xa7 => self.audio.write(@intCast(i), v),
                0x120...0x12b, 0x134...0x135, 0x140...0x141, 0x150...0x159 => self.sio.write(@intCast(i), v),
                0x133 => {
                    self.io[i] = v & 0xc3;
                    self.keypad.check(&self.io);
                },
                0x100...0x10f => {
                    const ch = (i - 0x100) / 4;
                    const offset = ch * 2;
                    const mask = @as(u8, 1) << @as(u3, @intCast(ch));
                    switch (i & 3) {
                        0, 1 => {
                            self.timer_reload[offset + (i & 1)] = v;
                            // A write on the overflow edge feeds the reload latch.
                            if (self.timer_reloaded & mask != 0) self.io[i] = v;
                        },
                        2 => {
                            self.io[i] = v & @as(u8, if (ch == 0) 0xc3 else 0xc7);
                            self.timer_reloaded &= ~mask;
                            if (v & 0x80 == 0) {
                                self.timers_enabled &= ~mask;
                                self.timer_offset[ch] = 0;
                            } else if (old & 0x80 == 0) {
                                self.timers_enabled |= mask;
                                @memcpy(self.io[i - 2 .. i], self.timer_reload[offset..][0..2]);
                                const shift = shifts[v & 3];
                                const phase_mask: u32 = (@as(u32, 1) << shift) - 1;
                                // Enabling a non-cascade timer from stopped adds one
                                // clock before the first prescaler tick, except for the
                                // documented 0xFFFF-at-boundary pulse case.
                                self.timer_offset[ch] = if (v & 4 == 0 and !(half(&self.timer_reload, 2 * ch) == 0xffff and self.timer_phase & phase_mask == 0)) 1 else 0;
                            }
                        },
                        else => {},
                    }
                },
                0x201 => self.io[i] = v & 0x3f,
                0x204, 0x205 => {
                    self.io[i] = if (i == 0x205) v & 0x5f else v;
                    self.timing.configure(half(&self.io, 0x204));
                },
                0x208 => self.io[i] = v & 1,
                0x209, 0x20a, 0x20b => {},
                0x301 => {
                    self.halted = true;
                    self.stopped = v & 0x80 != 0;
                },
                0x202, 0x203 => self.io[i] &= ~v,
                0xbb, 0xc7, 0xd3, 0xdf => {
                    self.io[i] = v;
                    if ((old ^ v) & 0x80 != 0) self.dma.configure(self, @intCast((i - 0xbb) / 12), v & 0x80 != 0);
                },
                else => self.io[i] = v,
            }
            if (i >= 0x200 and i <= 0x203 and self.irq_delay == 0 and !self.irqPending()) self.irq_delay = 7;
        },
        5 => self.video_cache.paletteWrite(&self.palette, addr & 0x3ff, v),
        6 => self.video_cache.vramWrite(&self.vram, self.videoOffset(addr) orelse return, v),
        7 => self.video_cache.store(&self.oam[addr & 0x3ff], v),
        14, 15 => if (self.gpio.tilt) self.gpio.tiltWrite(@truncate(addr), v) else self.save.write(addr, v),
        else => {},
    }
}

/// Writes one byte at `addr`. Palette and object VRAM widen the store to a
/// halfword, and OAM ignores byte stores because those memories are
/// halfword-only.
pub fn write8(self: *Self, addr: u32, v: u8) void {
    switch (addr >> 24) {
        5 => self.write16(addr, @as(u16, v) * 0x101),
        6 => {
            const obj: u32 = if (self.io[0] & 7 >= 3) 0x14000 else 0x10000;
            if (addr & 0x1ffff < obj) self.write16(addr, @as(u16, v) * 0x101);
        },
        7 => {},
        else => self.store(addr, v),
    }
}

/// Writes one halfword at `addr`. IO registers see two separate byte stores,
/// so this does not behave like half of a 32-bit write.
pub inline fn write16(self: *Self, addr: u32, v: u16) void {
    if (addr >> 19 == 0x1bf) {
        if (self.reader) |*reader| return reader.write(addr, v);
    }
    if (addr >= 0x040000a0 and addr < 0x040000a8) {
        // Every FIFO access is funnelled through the 32-bit write path: a
        // halfword write composes a full word with the other half of the
        // FIFO IO latch.
        const a = addr & ~@as(u32, 1);
        self.audio.writeFifoHalf(if (a >= 0x040000a4) 1 else 0, a & 2 != 0, v);
        return;
    }
    if (addr >> 24 == 13 and self.save.isEeprom(addr)) return self.save.writeBit(v);
    if (addr >= 0x080000c4 and addr <= 0x080000c9 and self.hasGpio()) {
        if (self.rtc.enabled) self.rtc.write(addr & ~@as(u32, 1), v) else switch (addr & 0xfe) {
            0xc4 => self.rtc.pins = @as(u8, @truncate(v)) & self.rtc.direction,
            0xc6 => self.rtc.direction = @truncate(v & 15),
            0xc8 => self.rtc.readable = v & 1 != 0,
            else => {},
        }
        if (addr & 0xfe == 0xc4) self.gpio.write(self.rtc.pins);
        return;
    }
    if (addr >> 25 == 7) return self.store(addr, @truncate(v >> @as(u4, if (addr & 1 == 0) 0 else 8)));
    const a = addr & ~@as(u32, 1);
    self.store(a, @truncate(v));
    self.store(a + 1, @truncate(v >> 8));
}

/// Writes one word at `addr` as two halfword stores, so IO side effects and
/// save-bus timing match two 16-bit writes. Save-bus addresses (`addr >> 25
/// == 7`) use one byte store in the addressed lane instead.
pub inline fn write32(self: *Self, addr: u32, v: u32) void {
    if (addr >> 25 == 7) return self.store(addr, @truncate(v >> @as(u5, @intCast((addr & 3) * 8))));
    if (addr == 0x040000a0 or addr == 0x040000a4) {
        self.audio.writeFifoWord(if (addr == 0x040000a4) 1 else 0, v);
        return;
    }
    const a = addr & ~@as(u32, 3);
    self.write16(a, @truncate(v));
    self.write16(a + 2, @truncate(v >> 16));
}

fn compareLine(self: *Self) void {
    if (self.io[6] == self.io[5]) {
        if (self.io[4] & 0x24 == 0x20) self.io[0x202] |= 4;
        self.io[4] |= 4;
    } else self.io[4] &= ~@as(u8, 4);
}

inline fn tickTimers(self: *Self, cycles: u8) void {
    // The prescalers share a free-running clock, even while disabled.
    const start: u32 = self.timer_phase;
    const end = start + cycles;
    self.timer_phase = @truncate(end);
    if (self.timers_enabled == 0) return;
    self.timer_reloaded = 0;

    var overflows: u32 = 0;
    var last_channel: usize = 255;
    var enabled = self.timers_enabled;
    while (enabled != 0) {
        const ch: usize = @ctz(enabled);
        enabled &= enabled - 1;
        const i = 0x100 + 4 * ch;
        const control = self.io[i + 2];
        const carried = if (last_channel + 1 == ch) overflows else 0;
        last_channel = ch;
        overflows = 0;
        const shift = shifts[control & 3];
        const off: u32 = self.timer_offset[ch];
        const ticks = if (control & 4 != 0) carried else ((end + 1024 - off) >> shift) - ((start + 1024 - off) >> shift);
        if (ticks == 0) continue;

        var value = half(&self.io, i) + ticks;
        if (value >= 0x10000) {
            const reload: u32 = half(&self.timer_reload, 2 * ch);
            const period = 0x10000 - reload;
            const extra = value - 0x10000;
            overflows = 1 + extra / period;
            // nextEvent ends the span at the first upstream overflow.
            self.timer_reloaded |= @as(u8, 1) << @as(u3, @intCast(ch));
            self.timer_offset[ch] = 0;
            if (ch < 2) {
                const requests = self.audio.overflow(ch, overflows);
                if (requests & 1 != 0) self.dma.requestFifo(self, 0x040000a0);
                if (requests & 2 != 0) self.dma.requestFifo(self, 0x040000a4);
            }
            value = reload + extra % period;
            if (control & 0x40 != 0) self.io[0x202] |= @as(u8, 8) << @as(u3, @intCast(ch));
        }
        self.io[i] = @truncate(value);
        self.io[i + 1] = @truncate(value >> 8);
    }
}

/// Advances peripherals, the cartridge and the LCD by `cycles` CPU cycles,
/// splitting the span at every peripheral edge. A DMA completion IRQ raised by
/// the last beat becomes visible only after that beat finishes.
pub fn tick(self: *Self, cycles: u8) void {
    if (self.stopped) {
        if (self.rtc.enabled) self.rtc.tick(cycles);
        return;
    }
    if (self.dma.overlap and self.dma.ready != 0) self.dma.background(self, cycles);
    var left = cycles;
    while (left != 0) {
        const span = self.nextEvent(left);
        if (self.irq_delay != 7 or self.irqPending()) self.irq_delay -|= span;
        if (self.dma.ready != 0 and !self.dma.overlap) self.dma.tick(span);
        self.advance(span);
        left -= span;
    }
    if (self.dma.ready == 0) self.dma.overlap = false;
    // The final DMA beat must finish before its IRQ starts propagating.
    if (self.dma.completion_irq != 0) {
        self.io[0x202] |= @truncate(self.dma.completion_irq);
        self.io[0x203] |= @truncate(self.dma.completion_irq >> 8);
        self.dma.completion_irq = 0;
    }
}

inline fn advance(self: *Self, cycles: u8) void {
    if (self.reader) |*reader| {
        if (reader.tick(cycles)) self.io[0x203] |= 0x20;
    }
    if (self.sio.remaining != 0 and self.sio.tick(cycles)) self.io[0x202] |= 0x80;
    self.audio.tick(cycles);
    if (self.rtc.enabled) self.rtc.tick(cycles);
    self.tickTimers(cycles);
    const prev = self.dot;
    self.dot += cycles;
    if (prev < 1008 and self.dot >= 1008) {
        self.io[4] |= 2;
        if (self.io[4] & 0x10 != 0) self.io[0x202] |= 2;
        if (self.io[6] < 160) {
            @import("gba/video.zig").draw(self, self.io[6]);
            self.dma.trigger(self, .hblank);
        }
    }
    if (self.dot < 1232) return;
    self.dot -= 1232;
    self.io[6] = (self.io[6] + 1) % 228;
    self.io[4] &= 0xfd;
    self.compareLine();
    if (self.io[6] == 0) self.keypad.check(&self.io);
    if (self.io[6] == 160) {
        self.io[4] |= 1;
        if (self.io[4] & 8 != 0) self.io[0x202] |= 1;
        self.dma.trigger(self, .vblank);
    } else if (self.io[6] == 227) self.io[4] &= 0xfe;

    // DMA3 video capture (NBA PPU::UpdateVideoTransferDMA): at the line start
    // with VCOUNT 2..161 a latched capture requests a normal DMA3 transfer;
    // the channel's three-cycle startup delay places the first beat after the
    // line start. At VCOUNT 162 an active capture is stopped and the next
    // frame's active bit is latched; a capture therefore lasts one frame only.
    if (self.io[6] == 162) {
        self.dma.endVideo(self);
    } else if (self.io[6] >= 2 and self.io[6] < 162 and self.dma.video_active) {
        self.dma.triggerVideo(self);
    }
}

const expect = std.testing.expectEqual;

test "pipeline refill charges target N+S, then fetches sequentially" {
    var b = try init(&.{ 0xfe, 0xff, 0xff, 0xea }); // b .
    var cpu: @import("cpu/arm.zig") = .{};
    cpu.r[15] = 0x08000000;
    try expect(22, try b.stepCpu(&cpu));
    try expect(20, try b.stepCpu(&cpu));
    b.write16(0x04000204, 0x4018);
    try expect(14, try b.stepCpu(&cpu));
    try expect(13, try b.stepCpu(&cpu));
    cpu.r[15] = 0x03000000;
    cpu.r[0] = 0x08000001;
    b.write32(0x03000000, 0xe12fff10); // bx r0
    try expect(6, try b.stepCpu(&cpu));
    try expect(0x08000004, b.timing.next.?);
}

test "HALT follows prescaler phase, LCD boundaries and IRQ propagation" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: @import("cpu/arm.zig") = .{};
    cpu.cpsr = 0x1f;
    b.halted = true;
    try expect(255, (try b.pollInterrupt(&cpu)).?);
    b.tick(63);
    b.dot = 1000;
    b.write16(0x04000200, 8);
    b.write16(0x04000208, 1);
    b.write32(0x04000100, 0x00c1fffe);
    try expect(8, (try b.pollInterrupt(&cpu)).?);
    b.tick(8);
    try expect(58, (try b.pollInterrupt(&cpu)).?);
    b.tick(60); // two cycles past overflow
    try expect(5, (try b.pollInterrupt(&cpu)).?);
    b.tick(5);
    try expect(3, (try b.pollInterrupt(&cpu)).?);
    try expect(0x18, cpu.r[15]);
}

test "DMA startup counts from HBlank and IRQ delay from completion" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: @import("cpu/arm.zig") = .{};
    b.write16(0x04000200, 0x100);
    b.write32(0x040000b0, 0x02000000);
    b.write32(0x040000b4, 0x03000000);
    b.write32(0x040000b8, 0xe4000001);
    b.dot = 1000;
    b.tick(10);
    try expect(1, (try b.pollInterrupt(&cpu)).?);
    b.tick(1);
    try expect(7, (try b.pollInterrupt(&cpu)).?);
    try expect(0, b.io[0x202]);
    b.tick(7);
    try expect(0x100, b.read16(0x04000202));
    try expect(7, b.irq_delay);
}

test "KEYCNT recognizes held keys and does not retrigger a held chord" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.setKeys(3);
    b.write16(0x04000132, 0xc003);
    try expect(0x1000, b.read16(0x04000202));
    b.write16(0x04000202, 0x1000);
    b.setKeys(3);
    try expect(0, b.read16(0x04000202));
    b.setKeys(1);
    b.setKeys(3);
    try expect(0x1000, b.read16(0x04000202));
}

test "display masks retain affine wrap only on BG2 and BG3" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write32(0x04000008, 0xffffffff);
    b.write32(0x0400000c, 0xffffffff);
    b.write32(0x04000048, 0xffffffff);
    b.write32(0x04000050, 0xffffffff);
    try expect(0xdfffdfff, b.read32(0x04000008));
    try expect(0xffffffff, b.read32(0x0400000c));
    try expect(0x3f3f3f3f, b.read32(0x04000048));
    try expect(0x1f1f3fff, b.read32(0x04000050));
}

test "DMA retains a private latch across transfers and selects the destination lane" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write32(0x02000000, 0x12345678);
    for ([_]u32{ 0x040000b0, 0x040000bc, 0x040000b0 }, 0..) |base, i| {
        b.write32(base, if (i == 0) 0x02000000 else 0);
        b.write32(base + 4, if (i == 0) 0x03000000 else 0x03000006);
        b.write32(base + 8, if (i == 0) 0x84000001 else 0x80000001);
        b.tick(3);
        _ = b.dma.step(&b);
        if (i == 1) try expect(0, b.read16(0x03000006));
    }
    try expect(0x1234, b.read16(0x03000006));
}

test "write-only IO exposes ARM fetch lanes without changing DMA registers" {
    var b = try init(&.{ 0, 0, 0x91, 0xe5, 0, 0, 0, 0, 0x78, 0x56, 0x34, 0x12 });
    var cpu: @import("cpu/arm.zig") = .{};
    cpu.r[1] = 0x040000b0;
    b.write32(cpu.r[1], 0x03000020);
    _ = try b.stepCpu(&cpu);
    try expect(0x12345678, cpu.r[0]);
    try expect(0x03000020, b.read32(cpu.r[1]));
}

test "Thumb ROM prefetch is replicated on the open bus" {
    var b = try init(&.{ 8, 0x68, 0, 0, 0xef, 0xbe });
    var cpu: @import("cpu/arm.zig") = .{};
    cpu.cpsr |= 0x20;
    cpu.r[1] = 0x04000010;
    _ = try b.stepCpu(&cpu);
    try expect(0xbeefbeef, cpu.r[0]);
}

test "Thumb IWRAM open bus retains the two instruction lanes" {
    var b = try init(&.{ 0, 0, 0, 0 });
    for ([_]u32{ 0x03000000, 0x03000002 }) |pc| {
        var cpu: @import("cpu/arm.zig") = .{};
        cpu.r[15] = pc;
        cpu.cpsr |= 0x20;
        cpu.r[1] = 0x04000010;
        b.write16(pc, 0x6808); // ldr r0, [r1]
        b.write16(pc + 2, 0x1234);
        b.write16(pc + 4, 0x5678);
        _ = try b.stepCpu(&cpu);
        try expect(@as(u32, if (pc & 2 == 0) 0x12345678 else 0x56781234), cpu.r[0]);
    }
}

test "timer IO synchronizes the data beat exactly once" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: @import("cpu/arm.zig") = .{};
    cpu.r[15] = 0x03000000;
    cpu.r[1] = 0x04000100;
    cpu.r[0] = 0x00800010;
    b.write32(0x03000000, 0xe5810000); // str r0, [r1]
    b.write32(0x03000004, 0xe5912000); // ldr r2, [r1]
    try expect(2, try b.step(&cpu));
    try expect(0x10, b.read16(0x04000100));
    try expect(3, try b.step(&cpu));
    try expect(0x00800010, cpu.r[2]);
    // The CPU sampled 0x10, but the live counter advanced through the load.
    try expect(0x13, b.read16(0x04000100));
    try expect(5, b.dot);
}

test "timer read latency does not delay overflow or cascade" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: @import("cpu/arm.zig") = .{};
    cpu.r[15] = 0x03000000;
    cpu.r[1] = 0x04000100;
    cpu.r[0] = 0x00c0ffff;
    b.write32(0x03000000, 0xe5810000); // str r0, [r1]
    b.write32(0x03000004, 0xe5912000); // ldr r2, [r1]
    b.write32(0x04000104, 0x00840000);
    _ = try b.step(&cpu);
    try expect(0, b.read16(0x04000104));
    _ = try b.step(&cpu);
    try expect(3, b.read16(0x04000104));
    try expect(8, b.read16(0x04000202));
}

test "scheduled IRQ wakes HALT but rechecks IF before vectoring" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: @import("cpu/arm.zig") = .{};
    b.write16(0x04000200, 8);
    b.write16(0x04000208, 1);
    b.io[0x202] = 8;
    b.halted = true;
    b.tick(3);
    b.write16(0x04000202, 8);
    try expect(4, (try b.pollInterrupt(&cpu)).?);
    b.tick(4);
    try expect(null, try b.pollInterrupt(&cpu));
    try expect(false, b.halted);
    try expect(0x08000000, cpu.r[15]);
}

test "ROM data access keeps the fetch stage two instructions ahead" {
    var b = try init(&.{ 0, 0, 0x91, 0xe5, 0, 0, 0xa0, 0xe1 });
    var cpu: @import("cpu/arm.zig") = .{};
    cpu.r[1] = 0x08000000;
    _ = b.timing.refill(cpu.r[15], 4);
    _ = try b.stepCpu(&cpu);
    try expect(true, b.timing.pipeline);
    try expect(null, b.timing.next);
    try expect(8, try b.stepCpu(&cpu));
    try expect(0x08000010, b.timing.next.?);
}

test "linear reads preserve mirrored lanes and incomplete ROM tails" {
    var b = try init(&.{ 1, 2, 3, 4, 5 });
    try expect(0x04030201, b.read32(0x0a000003));
    try expect(0x00030005, b.read32(0x08000004));
    b.write32(0x03007ffc, 0x89abcdef);
    try expect(0x89abcdef, b.read32(0x0300ffff));
    try expect(0x89ab, b.read16(0x0300ffff));
}

test "memory, keys and immediate DMA3" {
    var b = try init(&.{ 1, 2, 3, 4 });
    try expect(@as(u32, 0x04030201), b.read32(0x0c000000));
    b.setKeys(0x201);
    try expect(@as(u16, 0x1fe), b.read16(0x04000130));
    b.write8(0x05000001, 0x42);
    try expect(@as(u16, 0x4242), b.read16(0x05000400));
    b.write32(0x02040000, 0x12345678);
    b.write32(0x040000d4, 0x02000000);
    b.write32(0x040000d8, 0x06010000);
    b.write32(0x040000dc, 0x84000001);
    try expect(@as(u8, 3), b.dma.step(&b));
    b.tick(3);
    try expect(@as(u8, 8), b.dma.step(&b));
    try expect(@as(u32, 0x12345678), b.read32(0x06018000));
    try expect(@as(u8, 4), b.read8(0x040000df));
}

test "timer prescaler phase, deferred reload and restart" {
    var b = try init(&.{ 0, 0, 0, 0 });
    const base = 0x04000100;
    b.tick(63);
    b.write32(base, 0x0085fffe);
    b.tick(1);
    try std.testing.expectEqual(0xffff, b.read16(base));
    b.write16(base, 42);
    b.tick(63);
    try std.testing.expectEqual(0xffff, b.read16(base));
    b.tick(1);
    try std.testing.expectEqual(42, b.read16(base));
    b.write8(base + 2, 0);
    b.write16(base, 7);
    b.tick(100);
    try std.testing.expectEqual(42, b.read16(base));
    b.write8(base + 2, 0x80);
    try std.testing.expectEqual(7, b.read16(base));
}

test "timer reload on a cascade edge is visible only on that beat" {
    var b = try init(&.{ 0, 0, 0, 0 });
    const base = 0x04000100;
    b.write32(base + 4, 0x00c4ffff);
    b.write32(base, 0x00c0fffe);
    b.tick(2);
    b.write16(base, 0x1234);
    b.write16(base + 4, 0x5678);
    try expect(0x18, b.read16(0x04000202));
    try expect(0x1234, b.read16(base));
    try expect(0x5678, b.read16(base + 4));
    b.tick(1);
    b.write16(base, 0);
    b.write16(base + 4, 0);
    try expect(0x1235, b.read16(base));
    try expect(0x5678, b.read16(base + 4));
}

test "running ARM samples timer IRQ before the vector refill" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: @import("cpu/arm.zig") = .{};
    cpu.cpsr = 0x1f;
    b.write16(0x04000200, 8);
    b.write16(0x04000208, 1);
    b.write32(0x04000100, 0x00c0fffd);
    b.tick(7);
    try expect(null, try b.pollInterrupt(&cpu));
    b.tick(1);
    try expect(5, (try b.pollInterrupt(&cpu)).?);
    try expect(0x18, cpu.r[15]);
    try expect(0x08000004, cpu.r[14]);
}

test "timer cascade preserves multiple overflows and latches IF" {
    var b = try init(&.{ 0, 0, 0, 0 });
    const base = 0x04000100;
    b.write32(base, 0x00c0ffff);
    b.write32(base + 4, 0x00c4fffe);
    b.write32(base + 8, 0x00c4fffd);
    b.write32(base + 12, 0x00c4ffff);
    b.tick(11);
    try std.testing.expectEqual(0xffff, b.read16(base + 4));
    try std.testing.expectEqual(0xffff, b.read16(base + 8));
    try std.testing.expectEqual(0x78, b.read16(0x04000202));
    b.write16(0x04000202, 0x78);
    b.write8(base + 6, 0);
    b.tick(6);
    try std.testing.expectEqual(8, b.read16(0x04000202));
}

test "bitmap scanlines, page selection and mode 5 clipping" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write16(0x04000000, 0x403);
    b.write16(0x06000000, 0xfc00);
    for (0..4) |_| b.tick(252);
    try expect(@as(u16, 0x7c00), b.pixels[0]);
    b.write16(0x04000000, 0x414);
    b.write16(0x050001fe, 0x3e0);
    b.write16(0x0600a0f0, 0xff00);
    b.tick(224);
    for (0..4) |_| b.tick(252);
    try expect(@as(u16, 0x3e0), b.pixels[241]);
    b.write16(0x04000000, 0x415);
    b.write32(0x0600a280, 0x1f);
    b.write16(0x05000000, 0x1234);
    b.tick(224);
    for (0..4) |_| b.tick(252);
    try expect(@as(u16, 31), b.pixels[480]);
    try expect(@as(u16, 0x1234), b.pixels[640]);
}

test "LCD interrupts and frame wrap" {
    var b = try init(&.{ 0, 0, 0, 0 });
    b.write16(0x04000004, 0xa038);
    for (0..160 * 8) |_| b.tick(154);
    try expect(@as(u8, 160), b.io[6]);
    try expect(@as(u8, 7), b.io[0x202]);
    b.write16(0x04000202, 7);
    try expect(@as(u8, 0), b.io[0x202]);
    for (0..68 * 8) |_| b.tick(154);
    try expect(@as(u8, 0), b.io[6]);
    try expect(@as(u8, 0), b.io[4] & 7);
}

test "DMA count latches at enable and reloads on repeat" {
    var b = try init(&.{ 0, 0, 0, 0 });
    var cpu: @import("cpu/arm.zig") = .{};
    for (0..8) |i| b.write16(0x03000100 + @as(u32, @intCast(i * 2)), @intCast(i + 1));
    b.write32(0x040000d4, 0x03000100);
    b.write32(0x040000d8, 0x03000200);
    b.write32(0x040000dc, 0x92600002); // VBlank, repeat, 16-bit, increment/reload destination, count 2
    b.write16(0x040000dc, 4); // reload latch only; the running first transfer keeps count 2
    for (0..2) |phase| {
        b.io[6] = 159;
        b.dot = 1231;
        b.tick(1);
        _ = try b.step(&cpu); // three-cycle startup
        while (b.dma.ready != 0) _ = try b.step(&cpu);
        if (phase == 0) {
            try expect(1, b.read16(0x03000200));
            try expect(2, b.read16(0x03000202));
            try expect(0, b.read16(0x03000204));
        } else {
            try expect(3, b.read16(0x03000200));
            try expect(6, b.read16(0x03000206));
        }
    }
}

test "per-title overrides select save and cartridge hardware" {
    var rom: [0x200]u8 = @splat(0);
    const cases = [_]struct { code: *const [4]u8, kind: @import("gba/save.zig").Kind, rtc: bool, solar: bool, gyro: bool, tilt: bool, rumble: bool }{
        .{ .code = "AXVE", .kind = .flash128, .rtc = true, .solar = false, .gyro = false, .tilt = false, .rumble = false },
        .{ .code = "BPRE", .kind = .flash128, .rtc = false, .solar = false, .gyro = false, .tilt = false, .rumble = false },
        .{ .code = "U3IE", .kind = .eeprom512, .rtc = true, .solar = true, .gyro = false, .tilt = false, .rumble = false },
        .{ .code = "KYGE", .kind = .eeprom512, .rtc = false, .solar = false, .gyro = false, .tilt = true, .rumble = false },
        .{ .code = "RZWE", .kind = .sram, .rtc = false, .solar = false, .gyro = true, .tilt = false, .rumble = true },
        .{ .code = "AI2E", .kind = .none, .rtc = false, .solar = false, .gyro = false, .tilt = false, .rumble = false },
    };
    for (cases) |c| {
        @memcpy(rom[0xac..0xb0], c.code);
        const b = try init(&rom);
        try expect(c.kind, b.save.kind);
        try expect(c.rtc, b.rtc.enabled);
        try expect(c.solar, b.gpio.solar);
        try expect(c.gyro, b.gpio.gyro);
        try expect(c.tilt, b.gpio.tilt);
        try expect(c.rumble, b.gpio.rumble);
    }
}

test "tilt register window and rumble motor use cartridge GPIO" {
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0xac..0xb0], "KYGE");
    var b = try init(&rom);
    b.gpio.tilt_input_x = 0x321;
    b.gpio.tilt_input_y = 0x654;
    b.write8(0x0e008000, 0x55);
    b.write8(0x0e008100, 0xaa);
    try expect(0x21, b.read8(0x0e008200));
    try expect(0x83, b.read8(0x0e008300));
    try expect(0x54, b.read8(0x0e008400));
    try expect(0x06, b.read8(0x0e008500));
    try expect(0xff, b.read8(0x0e008600));

    @memcpy(rom[0xac..0xb0], "V49E");
    b = try init(&rom);
    b.write16(0x080000c6, 8);
    b.write16(0x080000c4, 8);
    try expect(true, b.gpio.motor);
    b.write16(0x080000c4, 0);
    try expect(false, b.gpio.motor);
}
