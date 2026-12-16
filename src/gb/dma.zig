// SPDX-License-Identifier: MPL-2.0
//! OAM DMA and CGB VRAM DMA (GDMA/HBlank HDMA) state machines.
//!
//! OAM DMA counts T-cycles: an FF46 write arms an 8-cycle delay (the previous
//! transfer, if any, keeps the bus), then copies 160 bytes at one byte per 4
//! T-cycles. HDMA runs in dots: a 16-byte block spans 32 dots, an HBlank-armed
//! transfer starts a block per mode 3 -> mode 0 edge, and GDMA keeps the CPU
//! blocked between blocks.

/// OAM DMA and HDMA state owned by the GB bus.
pub const Dma = struct {
    /// Remaining T-cycles of an active OAM DMA transfer.
    remaining: u16 = 0,
    /// Base address of the active OAM DMA transfer, remapped for the E0-FF alias.
    source: u16 = 0,
    /// T-cycles before a pending OAM DMA takes over the bus.
    delay: u8 = 0,
    /// True while HBlank HDMA is armed to copy one 16-byte block per mode 0.
    hblank: bool = false,
    /// Bytes left in the current HDMA block, from 16 down to 0.
    left: u8 = 0,
    /// Toggles each dot so one 16-byte HDMA block takes 32 dots.
    half: bool = false,
    /// Blocks still queued for the active HDMA/GDMA transfer (up to 128).
    steps: u8 = 0,
    /// True while a block is actively being copied (GDMA or an HDMA block).
    on: bool = false,

    /// Bus class used by OAM DMA conflicts: MAIN covers ROM/SRAM (and WRAM on
    /// DMG), VRAM, RAM is the CGB-separated WRAM range, CPU covers echo/IO/HRAM.
    const BusClass = enum { main, vram, ram, cpu };

    fn busClass(cgb: bool, addr: u16) BusClass {
        return switch (addr >> 13) {
            0, 1, 2, 3, 5 => .main,
            4 => .vram,
            6 => if (cgb) .ram else .main,
            else => .cpu,
        };
    }

    /// True while an active OAM DMA denies this CPU access. OAM reads block
    /// 0xFE00-0xFEFF and writes block 0xFE00-0xFE9F; elsewhere the DMA source
    /// and access must share the same non-CPU bus class (MAIN / VRAM / RAM).
    /// On DMG, WRAM is part of MAIN; on CGB, WRAM is the separate RAM class.
    /// Echo RAM and IO/HRAM are the CPU class and are never blocked.
    pub fn blocked(self: *const Dma, bus: anytype, addr: u16, write: bool) bool {
        if (self.remaining == 0 or addr >= 0xff00) return false;
        if (addr >= 0xfe00) return if (write) addr < 0xfea0 else true;
        const cgb = bus.cgb_hw;
        const dma_class = busClass(cgb, self.source);
        const access_class = busClass(cgb, addr);
        return dma_class != .cpu and dma_class == access_class;
    }
    /// Handles an FF46 write: latches the page and arms the two-machine-cycle
    /// delay before the new source takes over. The old transfer keeps running
    /// until then (the new page is only sampled when the delay expires).
    pub fn writeOam(self: *Dma, bus: anytype, page: u8) void {
        bus.io[0x46] = page;
        self.delay = 8;
    }

    /// One T-cycle of OAM DMA: decrement the old transfer, count down the
    /// restart delay and, once per four T-cycles, copy the next OAM byte.
    pub fn tickOam(self: *Dma, bus: anytype) void {
        // The old transfer runs until the new page takes over on M2.
        self.remaining -|= 1;
        if (self.delay != 0) {
            self.delay -= 1;
            if (self.delay == 0) {
                const page = bus.io[0x46];
                // The E0-FF range is an echo of C0-DF on the OAM bus.
                self.source = @as(u16, if (page >= 0xe0) page & 0xdf else page) << 8;
                self.remaining = 640;
            }
        }
        if (self.remaining != 0 and self.remaining % 4 == 0) {
            const i = 160 - self.remaining / 4;
            const src = self.source | i;
            bus.video.oam[i] = if (src >= 0x8000 and src < 0xa000)
                bus.video.vram[bus.video.bank][src & 0x1fff]
            else
                bus.readMapped(src);
        }
    }

    /// Mirrors the HDMA state into HDMA5 as the hardware reports it: bit 7 is set
    /// when idle, bits 0-6 hold blocks remaining minus one. Steps == 0 wraps to
    /// 0x7F, which is also the idle readback (0xFF).
    pub fn syncHdma55(self: *Dma, bus: anytype) void {
        bus.io[0x55] = (if (self.on or self.hblank) @as(u8, 0) else 0x80) |
            ((self.steps -% 1) & 0x7f);
    }

    /// Starts copying one 16-byte HDMA block (or the next GDMA block).
    pub fn startHdmaBlock(self: *Dma) void {
        if (self.steps == 0) return;
        self.on = true;
        self.left = 16;
        self.half = false;
    }

    /// Copies one byte from the HDMA source to VRAM and advances both address
    /// registers. At a block boundary the next block either starts immediately
    /// (GDMA), waits for HBlank (armed HBlank transfer) or finishes the transfer
    /// (HDMA5 reads 0xFF and HDMA1-4 hold the final addresses).
    pub fn copyByte(self: *Dma, bus: anytype) void {
        const src = @as(u16, bus.io[0x51]) << 8 | bus.io[0x52];
        const dst = @as(u16, bus.io[0x53]) << 8 | bus.io[0x54];
        bus.video.vram[bus.video.bank][dst & 0x1fff] = bus.readMapped(src);
        bus.io[0x51] = @truncate((src +% 1) >> 8);
        bus.io[0x52] +%= 1;
        bus.io[0x53] = @truncate((dst +% 1) >> 8);
        bus.io[0x54] +%= 1;
        self.left -= 1;
        if (self.left != 0) return;
        self.steps -= 1;
        if (self.steps == 0) {
            // Transfer complete: HDMA5 reads 0xFF and HDMA1-4 hold the final addresses.
            self.on = false;
            self.hblank = false;
            bus.io[0x51] = @truncate(src +% 1 >> 8);
            bus.io[0x52] = @truncate(src +% 1);
            bus.io[0x53] = @truncate((dst +% 1) >> 8);
            bus.io[0x54] = @truncate(dst +% 1);
        } else if (self.hblank) {
            // Armed HBlank: stop at the block boundary and wait for the next mode 0.
            self.on = false;
        } else {
            // GDMA keeps the CPU blocked and starts the next block immediately.
            self.left = 16;
            self.half = false;
        }
        self.syncHdma55(bus);
    }

    /// Handles an HDMA5 write (CGB): cancel an armed HBlank transfer, reject a
    /// VRAM source, mask the source/destination and start either GDMA (bit 7
    /// clear) or an HBlank-armed transfer (bit 7 set, first block now if mode 0).
    pub fn writeHdma5(self: *Dma, bus: anytype, v: u8) void {
        // Writing with bit 7 clear while an HBlank transfer is armed cancels
        // it; the low seven bits reload the remaining block count and bit 7
        // of HDMA5 reads back set.
        if (v & 0x80 == 0 and self.hblank) {
            self.steps = (v & 0x7f) + 1;
            self.hblank = false;
            self.on = false;
            self.left = 0;
            self.syncHdma55(bus);
            return;
        }
        // The source is aligned to 16 bytes; a source inside VRAM is invalid
        // and rejects the write (HDMA5 reads back with bit 7 set).
        const src: u16 = (@as(u16, bus.io[0x51]) << 8 | bus.io[0x52]) & 0xfff0;
        if (src >= 0x8000 and src < 0xa000) {
            bus.io[0x55] = v | 0x80;
            return;
        }
        self.steps = (v & 0x7f) + 1;
        // Mask the destination to VRAM (0x8000-0x9FF0) and the source low
        // nibble, as the hardware does when a transfer starts.
        bus.io[0x52] &= 0xf0;
        bus.io[0x53] = (bus.io[0x53] & 0x1f) | 0x80;
        bus.io[0x54] &= 0xf0;
        self.half = false;
        self.left = 0;
        if (v & 0x80 != 0) {
            self.hblank = true;
            self.on = false;
            // Starting during mode 0 (which also reads as 0 while the LCD is
            // off) transfers the first block immediately; the rest wait for
            // HBlank, so a stopped LCD leaves it mid-transfer.
            if (bus.video.mode == 0) self.startHdmaBlock();
        } else {
            self.hblank = false;
            self.startHdmaBlock();
        }
        self.syncHdma55(bus);
    }

    /// Advances HDMA state by `dots` base-clock dots and ticks the PPU once per
    /// dot: while a block is in flight a byte is copied every other dot, and an
    /// armed HBlank transfer starts a block at each mode 3 -> mode 0 edge.
    pub fn tick(self: *Dma, bus: anytype, dots: u8) void {
        for (0..dots) |_| {
            if (self.left != 0) {
                self.half = !self.half;
                if (!self.half) self.copyByte(bus);
            }
            const mode = bus.video.mode;
            bus.io[15] |= bus.video.tick(1);
            // An armed HBlank transfer starts a block at each mode 3 -> mode 0 edge.
            if (mode == 3 and bus.video.mode == 0 and self.hblank and
                self.left == 0 and self.steps != 0) self.startHdmaBlock();
        }
    }
};
