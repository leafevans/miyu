// SPDX-License-Identifier: MPL-2.0
//! Heuristic, allocation-free stack walking for `Debugger.stackTrace` and
//! `Debugger.finish`. Frames are derived from the live PC/SP, the ARM link
//! register and a bounded scan of plausible stack words; this is not a DWARF
//! or frame-pointer unwinder. Candidate rules and their false-positive /
//! false-negative trade-offs are documented on `trace`.

const Core = @import("../core.zig").Core;
const Symbols = @import("symbols.zig").Symbols;
const memory = @import("memory.zig");

/// Fixed-size heuristic stack frame. `symbol` borrows the attached symbol
/// table (null without symbols or when no symbol covers `pc`).
pub const Frame = struct {
    /// Logical PC of the frame.
    pc: u32,
    /// Stack pointer associated with the frame: the live SP for the current
    /// frame (and for a caller derived only from LR); the slot just past the
    /// saved return address for a caller found by scanning the stack.
    sp: u32,
    /// Symbol covering `pc`, if a symbol table is attached.
    symbol: ?[]const u8 = null,
};

/// Maximum number of stack words one heuristic scan inspects (GBA 64 words =
/// 256 bytes, GB 64 words = 128 bytes). Bounds false positives and work;
/// deeper callers are not reported.
pub const max_scan_words = 64;

fn stackPointer(core: *Core) u32 {
    return switch (core.*) {
        .gb => |*m| m.cpu.sp,
        .gba => |*m| m.cpu.r[13],
    };
}

/// Highest address (exclusive) a stack scan may read for the live SP, or null
/// when SP is not in a plausible stack area (GBA EWRAM/IWRAM; GB WRAM, echo
/// RAM or HRAM). Scans never read outside that area.
fn stackScanEnd(core: *Core) ?u32 {
    switch (core.*) {
        .gb => |*m| {
            const sp = m.cpu.sp;
            if (sp >= 0xff80) return 0x10000;
            if (sp >= 0xc000 and sp < 0xfe00) return 0xfe00;
            return null;
        },
        .gba => |*m| {
            const sp = m.cpu.r[13];
            if (sp >= 0x03000000 and sp < 0x04000000) return 0x04000000;
            if (sp >= 0x02000000 and sp < 0x02040000) return 0x02040000;
            return null;
        },
    }
}

/// Addresses treated as executable code by the heuristic unwinder: GBA ROM
/// (with its mirrors) and EWRAM/IWRAM, where small routines and copied code
/// live.
fn isGbaCodeAddress(addr: u32) bool {
    return (addr >= 0x08000000 and addr < 0x0e000000) or (addr >= 0x02000000 and addr < 0x04000000);
}

/// Validates a raw return address / LR value. Bit 0 is the Thumb marker and is
/// masked off; Thumb returns (bit 0 set) must be halfword aligned, ARM returns
/// (bit 0 clear) word aligned. Returns the target PC or null.
fn plausibleGbaReturn(raw: u32) ?u32 {
    const thumb = raw & 1 != 0;
    const pc = raw & 0xfffffffe;
    if (!isGbaCodeAddress(pc)) return null;
    if (!thumb and pc & 3 != 0) return null;
    return pc;
}

/// Plausible SM83 return address: ROM only (`0x0001..0x7fff`). Address 0 is
/// excluded because no ROM call can push it, so it usually means zeroed stack.
fn plausibleGbReturn(raw: u32) ?u32 {
    if (raw == 0 or raw >= 0x8000) return null;
    return raw;
}

fn gbaStackReturn(core: *Core) ?u32 {
    const sp = core.gba.cpu.r[13];
    const end = stackScanEnd(core) orelse return null;
    var slot = sp;
    var n: usize = 0;
    while (n < max_scan_words and slot + 4 <= end) : ({
        slot += 4;
        n += 1;
    }) {
        if (plausibleGbaReturn(memory.readWord32(core, slot))) |pc| return pc;
    }
    return null;
}

