// SPDX-License-Identifier: MPL-2.0
//! Post-boot I/O/HRAM image and register read masks for the GB bus.
//!
//! The boot ROM leaves a machine-specific register and HRAM image behind, and
//! several I/O registers only implement some bits: unused bits read back as
//! ones. The constants here keep those hardware facts together so the bus
//! dispatcher stays a thin mapping from address to register.

/// Post-boot HRAM left by the CGB boot ROM (FF80-FFFE).
pub const cgb_bios_hram = [127]u8{
    0xCE, 0xED, 0x66, 0x66, 0xCC, 0x0D, 0x00, 0x0B, 0x03, 0x73, 0x00, 0x83, 0x00, 0x0C, 0x00, 0x0D,
    0x00, 0x08, 0x11, 0x1F, 0x88, 0x89, 0x00, 0x0E, 0xDC, 0xCC, 0x6E, 0xE6, 0xDD, 0xDD, 0xD9, 0x99,
    0xBB, 0xBB, 0x67, 0x63, 0x6E, 0x0E, 0xEC, 0xCC, 0xDD, 0xDC, 0x99, 0x9F, 0xBB, 0xB9, 0x33, 0x3E,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x71, 0x02, 0x4D, 0x01, 0xC1, 0xFF, 0x0D, 0x00, 0xD3, 0x05, 0xF9, 0x00, 0x00,
};

/// Read masks ORed into I/O registers: bits the hardware does not implement
/// (or always reads back) return one. Each constant documents one register.
pub const sc_mask: u8 = 0x7e; // SC: bits 1-6 read 1, shift-clock phase bit reads 0 here
pub const tac_mask: u8 = 0xf8; // TAC: only clock select and enable exist
pub const if_mask: u8 = 0xe0; // IF: only the five interrupt flags exist
pub const key1_mask: u8 = 0x7e; // KEY1: speed flag in bit 7, speed switch in bit 0
pub const opri_mask: u8 = 0xfe; // OPRI: only bit 0 is stored
pub const svbk_mask: u8 = 0xf8; // SVBK: only three WRAM bank bits exist
pub const unk75_mask: u8 = 0x8f; // FF75: PCM12/34 latch bits, unused bits read 1

/// Applies the post-boot I/O and HRAM image left by the boot ROM.
///
/// DMG hardware leaves IF=1 and the unused HDMA/SVBK defaults (0xFF/1). CGB
/// hardware additionally initialises its exclusive registers and HRAM image;
/// in CGB mode DIV is 0x2F with palette indices at 0x80/0x00, while DMG
/// compatibility leaves DIV at 0x26 with its phase (mooneye boot_div-cgbABCDE)
/// and the boot ROM's faked 4-entry BG / 8-entry OBJ palette writes leave
/// BGPI=0x88 and OBPI=0x90.
pub fn initPostBoot(bus: anytype, cgb_hw: bool, cgb_mode: bool) void {
    bus.io[0x0f] = 1;
    bus.io[0x46] = 0xff;
    bus.io[0x55] = 0xff;
    bus.io[0x70] = 1;
    if (!cgb_hw) return;
    // CGB state shared by CGB mode and DMG compatibility: JOYP reads 0xFF,
    // the HDMA registers read 0xFF, VRAM bank 0 is mapped and the boot ROM's
    // HRAM image is left behind.
    bus.io[0x00] = 0xff;
    bus.io[0x4f] = 0;
    bus.io[0x50] = 0xff;
    bus.io[0x51] = 0xff;
    bus.io[0x52] = 0xff;
    bus.io[0x53] = 0xff;
    bus.io[0x54] = 0xff;
    if (cgb_mode) {
        // CGB mode: the boot ROM leaves DIV at 0x2F and palette indices at
        // 0x80/0x00.
        bus.timer.divider = 0x2f00;
        bus.io[0x68] = 0x80;
        bus.io[0x6a] = 0;
        bus.video.index[0] = 0x80;
        bus.video.index[1] = 0;
    } else {
        // DMG compatibility: the CGB boot ROM leaves DIV at 0x26 with this
        // phase (mooneye boot_div-cgbABCDE) and its faked 4-entry BG /
        // 8-entry OBJ palette writes leave BGPI=0x88 and OBPI=0x90.
        bus.timer.divider = 0x2674;
        bus.io[0x68] = 0x88;
        bus.io[0x6a] = 0x90;
        bus.video.index[0] = 0x88;
        bus.video.index[1] = 0x90;
    }
    bus.io[0x80..0xff].* = cgb_bios_hram;
}
