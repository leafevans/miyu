// SPDX-License-Identifier: MPL-2.0
//! GBA memory-mapped register offsets and display geometry for the bus and its
//! peripherals. Offsets are relative to the 0x04000000 IO page (index into `Gba.io`);
//! keep hardware constants here instead of scattering magic numbers in hot paths.

/// DISPCNT low/high byte offsets.
pub const dispcnt = 0x000;
/// DISPSTAT low byte; high byte at `dispstat + 1` is the LYC compare value.
pub const dispstat = 0x004;
/// VCOUNT (0-227).
pub const vcount = 0x006;
/// KEYINPUT halfword (active-low button levels).
pub const keyinput = 0x130;
/// KEYCNT halfword (button select + IRQ condition).
pub const keycnt = 0x132;
/// Interrupt enable (IE) low byte; high byte at `ie + 1`.
pub const ie = 0x200;
/// Interrupt flag (IF) low byte; high byte at `iflag + 1`.
pub const iflag = 0x202;
/// WAITCNT low byte; high byte at `waitcnt + 1`.
pub const waitcnt = 0x204;
/// Interrupt master enable (IME).
pub const ime = 0x208;
/// DMA0 register block: SAD, DAD, CNT_L, CNT_H per channel, 12 bytes apart.
pub const dma0 = 0x0b0;
pub const dma_stride = 12;
/// Control halfword offset within each DMA channel block.
pub const dma_control = 10;

/// CPU cycles per scanline (all lines, HBlank included).
pub const cycles_per_line = 1232;
/// Dot where HBlank begins and the line is composited.
pub const hblank_start = 1008;
/// Visible scanlines per frame (VCOUNT 0-159).
pub const visible_lines = 160;
/// Total scanlines per frame (VCOUNT 0-227).
pub const lines_per_frame = 228;
/// First VBlank scanline (VCOUNT 160).
pub const vblank_start = 160;
/// First scanline requesting DMA3 video capture.
pub const capture_first_line = 2;
/// Last scanline requesting DMA3 video capture / able to auto-clear it.
pub const capture_last_line = 161;
/// Scanline where the capture latch updates for the next frame.
pub const capture_latch_line = 162;