fn gbStackReturn(core: *Core) ?u32 {
    const sp = core.gb.cpu.sp;
    const end = stackScanEnd(core) orelse return null;
    var slot: u32 = sp;
    var n: usize = 0;
    while (n < max_scan_words and slot + 2 <= end) : ({
        slot += 2;
        n += 1;
    }) {
        if (plausibleGbReturn(memory.readWord16(core, slot))) |pc| return pc;
    }
    return null;
}

/// Best-effort return address of the function containing the current PC.
/// ARM/Thumb prefer LR (masked and validated) and fall back to stack words from
/// SP; SM83 only has the stack. Null when no plausible candidate exists. Used by
/// `Debugger.finish` to choose its stop PC before executing anything.
pub fn returnAddress(core: *Core) ?u32 {
    switch (core.*) {
        .gba => |*m| {
            if (plausibleGbaReturn(m.cpu.r[14])) |pc| return pc;
            return gbaStackReturn(core);
        },
        .gb => return gbStackReturn(core),
    }
}

fn symbolAt(symbols: ?*const Symbols, pc: u32) ?[]const u8 {
    const table = symbols orelse return null;
    return table.nameAt(pc);
}

fn frameSeen(frames: []const Frame, pc: u32) bool {
    for (frames) |frame| if (frame.pc == pc) return true;
    return false;
}

/// Fills `out` with the current frame first, then caller frames found by a
/// bounded, allocation-free heuristic; returns how many were written (at most
/// `out.len`). The current frame is `(pc, sp)` from the live registers. On
/// GBA the immediate caller comes from LR when it looks like code, then stack
/// words from SP are scanned for return addresses. On SM83 only stack words
/// from SP are scanned (little-endian); LR does not exist there.
///
/// This is not a DWARF or frame-pointer unwinder. A stack word is accepted when
/// it lands in a valid code region after masking bit 0 (GBA: ROM 0x08000000-
/// 0x0E000000 or EWRAM/IWRAM 0x02000000-0x04000000, with alignment checked;
/// GB: ROM 0x0001-0x7fff). Words that do not look like return addresses are
/// skipped: on ARM they are usually saved registers, on SM83 locals or pushed
/// data. A candidate that repeats a frame already in `out` ends the scan to
/// avoid cycles; the scan also stops at `out.len`, after `max_scan_words`
/// words, or at the end of the plausible stack area. False positives (a data
/// word that looks like code) and false negatives (return addresses outside
/// the accepted regions, deep stacks, or code running from other memory) are
/// possible. `finish` uses the same candidate rules through `returnAddress`.
/// `symbol` is filled from the borrowed `symbols` table, if any.
pub fn trace(core: *Core, symbols: ?*const Symbols, out: []Frame) usize {
    if (out.len == 0) return 0;
    const current_pc = core.pc();
    const current_sp = stackPointer(core);
    out[0] = .{ .pc = current_pc, .sp = current_sp, .symbol = symbolAt(symbols, current_pc) };
    var count: usize = 1;
    if (core.* == .gba and count < out.len) {
        if (plausibleGbaReturn(core.gba.cpu.r[14])) |pc| {
            if (!frameSeen(out[0..count], pc)) {
                out[count] = .{ .pc = pc, .sp = current_sp, .symbol = symbolAt(symbols, pc) };
                count += 1;
            }
        }
    }
    if (count >= out.len) return count;
    const end = stackScanEnd(core) orelse return count;
    var slot = current_sp;
    var n: usize = 0;
    switch (core.*) {
        .gba => while (count < out.len and n < max_scan_words and slot + 4 <= end) : ({
            slot += 4;
            n += 1;
        }) {
            const candidate = plausibleGbaReturn(memory.readWord32(core, slot)) orelse continue;
            if (frameSeen(out[0..count], candidate)) break;
            out[count] = .{ .pc = candidate, .sp = slot + 4, .symbol = symbolAt(symbols, candidate) };
            count += 1;
        },
        .gb => while (count < out.len and n < max_scan_words and slot + 2 <= end) : ({
            slot += 2;
            n += 1;
        }) {
            const candidate = plausibleGbReturn(memory.readWord16(core, slot)) orelse continue;
            if (frameSeen(out[0..count], candidate)) break;
            out[count] = .{ .pc = candidate, .sp = slot + 2, .symbol = symbolAt(symbols, candidate) };
            count += 1;
        },
    }
    return count;
}
