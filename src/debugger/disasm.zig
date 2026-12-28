// SPDX-License-Identifier: MPL-2.0
//! Pure instruction decoding and formatting for the debugger. Decoding reads
//! only through the CPU byte map using byte reads (`memory.peek`): no EEPROM or
//! RTC GPIO clocking and no extra state advancement. GBA IO/save byte reads keep
//! their normal read side effects, so treat disassembly of those addresses as
//! observational rather than completely side-effect free. Unsupported or
//! unallocated encodings become `.db`/`.hword`/`.word` data directives so no
//! instruction is invented.

const std = @import("std");
const Core = @import("../core.zig").Core;
const memory = @import("memory.zig");

/// Instruction set selected from the current CPU mode.
pub const Isa = enum { sm83, arm, thumb };

/// One decoded instruction: fetch address, ISA, width and formatted text.
/// The inline buffer survives copies; `text()` borrows the value and is
/// invalidated on re-decode.
pub const Instruction = struct {
    /// Logical decode address; GB addresses are masked to 16 bits.
    address: u32,
    /// Instruction set decoded for this fetch.
    isa: Isa,
    /// Fetch width in bytes, 1 to 4.
    size: u8,
    /// Raw fetched bytes; only the first `size` are meaningful.
    bytes: [4]u8 = @splat(0),
    /// Inline formatted text buffer; sized for a full ARM register list.
    buffer: [128]u8 = undefined,
    len: usize = 0,

    /// Mnemonic and operands; invalidated on re-decode or destroy.
    pub fn text(self: *const Instruction) []const u8 {
        return self.buffer[0..self.len];
    }

    fn print(self: *Instruction, comptime fmt: []const u8, args: anytype) void {
        self.len = (std.fmt.bufPrint(&self.buffer, fmt, args) catch unreachable).len;
    }
};

/// Decodes one instruction in the current CPU mode using only byte reads of the
/// CPU map (`peek`; no save/GPIO clocking), so it has no side effects.
///
/// Coverage and syntax:
/// - SM83: all 245 defined main opcodes and all 256 CB opcodes. The 11
///   undefined main opcodes (D3, DB, DD, E3, E4, EB, EC, ED, F4, FC, FD) are
///   emitted as `.db $xx`. Lowercase mnemonics, `$xx`/`$xxxx` hex literals,
///   `ld a, $2a`, `jr $0102`, `bit 7, h` style. Illegal / unsupported
///   encodings are data directives at their real width.
/// - Thumb: the Thumb-1 instruction set: immediate shifts, add/sub register
///   and 3-bit immediate, mov/cmp/add/sub 8-bit immediate, ALU register ops,
///   high-register add/cmp/mov, BX/BLX, PC-relative load, register-offset and
///   immediate-offset word/byte/halfword loads and stores, sign-extended
///   loads, SP-relative load/store, ADR, ADD Rd,SP,#imm, ADD/SUB SP, SXTH/SXTB/
///   UXTH/UXTB, PUSH/POP, CPS, REV/REV16/REVSH, BKPT, STMIA/LDMIA, conditional
///   and unconditional branches, SWI, and the 32-bit BL/BLX pair. NOP
///   (0x46C0) is printed as `nop`. Encodings not in that list (CBZ/CBNZ,
///   SETEND, Thumb-2, unallocated patterns such as 0xDE00, stray second
///   halfwords) are emitted as `.hword 0x....` at width 2.
/// - ARM: data processing with rotated immediate / immediate shift / register
///   shift (and, eor, sub, rsb, add, adc, sbc, rsc, tst, teq, cmp, cmn, orr,
///   mov, bic, mvn, optional S and condition suffix), MUL/MLA, long multiplies
///   (UMULL/UMLAL/SMULL/SMLAL), SWP/SWPB, MRS/MSR, halfword/signed byte/halfword
///   transfers (LDRH/STRH/LDRSB/LDRSH), single data transfer LDR/STR/LDRB/STRB
///   with immediate or register offset and pre/post-index/writeback, LDM/STM,
///   B/BL, BX, BLX register and BLX immediate, SWI, and `nop` for `mov r0, r0`.
///   Coprocessor, DSP/media, Thumb-2 and other ARMv5+ encodings are emitted as
///   `.word 0x........`.
///
/// Condition suffixes follow the base mnemonic: `addeq`, `addseq`, `ldrbeq`,
/// `ldmiaeq`, `bleq`, `swieq`. Register lists are `{r0, r1, lr}`. Unsupported
/// encodings always fall back to `.db`/`.hword`/`.word` data so no instruction
/// is invented.
pub fn disassemble(core: *Core, addr: u32) Instruction {
    var ins: Instruction = switch (core.*) {
        .gb => .{ .address = addr & 0xffff, .isa = .sm83, .size = sm83Size(memory.peek(core, addr)) },
        .gba => |*m| if (m.cpu.cpsr & 32 != 0) blk: {
            const h1 = memory.readWord16(core, addr);
            var size: u8 = 2;
            if ((h1 & 0xf800) == 0xf000) {
                const h2 = memory.readWord16(core, addr +% 2);
                if ((h2 & 0xe800) == 0xe800) size = 4; // BL / BLX pair
            }
            break :blk .{ .address = addr, .isa = .thumb, .size = size };
        } else .{ .address = addr, .isa = .arm, .size = 4 },
    };
    for (ins.bytes[0..ins.size], 0..) |*b, i| b.* = memory.peek(core, addr +% @as(u32, @intCast(i)));
    switch (ins.isa) {
        .sm83 => decodeSm83(&ins),
        .thumb => decodeThumb(&ins, std.mem.readInt(u16, ins.bytes[0..2], .little), if (ins.size == 4) std.mem.readInt(u16, ins.bytes[2..4], .little) else 0),
        .arm => decodeArm(&ins, std.mem.readInt(u32, &ins.bytes, .little)),
    }
    return ins;
}

/// SM83 instruction width in bytes from its main opcode; CB-prefixed forms are
/// two bytes and every other opcode falls in the 1-byte or 3-byte classes.
fn sm83Size(op: u8) u8 {
    return switch (op) {
        0x01, 0x08, 0x11, 0x21, 0x31, 0xc2, 0xc3, 0xc4, 0xca, 0xcc, 0xcd, 0xd2, 0xd4, 0xda, 0xdc, 0xea, 0xfa => 3,
        0x06, 0x0e, 0x10, 0x16, 0x18, 0x1e, 0x20, 0x26, 0x28, 0x2e, 0x30, 0x36, 0x38, 0x3e, 0xc6, 0xcb, 0xce, 0xd6, 0xde, 0xe0, 0xe6, 0xe8, 0xee, 0xf0, 0xf6, 0xf8, 0xfe => 2,
        else => 1,
    };
}

const sm83_registers = [_][]const u8{ "b", "c", "d", "e", "h", "l", "(hl)", "a" };

fn decodeSm83(ins: *Instruction) void {
    const reg = sm83_registers;
    const pairs = [_][]const u8{ "bc", "de", "hl", "sp" };
    const stack_pairs = [_][]const u8{ "bc", "de", "hl", "af" };
    const alu_ops = [_][]const u8{ "add a,", "adc a,", "sub", "sbc a,", "and", "xor", "or", "cp" };
    const condition_names = [_][]const u8{ "nz", "z", "nc", "c" };
    const op = ins.bytes[0];
    const reg_field = (op >> 3) & 7;
    const imm8 = ins.bytes[1];
    const imm16 = std.mem.readInt(u16, ins.bytes[1..3], .little);
    const cond_index = (op >> 3) & 3;
    const pc_after = @as(u16, @truncate(ins.address)) +% 2;
    const jr_target = pc_after +% @as(u16, @bitCast(@as(i16, @as(i8, @bitCast(imm8)))));
    switch (op) {
        0x00 => ins.print("nop", .{}),
        0x10 => ins.print("stop", .{}),
        0x76 => ins.print("halt", .{}),
        0xf3 => ins.print("di", .{}),
        0xfb => ins.print("ei", .{}),
        0x07 => ins.print("rlca", .{}),
        0x0f => ins.print("rrca", .{}),
        0x17 => ins.print("rla", .{}),
        0x1f => ins.print("rra", .{}),
        0x27 => ins.print("daa", .{}),
        0x2f => ins.print("cpl", .{}),
        0x37 => ins.print("scf", .{}),
        0x3f => ins.print("ccf", .{}),
        0x01, 0x11, 0x21, 0x31 => ins.print("ld {s}, ${x:0>4}", .{ pairs[reg_field >> 1], imm16 }),
        0x03, 0x13, 0x23, 0x33 => ins.print("inc {s}", .{pairs[reg_field >> 1]}),
        0x0b, 0x1b, 0x2b, 0x3b => ins.print("dec {s}", .{pairs[reg_field >> 1]}),
        0x02 => ins.print("ld (bc), a", .{}),
        0x12 => ins.print("ld (de), a", .{}),
        0x22 => ins.print("ld (hl+), a", .{}),
        0x32 => ins.print("ld (hl-), a", .{}),
        0x0a => ins.print("ld a, (bc)", .{}),
        0x1a => ins.print("ld a, (de)", .{}),
        0x2a => ins.print("ld a, (hl+)", .{}),
        0x3a => ins.print("ld a, (hl-)", .{}),
        0x04, 0x0c, 0x14, 0x1c, 0x24, 0x2c, 0x34, 0x3c => ins.print("inc {s}", .{reg[reg_field]}),
        0x05, 0x0d, 0x15, 0x1d, 0x25, 0x2d, 0x35, 0x3d => ins.print("dec {s}", .{reg[reg_field]}),
        0x06, 0x0e, 0x16, 0x1e, 0x26, 0x2e, 0x36, 0x3e => ins.print("ld {s}, ${x:0>2}", .{ reg[reg_field], imm8 }),
        0x08 => ins.print("ld (${x:0>4}), sp", .{imm16}),
        0x09, 0x19, 0x29, 0x39 => ins.print("add hl, {s}", .{pairs[reg_field >> 1]}),
        0xc1, 0xd1, 0xe1, 0xf1 => ins.print("pop {s}", .{stack_pairs[(op >> 4) & 3]}),
        0xc5, 0xd5, 0xe5, 0xf5 => ins.print("push {s}", .{stack_pairs[(op >> 4) & 3]}),
        0xc0, 0xc8, 0xd0, 0xd8 => ins.print("ret {s}", .{condition_names[cond_index]}),
        0xc9 => ins.print("ret", .{}),
        0xd9 => ins.print("reti", .{}),
        0xc2, 0xca, 0xd2, 0xda => ins.print("jp {s}, ${x:0>4}", .{ condition_names[cond_index], imm16 }),
        0xc3 => ins.print("jp ${x:0>4}", .{imm16}),
        0xe9 => ins.print("jp (hl)", .{}),
        0xc4, 0xcc, 0xd4, 0xdc => ins.print("call {s}, ${x:0>4}", .{ condition_names[cond_index], imm16 }),
        0xcd => ins.print("call ${x:0>4}", .{imm16}),
        0xc6, 0xce, 0xd6, 0xde, 0xe6, 0xee, 0xf6, 0xfe => ins.print("{s} ${x:0>2}", .{ alu_ops[reg_field], imm8 }),
        0xc7, 0xcf, 0xd7, 0xdf, 0xe7, 0xef, 0xf7, 0xff => ins.print("rst ${x:0>2}", .{op & 0x38}),
        0x18 => ins.print("jr ${x:0>4}", .{jr_target}),
        0x20, 0x28, 0x30, 0x38 => ins.print("jr {s}, ${x:0>4}", .{ condition_names[cond_index], jr_target }),
        0x40...0x75, 0x77...0x7f => ins.print("ld {s}, {s}", .{ reg[reg_field], reg[op & 7] }),
        0x80...0xbf => ins.print("{s} {s}", .{ alu_ops[reg_field], reg[op & 7] }),
        0xea => ins.print("ld (${x:0>4}), a", .{imm16}),
        0xfa => ins.print("ld a, (${x:0>4})", .{imm16}),
        0xe0 => ins.print("ldh ($ff00+${x:0>2}), a", .{imm8}),
        0xf0 => ins.print("ldh a, ($ff00+${x:0>2})", .{imm8}),
        0xe2 => ins.print("ldh ($ff00+c), a", .{}),
        0xf2 => ins.print("ldh a, ($ff00+c)", .{}),
        0xe8 => ins.print("add sp, {s}${x:0>2}", .{ if (imm8 & 0x80 != 0) "-" else "+", if (imm8 & 0x80 != 0) @as(u8, 0 -% imm8) else imm8 }),
        0xf8 => ins.print("ld hl, sp{s}${x:0>2}", .{ if (imm8 & 0x80 != 0) "-" else "+", if (imm8 & 0x80 != 0) @as(u8, 0 -% imm8) else imm8 }),
        0xf9 => ins.print("ld sp, hl", .{}),
        0xcb => {
            const shifts = [_][]const u8{ "rlc", "rrc", "rl", "rr", "sla", "sra", "swap", "srl" };
            const group = [_][]const u8{ "bit", "res", "set" };
            const bit = (imm8 >> 3) & 7;
            if (imm8 < 64) return ins.print("{s} {s}", .{ shifts[bit], reg[imm8 & 7] });
            ins.print("{s} {d}, {s}", .{ group[(imm8 >> 6) - 1], bit, reg[imm8 & 7] });
        },
        // The 11 undefined opcodes (D3, DB, DD, E3, E4, EB, EC, ED, F4, FC, FD)
        // have no SM83 instruction; keep them as data.
        else => ins.print(".db ${x:0>2}", .{op}),
    }
}

const condition_suffixes = [_][]const u8{ "eq", "ne", "cs", "cc", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "" };

/// Sign-extends the low `bits` bits of `op` and returns the 32-bit two's
/// complement pattern used for branch targets.
fn signedOffset(comptime bits: comptime_int, op: u32) u32 {
    const value: i32 = @bitCast(op << (32 - bits));
    return @bitCast(value >> (32 - bits));
}

const arm_register_names = [_][]const u8{ "r0", "r1", "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "r12", "sp", "lr", "pc" };

/// Formats a 16-bit register mask as `r0, r1, lr` into `buf` (which must hold
/// at least 96 bytes) and returns the used slice. Empty masks format as an
/// empty list; callers place the surrounding braces.
fn appendRegisterList(buf: []u8, mask: u16) []const u8 {
    var len: usize = 0;
    var first = true;
    for (0..16) |i| {
        if (mask & (@as(u16, 1) << @intCast(i)) == 0) continue;
        if (!first) {
            buf[len] = ',';
            buf[len + 1] = ' ';
            len += 2;
        }
        first = false;
        const name = arm_register_names[i];
        @memcpy(buf[len..][0..name.len], name);
        len += name.len;
    }
    return buf[0..len];
}

const thumb_alu_opcodes = [_][]const u8{ "ands", "eors", "lsls", "lsrs", "asrs", "adcs", "sbcs", "rors", "tst", "negs", "cmp", "cmn", "orrs", "muls", "bics", "mvns" };
const thumb_register_ops = [_][]const u8{ "str", "strh", "strb", "ldrsb", "ldr", "ldrh", "ldrb", "ldrsh" };
const thumb_extend_opcodes = [_][]const u8{ "sxth", "sxtb", "uxth", "uxtb" };

fn decodeThumb(ins: *Instruction, op: u16, op2: u16) void {
    const imm_ops = [_][]const u8{ "movs", "cmp", "adds", "subs" };
    const pc = ins.address +% 4;
    const rd = op & 7;
    const rs = (op >> 3) & 7;
    switch (op) {
        0x0000...0x07ff => ins.print("lsls r{d}, r{d}, #{d}", .{ rd, rs, (op >> 6) & 31 }),
        0x0800...0x0fff => {
            const amount = (op >> 6) & 31;
            ins.print("lsrs r{d}, r{d}, #{d}", .{ rd, rs, if (amount == 0) @as(u16, 32) else amount });
        },
        0x1000...0x17ff => {
            const amount = (op >> 6) & 31;
            ins.print("asrs r{d}, r{d}, #{d}", .{ rd, rs, if (amount == 0) @as(u16, 32) else amount });
        },
        0x1800...0x1fff => {
            const kind = (op >> 9) & 3;
            const other = (op >> 6) & 7;
            switch (kind) {
                0 => ins.print("adds r{d}, r{d}, r{d}", .{ rd, rs, other }),
                1 => ins.print("subs r{d}, r{d}, r{d}", .{ rd, rs, other }),
                2 => ins.print("adds r{d}, r{d}, #{d}", .{ rd, rs, other }),
                3 => ins.print("subs r{d}, r{d}, #{d}", .{ rd, rs, other }),
                else => unreachable,
            }
        },
        0x2000...0x3fff => ins.print("{s} r{d}, #{d}", .{ imm_ops[(op >> 11) & 3], (op >> 8) & 7, op & 255 }),
        0x4000...0x43ff => ins.print("{s} r{d}, r{d}", .{ thumb_alu_opcodes[(op >> 6) & 15], rd, rs }),
        0x4400...0x47ff => {
            const kind = (op >> 8) & 3;
            if (kind == 3) {
                const rm = (op >> 3) & 15;
                if (op & 0x80 != 0) ins.print("blx r{d}", .{rm}) else ins.print("bx r{d}", .{rm});
            } else {
                const hi_rd = (@as(u16, (op >> 7) & 1) << 3) | rd;
                const hi_rs = (@as(u16, (op >> 6) & 1) << 3) | rs;
                switch (kind) {
                    0 => ins.print("add r{d}, r{d}", .{ hi_rd, hi_rs }),
                    1 => ins.print("cmp r{d}, r{d}", .{ hi_rd, hi_rs }),
                    2 => if (op == 0x46c0) ins.print("nop", .{}) else ins.print("mov r{d}, r{d}", .{ hi_rd, hi_rs }),
                    else => unreachable,
                }
            }
        },
        0x4800...0x4fff => ins.print("ldr r{d}, [pc, #{d}]", .{ (op >> 8) & 7, (op & 255) * 4 }),
        0x5000...0x5fff => ins.print("{s} r{d}, [r{d}, r{d}]", .{ thumb_register_ops[(op >> 9) & 7], rd, rs, (op >> 6) & 7 }),
        0x6000...0x67ff => ins.print("str r{d}, [r{d}, #{d}]", .{ rd, rs, ((op >> 6) & 31) * 4 }),
        0x6800...0x6fff => ins.print("ldr r{d}, [r{d}, #{d}]", .{ rd, rs, ((op >> 6) & 31) * 4 }),
        0x7000...0x77ff => ins.print("strb r{d}, [r{d}, #{d}]", .{ rd, rs, (op >> 6) & 31 }),
        0x7800...0x7fff => ins.print("ldrb r{d}, [r{d}, #{d}]", .{ rd, rs, (op >> 6) & 31 }),
        0x8000...0x87ff => ins.print("strh r{d}, [r{d}, #{d}]", .{ rd, rs, ((op >> 6) & 31) * 2 }),
        0x8800...0x8fff => ins.print("ldrh r{d}, [r{d}, #{d}]", .{ rd, rs, ((op >> 6) & 31) * 2 }),
        0x9000...0x97ff => ins.print("str r{d}, [sp, #{d}]", .{ (op >> 8) & 7, (op & 255) * 4 }),
        0x9800...0x9fff => ins.print("ldr r{d}, [sp, #{d}]", .{ (op >> 8) & 7, (op & 255) * 4 }),
        0xa000...0xa7ff => ins.print("adr r{d}, 0x{x:0>8}", .{ (op >> 8) & 7, (pc & 0xfffffffc) +% (@as(u32, op & 255) << 2) }),
        0xa800...0xafff => ins.print("add r{d}, sp, #{d}", .{ (op >> 8) & 7, (op & 255) * 4 }),
        0xb000...0xb07f => ins.print("add sp, #{d}", .{(op & 0x7f) * 4}),
        0xb080...0xb0ff => ins.print("sub sp, #{d}", .{(op & 0x7f) * 4}),
        0xb200...0xb2ff => ins.print("{s} r{d}, r{d}", .{ thumb_extend_opcodes[(op >> 6) & 3], rd, rs }),
        0xb400...0xb5ff => {
            var list_buf: [96]u8 = undefined;
            const mask: u16 = (op & 0xff) | (if (op & 0x100 != 0) @as(u16, 0x4000) else 0);
            ins.print("push {{{s}}}", .{appendRegisterList(&list_buf, mask)});
        },
        0xb600...0xb6ff => {
            if ((op & 0xffe0) == 0xb660 and (((op >> 3) & 3) == 0 or ((op >> 3) & 3) == 2)) {
                const enable = ((op >> 3) & 3) == 0;
                var flags: [3]u8 = undefined;
                var flen: usize = 0;
                if (op & 4 != 0) {
                    flags[flen] = 'a';
                    flen += 1;
                }
                if (op & 2 != 0) {
                    flags[flen] = 'i';
                    flen += 1;
                }
                if (op & 1 != 0) {
                    flags[flen] = 'f';
                    flen += 1;
                }
                const op_name: []const u8 = if (enable) "cpsie" else "cpsid";
                if (flen == 0) ins.print("{s}", .{op_name}) else ins.print("{s} {s}", .{ op_name, flags[0..flen] });
            } else ins.print(".hword 0x{x:0>4}", .{op});
        },
        0xba00...0xbaff => {
            const kind = (op >> 6) & 3;
            const name: ?[]const u8 = switch (kind) {
                0 => "rev",
                1 => "rev16",
                3 => "revsh",
                else => null,
            };
            if (name) |n| ins.print("{s} r{d}, r{d}", .{ n, rd, rs }) else ins.print(".hword 0x{x:0>4}", .{op});
        },
        0xbc00...0xbdff => {
            var list_buf: [96]u8 = undefined;
            const mask: u16 = (op & 0xff) | (if (op & 0x100 != 0) @as(u16, 0x8000) else 0);
            ins.print("pop {{{s}}}", .{appendRegisterList(&list_buf, mask)});
        },
        0xbe00...0xbeff => ins.print("bkpt #{d}", .{op & 255}),
        0xc000...0xc7ff => {
            var list_buf: [96]u8 = undefined;
            ins.print("stmia r{d}!, {{{s}}}", .{ (op >> 8) & 7, appendRegisterList(&list_buf, op & 0xff) });
        },
        0xc800...0xcfff => {
            var list_buf: [96]u8 = undefined;
            ins.print("ldmia r{d}!, {{{s}}}", .{ (op >> 8) & 7, appendRegisterList(&list_buf, op & 0xff) });
        },
        0xd000...0xddff => ins.print("b{s} 0x{x:0>8}", .{ condition_suffixes[(op >> 8) & 15], pc +% (signedOffset(8, op) << 1) }),
        0xdf00...0xdfff => ins.print("swi #{d}", .{op & 255}),
        0xe000...0xe7ff => ins.print("b 0x{x:0>8}", .{pc +% (signedOffset(11, op) << 1)}),
        0xf000...0xf7ff => {
            if (ins.size == 4 and (op2 & 0xe800) == 0xe800) {
                const hi: u32 = op & 0x7ff;
                const lo: u32 = op2 & 0x7ff;
                const offset = signedOffset(23, (hi << 12) | (lo << 1));
                if ((op2 & 0xf800) == 0xe800) {
                    ins.print("blx 0x{x:0>8}", .{(((ins.address +% 4) & 0xfffffffc) +% offset) & 0xfffffffc});
                } else {
                    ins.print("bl 0x{x:0>8}", .{ins.address +% 4 +% offset});
                }
            } else ins.print(".hword 0x{x:0>4}", .{op});
        },
        // Unallocated Thumb-1 encodings (e.g. 0xDE00), CBZ/CBNZ (ARMv7),
        // SETEND (ARMv6), Thumb-2 and stray second halfwords stay as data.
        else => ins.print(".hword 0x{x:0>4}", .{op}),
    }
}

const arm_data_opcodes = [_][]const u8{ "and", "eor", "sub", "rsb", "add", "adc", "sbc", "rsc", "tst", "teq", "cmp", "cmn", "orr", "mov", "bic", "mvn" };

/// Formats `cpsr_c` / `spsr_fc` style PSR names into `buf` (at least 12 bytes).
fn armPsrName(buf: []u8, spsr: bool, mask: u32) []const u8 {
    var len: usize = 0;
    const root = if (spsr) "spsr" else "cpsr";
    @memcpy(buf[len..][0..root.len], root);
    len += root.len;
    // Callers pass the 4-bit MSR field mask (bit 0 = control, 1 = extension,
    // 2 = status, 3 = flags); fields follow one underscore, e.g. cpsr_cf.
    if (mask & 15 != 0) {
        buf[len] = '_';
        len += 1;
        const fields = "cxsf";
        for (0..4) |i| {
            if (mask & (@as(u32, 1) << @intCast(i)) != 0) {
                buf[len] = fields[i];
                len += 1;
            }
        }
    }
    return buf[0..len];
}

fn armRotatedImmediate(op: u32) u32 {
    const rot: u5 = @intCast(((op >> 8) & 15) * 2);
    const imm8: u32 = op & 0xff;
    if (rot == 0) return imm8;
    return (imm8 >> rot) | (imm8 << (0 -% rot));
}

fn decodeArm(ins: *Instruction, op: u32) void {
    if (op == 0xe1a00000) return ins.print("nop", .{});
    const code: u4 = @truncate(op >> 28);
    const cc: []const u8 = if (code == 15) "" else condition_suffixes[code];
    if (code == 15) {
        // Unconditional space: BLX(1) immediate (1111 101H imm24) and SWI.
        if (op & 0xfe000000 == 0xfa000000) {
            const h: u32 = (op >> 24) & 1;
            const target = (ins.address +% 8 +% (signedOffset(24, op) << 2) +% (h << 1)) & 0xfffffffc;
            return ins.print("blx 0x{x:0>8}", .{target});
        }
        if (op & 0x0f000000 == 0x0f000000) return ins.print("swi #{d}", .{op & 0xffffff});
        return ins.print(".word 0x{x:0>8}", .{op});
    }
    if (op & 0x0f000000 == 0x0f000000) return ins.print("swi{s} #{d}", .{ cc, op & 0xffffff });
    if (op & 0x0ffffff0 == 0x012fff10) return ins.print("bx{s} r{d}", .{ cc, op & 15 });
    if (op & 0x0ffffff0 == 0x012fff30) return ins.print("blx{s} r{d}", .{ cc, op & 15 });
    if (op & 0x0e000000 == 0x0a000000) {
        const target = ins.address +% 8 +% (signedOffset(24, op) << 2);
        return ins.print("{s}{s} 0x{x:0>8}", .{ if (op & 0x01000000 != 0) "bl" else "b", cc, target });
    }
    const group = (op >> 25) & 7;
    switch (group) {
        0, 1 => {
            // Multiply and multiply-accumulate: bits 27:22 = 0, bits 7:4 = 1001.
            if ((op & 0x0fc00000) == 0 and (op & 0xf0) == 0x90) {
                const accumulate = (op >> 21) & 1 != 0;
                const set_flags = (op >> 20) & 1 != 0;
                const rd = (op >> 16) & 15;
                const rn = (op >> 12) & 15;
                const rs = (op >> 8) & 15;
                const rm = op & 15;
                if (accumulate) return ins.print("mla{s}{s} r{d}, r{d}, r{d}, r{d}", .{ if (set_flags) "s" else "", cc, rd, rm, rs, rn });
                return ins.print("mul{s}{s} r{d}, r{d}, r{d}", .{ if (set_flags) "s" else "", cc, rd, rm, rs });
            }
            // Long multiplies: bits 27:23 = 00001, bits 7:4 = 1001. Bit 22 set
            // selects the signed form (SMULL/SMLAL), clear the unsigned form.
            if ((op & 0x0f8000f0) == 0x00800090) {
                const signed = (op >> 22) & 1 != 0;
                const accumulate = (op >> 21) & 1 != 0;
                const set_flags = (op >> 20) & 1 != 0;
                const rdhi = (op >> 16) & 15;
                const rdlo = (op >> 12) & 15;
                const rs = (op >> 8) & 15;
                const rm = op & 15;
                const base: []const u8 = if (signed)
                    (if (accumulate) "smlal" else "smull")
                else
                    (if (accumulate) "umlal" else "umull");
                return ins.print("{s}{s}{s} r{d}, r{d}, r{d}, r{d}", .{ base, if (set_flags) "s" else "", cc, rdlo, rdhi, rm, rs });
            }
            // SWP/SWPB: bits 27:23 = 00010, bits 21:20 = 00, bits 11:4 = 00001001.
            if ((op & 0x0fb00ff0) == 0x01000090) {
                const byte = (op >> 22) & 1 != 0;
                return ins.print("swp{s}{s} r{d}, r{d}, [r{d}]", .{ if (byte) "b" else "", cc, (op >> 12) & 15, op & 15, (op >> 16) & 15 });
            }
            // MRS: bits 27:23 = 00010, bits 21:20 = 00, Rn = 1111, bits 11:0 = 0.
            if ((op & 0x0fbf0fff) == 0x010f0000) {
                return ins.print("mrs{s} r{d}, {s}", .{ cc, (op >> 12) & 15, if (op & 0x00400000 != 0) "spsr" else "cpsr" });
            }
            // MSR register (00010 R 10 mask 1111 00000000 Rn) and immediate
            // (00110 R 10 mask 1111 rotate imm8) forms.
            if ((op & 0x0fb0fff0) == 0x0120f000) {
                var psr_buf: [16]u8 = undefined;
                return ins.print("msr{s} {s}, r{d}", .{ cc, armPsrName(&psr_buf, op & 0x00400000 != 0, (op >> 16) & 15), op & 15 });
            }
            if ((op & 0x0fb0f000) == 0x0320f000) {
                var psr_buf: [16]u8 = undefined;
                return ins.print("msr{s} {s}, #{d}", .{ cc, armPsrName(&psr_buf, op & 0x00400000 != 0, (op >> 16) & 15), armRotatedImmediate(op) });
            }
            // Halfword and signed byte/halfword transfers: bits 27:25 = 000,
            // bits 7:4 = 1001, bits 6:5 = kind (00 is multiply/SWP/undefined).
            if ((op & 0x0e000090) == 0x00000090) {
                const sh = (op >> 5) & 3;
                const load = (op >> 20) & 1 != 0;
                const base: ?[]const u8 = switch (sh) {
                    1 => if (load) "ldrh" else "strh",
                    2 => if (load) "ldrsb" else null,
                    3 => if (load) "ldrsh" else null,
                    else => null,
                };
                const mnemonic = base orelse return ins.print(".word 0x{x:0>8}", .{op});
                const pre = (op >> 24) & 1 != 0;
                const up = (op >> 23) & 1 != 0;
                const writeback = (op >> 21) & 1 != 0;
                const rn = (op >> 16) & 15;
                const rd = (op >> 12) & 15;
                var off_buf: [24]u8 = undefined;
                const off: []const u8 = if (op & 0x00400000 != 0) blk: {
                    const imm = ((op >> 4) & 0xf0) | (op & 0xf);
                    break :blk std.fmt.bufPrint(&off_buf, "#{s}{d}", .{ if (up or imm == 0) "" else "-", imm }) catch unreachable;
                } else blk: {
                    break :blk std.fmt.bufPrint(&off_buf, "{s}r{d}", .{ if (up) "" else "-", op & 15 }) catch unreachable;
                };
                var addr_buf: [40]u8 = undefined;
                const addr = if (pre)
                    std.fmt.bufPrint(&addr_buf, "[r{d}, {s}]{s}", .{ rn, off, if (writeback) "!" else "" }) catch unreachable
                else
                    std.fmt.bufPrint(&addr_buf, "[r{d}], {s}", .{ rn, off }) catch unreachable;
                return ins.print("{s}{s} r{d}, {s}", .{ mnemonic, cc, rd, addr });
            }
            // Data processing: cond 00 I opcode S Rn Rd operand2.
            const set_flags = (op >> 20) & 1 != 0;
            const opcode = (op >> 21) & 15;
            const test_only = opcode >= 8 and opcode <= 11;
            if (test_only and !set_flags) return ins.print(".word 0x{x:0>8}", .{op});
            const rn = (op >> 16) & 15;
            const rd = (op >> 12) & 15;
            var op2_buf: [48]u8 = undefined;
            var op2: []const u8 = undefined;
            if (op & 0x02000000 != 0) {
                op2 = std.fmt.bufPrint(&op2_buf, "#{d}", .{armRotatedImmediate(op)}) catch unreachable;
            } else {
                const rm = op & 15;
                const shift_type = (op >> 5) & 3;
                const shift_names = [_][]const u8{ "lsl", "lsr", "asr", "ror" };
                if (op & 0x10 != 0) {
                    // Register-specified shift; bit 7 must be zero.
                    if (op & 0x80 != 0) return ins.print(".word 0x{x:0>8}", .{op});
                    op2 = std.fmt.bufPrint(&op2_buf, "r{d}, {s} r{d}", .{ rm, shift_names[shift_type], (op >> 8) & 15 }) catch unreachable;
                } else {
                    const amount = (op >> 7) & 31;
                    if (amount == 0) {
                        if (shift_type == 0) {
                            op2 = std.fmt.bufPrint(&op2_buf, "r{d}", .{rm}) catch unreachable;
                        } else if (shift_type == 3) {
                            op2 = std.fmt.bufPrint(&op2_buf, "r{d}, rrx", .{rm}) catch unreachable;
                        } else {
                            op2 = std.fmt.bufPrint(&op2_buf, "r{d}, {s} #32", .{ rm, shift_names[shift_type] }) catch unreachable;
                        }
                    } else {
                        op2 = std.fmt.bufPrint(&op2_buf, "r{d}, {s} #{d}", .{ rm, shift_names[shift_type], amount }) catch unreachable;
                    }
                }
            }
            const base = arm_data_opcodes[opcode];
            if (test_only) return ins.print("{s}{s} r{d}, {s}", .{ base, cc, rn, op2 });
            const s_suffix: []const u8 = if (set_flags) "s" else "";
            // MOV (13) and MVN (15) have no Rn operand; BIC (14) has one.
            if (opcode == 13 or opcode == 15) return ins.print("{s}{s}{s} r{d}, {s}", .{ base, s_suffix, cc, rd, op2 });
            return ins.print("{s}{s}{s} r{d}, r{d}, {s}", .{ base, s_suffix, cc, rd, rn, op2 });
        },
        // Single data transfer: cond 01 I P U B W L Rn Rd offset12. I=0 (group
        // 2) is a 12-bit immediate, I=1 (group 3) a shifted register.
        2, 3 => {
            const pre = (op >> 24) & 1 != 0;
            const up = (op >> 23) & 1 != 0;
            const byte = (op >> 22) & 1 != 0;
            const writeback = (op >> 21) & 1 != 0;
            const load = (op >> 20) & 1 != 0;
            const rn = (op >> 16) & 15;
            const rd = (op >> 12) & 15;
            const base: []const u8 = if (load) (if (byte) "ldrb" else "ldr") else (if (byte) "strb" else "str");
            var off_buf: [40]u8 = undefined;
            const off: []const u8 = if (group == 2) blk: {
                const imm = op & 0xfff;
                break :blk std.fmt.bufPrint(&off_buf, "#{s}{d}", .{ if (up or imm == 0) "" else "-", imm }) catch unreachable;
            } else blk: {
                const rm = op & 15;
                const shift_type = (op >> 5) & 3;
                const shift_names = [_][]const u8{ "lsl", "lsr", "asr", "ror" };
                if (op & 0x10 != 0) {
                    // Register-specified shift: Rs lives in bits 11..8 and
                    // bit 7 must be clear.
                    if (op & 0x80 != 0) return ins.print(".word 0x{x:0>8}", .{op});
                    break :blk std.fmt.bufPrint(&off_buf, "{s}r{d}, {s} r{d}", .{ if (up) "" else "-", rm, shift_names[shift_type], (op >> 8) & 15 }) catch unreachable;
                }
                const amount = (op >> 7) & 31;
                if (amount == 0) {
                    if (shift_type == 0) {
                        break :blk std.fmt.bufPrint(&off_buf, "{s}r{d}", .{ if (up) "" else "-", rm }) catch unreachable;
                    } else if (shift_type == 3) {
                        break :blk std.fmt.bufPrint(&off_buf, "{s}r{d}, rrx", .{ if (up) "" else "-", rm }) catch unreachable;
                    }
                    break :blk std.fmt.bufPrint(&off_buf, "{s}r{d}, {s} #32", .{ if (up) "" else "-", rm, shift_names[shift_type] }) catch unreachable;
                }
                break :blk std.fmt.bufPrint(&off_buf, "{s}r{d}, {s} #{d}", .{ if (up) "" else "-", rm, shift_names[shift_type], amount }) catch unreachable;
            };
            var addr_buf: [64]u8 = undefined;
            const addr = if (pre)
                std.fmt.bufPrint(&addr_buf, "[r{d}, {s}]{s}", .{ rn, off, if (writeback) "!" else "" }) catch unreachable
            else
                std.fmt.bufPrint(&addr_buf, "[r{d}], {s}", .{ rn, off }) catch unreachable;
            return ins.print("{s}{s} r{d}, {s}", .{ base, cc, rd, addr });
        },
        4 => {
            const pre = (op >> 24) & 1 != 0;
            const up = (op >> 23) & 1 != 0;
            const user = (op >> 22) & 1 != 0;
            const writeback = (op >> 21) & 1 != 0;
            const load = (op >> 20) & 1 != 0;
            const rn = (op >> 16) & 15;
            const mode: []const u8 = if (pre) (if (up) "ib" else "db") else (if (up) "ia" else "da");
            var list_buf: [112]u8 = undefined;
            return ins.print("{s}{s}{s} r{d}{s}, {{{s}}}{s}", .{
                if (load) "ldm" else "stm",
                mode,
                cc,
                rn,
                if (writeback) "!" else "",
                appendRegisterList(&list_buf, @truncate(op)),
                if (user) "^" else "",
            });
        },
        else => return ins.print(".word 0x{x:0>8}", .{op}),
    }
}

fn expectDecoded(core: *Core, addr: u32, text: []const u8, size: u8) !void {
    const ins = disassemble(core, addr);
    try std.testing.expectEqual(size, ins.size);
    try std.testing.expectEqualStrings(text, ins.text());
    try std.testing.expectEqual(addr, ins.address);
}

fn putGba(rom: []u8, addr: u32, bytes: []const u8) void {
    const off: usize = @intCast(addr - 0x08000000);
    @memcpy(rom[off..][0..bytes.len], bytes);
}

test "SM83 disassembly covers the defined main and CB opcode spaces" {
    var rom: [0x800]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    const illegal = [_]u8{ 0xd3, 0xdb, 0xdd, 0xe3, 0xe4, 0xeb, 0xec, 0xed, 0xf4, 0xfc, 0xfd };
    var defined: usize = 0;
    for (0..256) |i| {
        const op: u8 = @intCast(i);
        const addr: u32 = 0x100 + @as(u32, @intCast(i)) * 4;
        const at: usize = @intCast(addr);
        rom[at] = op;
        rom[at + 1] = 0x34;
        rom[at + 2] = 0x12;
        const ins = disassemble(&core, addr);
        try std.testing.expectEqual(sm83Size(op), ins.size);
        try std.testing.expectEqual(addr, ins.address);
        try std.testing.expectEqual(op, ins.bytes[0]);
        try std.testing.expect(ins.size >= 1 and ins.size <= 3);
        if (op == 0xcb) {
            try std.testing.expectEqual(@as(u8, 0x34), ins.bytes[1]);
        }
        var is_illegal = false;
        for (illegal) |bad| {
            if (bad == op) is_illegal = true;
        }
        if (is_illegal) {
            try std.testing.expect(std.mem.startsWith(u8, ins.text(), ".db $"));
            try std.testing.expectEqual(@as(usize, 7), ins.text().len);
        } else {
            defined += 1;
            try std.testing.expect(ins.text().len > 0);
            try std.testing.expect(!std.mem.startsWith(u8, ins.text(), ".db"));
            try std.testing.expect(!std.mem.startsWith(u8, ins.text(), ".hword"));
        }
    }
    try std.testing.expectEqual(@as(usize, 245), defined);
    // CB-prefixed space: 256 two-byte instructions, none left as data.
    for (0..256) |i| {
        const v: u8 = @intCast(i);
        const addr: u32 = 0x500 + @as(u32, @intCast(i)) * 2;
        const at: usize = @intCast(addr);
        rom[at] = 0xcb;
        rom[at + 1] = v;
        const ins = disassemble(&core, addr);
        try std.testing.expectEqual(@as(u8, 2), ins.size);
        try std.testing.expectEqual(@as(u8, 0xcb), ins.bytes[0]);
        try std.testing.expectEqual(v, ins.bytes[1]);
        try std.testing.expect(ins.text().len > 0 and !std.mem.startsWith(u8, ins.text(), ".db"));
    }
}

test "SM83 disassembly formats representative instructions" {
    var rom: [0x200]u8 = @splat(0);
    const program = [_]u8{
        0x00, // nop
        0x3e, 0x2a, // ld a, $2a
        0xcd, 0x34, 0x12, // call $1234
        0xc4, 0x34, 0x12, // call nz, $1234
        0xdc, 0x34, 0x12, // call c, $1234
        0xc7, // rst $00
        0xff, // rst $38
        0xe0, 0x40, // ldh ($ff00+$40), a
        0xf0, 0x44, // ldh a, ($ff00+$44)
        0xe2, // ldh ($ff00+c), a
        0xf2, // ldh a, ($ff00+c)
        0xea, 0x00, 0xc0, // ld ($c000), a
        0xfa, 0x00, 0xc0, // ld a, ($c000)
        0x08, 0x00, 0xc0, // ld ($c000), sp
        0xe8, 0xfe, // add sp, -$02
        0xf8, 0x02, // ld hl, sp+$02
        0xc1, // pop bc
        0xf5, // push af
        0x22, // ld (hl+), a
        0x3a, // ld a, (hl-)
        0x09, // add hl, bc
        0x39, // add hl, sp
        0xcb, 0x7c, // bit 7, h
        0xcb, 0x00, // rlc b
        0xcb, 0x37, // swap a
        0xcb, 0x86, // res 0, (hl)
        0xcb, 0xc6, // set 0, (hl)
        0xd3, // .db $d3
        0x76, // halt
        0xd9, // reti
        0x01, 0x34, 0x12, // ld bc, $1234
        0x11, 0x78, 0x56, // ld de, $5678
        0x21, 0xbc, 0x9a, // ld hl, $9abc
        0x31, 0xf0, 0xdf, // ld sp, $dff0
        0x34, // inc (hl)
        0x35, // dec (hl)
        0x36, 0x12, // ld (hl), $12
        0x0a, // ld a, (bc)
        0x12, // ld (de), a
        0x07, // rlca
        0x0f, // rrca
        0x17, // rla
        0x1f, // rra
        0x27, // daa
        0x2f, // cpl
        0x37, // scf
        0x3f, // ccf
        0x80, // add a, b
        0xc6, 0x12, // add a, $12
        0x90, // sub b
        0xd6, 0x12, // sub $12
        0xa0, // and b
        0xe6, 0x12, // and $12
        0xa8, // xor b
        0xee, 0x12, // xor $12
        0xb0, // or b
        0xf6, 0x12, // or $12
        0xb8, // cp b
        0xfe, 0x12, // cp $12
        0x40, // ld b, b
        0x77, // ld (hl), a
        0x7e, // ld a, (hl)
        0xc0, // ret nz
        0xc8, // ret z
        0xd0, // ret nc
        0xd8, // ret c
        0xc2, 0x34, 0x12, // jp nz, $1234
        0xca, 0x34, 0x12, // jp z, $1234
        0xc3, 0x34, 0x12, // jp $1234
        0xcd, 0x20, 0x01, // call $0120
        0xc9, // ret
    };
    @memcpy(rom[0x100..][0..program.len], &program);
    rom[0x1c0] = 0x28;
    rom[0x1c1] = 0x02;
    rom[0x1c2] = 0x20;
    rom[0x1c3] = 0xfe;
    var core = try Core.init(.gb, &rom);
    const Case = struct { text: []const u8, size: u8 };
    const cases = [_]Case{
        .{ .text = "nop", .size = 1 },
        .{ .text = "ld a, $2a", .size = 2 },
        .{ .text = "call $1234", .size = 3 },
        .{ .text = "call nz, $1234", .size = 3 },
        .{ .text = "call c, $1234", .size = 3 },
        .{ .text = "rst $00", .size = 1 },
        .{ .text = "rst $38", .size = 1 },
        .{ .text = "ldh ($ff00+$40), a", .size = 2 },
        .{ .text = "ldh a, ($ff00+$44)", .size = 2 },
        .{ .text = "ldh ($ff00+c), a", .size = 1 },
        .{ .text = "ldh a, ($ff00+c)", .size = 1 },
        .{ .text = "ld ($c000), a", .size = 3 },
        .{ .text = "ld a, ($c000)", .size = 3 },
        .{ .text = "ld ($c000), sp", .size = 3 },
        .{ .text = "add sp, -$02", .size = 2 },
        .{ .text = "ld hl, sp+$02", .size = 2 },
        .{ .text = "pop bc", .size = 1 },
        .{ .text = "push af", .size = 1 },
        .{ .text = "ld (hl+), a", .size = 1 },
        .{ .text = "ld a, (hl-)", .size = 1 },
        .{ .text = "add hl, bc", .size = 1 },
        .{ .text = "add hl, sp", .size = 1 },
        .{ .text = "bit 7, h", .size = 2 },
        .{ .text = "rlc b", .size = 2 },
        .{ .text = "swap a", .size = 2 },
        .{ .text = "res 0, (hl)", .size = 2 },
        .{ .text = "set 0, (hl)", .size = 2 },
        .{ .text = ".db $d3", .size = 1 },
        .{ .text = "halt", .size = 1 },
        .{ .text = "reti", .size = 1 },
        .{ .text = "ld bc, $1234", .size = 3 },
        .{ .text = "ld de, $5678", .size = 3 },
        .{ .text = "ld hl, $9abc", .size = 3 },
        .{ .text = "ld sp, $dff0", .size = 3 },
        .{ .text = "inc (hl)", .size = 1 },
        .{ .text = "dec (hl)", .size = 1 },
        .{ .text = "ld (hl), $12", .size = 2 },
        .{ .text = "ld a, (bc)", .size = 1 },
        .{ .text = "ld (de), a", .size = 1 },
        .{ .text = "rlca", .size = 1 },
        .{ .text = "rrca", .size = 1 },
        .{ .text = "rla", .size = 1 },
        .{ .text = "rra", .size = 1 },
        .{ .text = "daa", .size = 1 },
        .{ .text = "cpl", .size = 1 },
        .{ .text = "scf", .size = 1 },
        .{ .text = "ccf", .size = 1 },
        .{ .text = "add a, b", .size = 1 },
        .{ .text = "add a, $12", .size = 2 },
        .{ .text = "sub b", .size = 1 },
        .{ .text = "sub $12", .size = 2 },
        .{ .text = "and b", .size = 1 },
        .{ .text = "and $12", .size = 2 },
        .{ .text = "xor b", .size = 1 },
        .{ .text = "xor $12", .size = 2 },
        .{ .text = "or b", .size = 1 },
        .{ .text = "or $12", .size = 2 },
        .{ .text = "cp b", .size = 1 },
        .{ .text = "cp $12", .size = 2 },
        .{ .text = "ld b, b", .size = 1 },
        .{ .text = "ld (hl), a", .size = 1 },
        .{ .text = "ld a, (hl)", .size = 1 },
        .{ .text = "ret nz", .size = 1 },
        .{ .text = "ret z", .size = 1 },
        .{ .text = "ret nc", .size = 1 },
        .{ .text = "ret c", .size = 1 },
        .{ .text = "jp nz, $1234", .size = 3 },
        .{ .text = "jp z, $1234", .size = 3 },
        .{ .text = "jp $1234", .size = 3 },
        .{ .text = "call $0120", .size = 3 },
        .{ .text = "ret", .size = 1 },
    };
    var pc: u32 = 0x100;
    for (cases) |c| {
        try expectDecoded(&core, pc, c.text, c.size);
        pc += c.size;
    }
    try expectDecoded(&core, 0x1c0, "jr z, $01c4", 2);
    try expectDecoded(&core, 0x1c2, "jr nz, $01c2", 2);
}

test "Thumb disassembly covers Thumb-1 forms and falls back on unallocated encodings" {
    var rom: [0x400]u8 = @splat(0);
    const Case = struct { bytes: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{ .bytes = &.{ 0x00, 0x00 }, .text = "lsls r0, r0, #0" },
        .{ .bytes = &.{ 0x49, 0x00 }, .text = "lsls r1, r1, #1" },
        .{ .bytes = &.{ 0x00, 0x08 }, .text = "lsrs r0, r0, #32" },
        .{ .bytes = &.{ 0x1a, 0x11 }, .text = "asrs r2, r3, #4" },
        .{ .bytes = &.{ 0x88, 0x18 }, .text = "adds r0, r1, r2" },
        .{ .bytes = &.{ 0x88, 0x1a }, .text = "subs r0, r1, r2" },
        .{ .bytes = &.{ 0x48, 0x1c }, .text = "adds r0, r1, #1" },
        .{ .bytes = &.{ 0x48, 0x1e }, .text = "subs r0, r1, #1" },
        .{ .bytes = &.{ 0x01, 0x20 }, .text = "movs r0, #1" },
        .{ .bytes = &.{ 0x05, 0x28 }, .text = "cmp r0, #5" },
        .{ .bytes = &.{ 0x01, 0x30 }, .text = "adds r0, #1" },
        .{ .bytes = &.{ 0x01, 0x38 }, .text = "subs r0, #1" },
        .{ .bytes = &.{ 0x08, 0x40 }, .text = "ands r0, r1" },
        .{ .bytes = &.{ 0x48, 0x43 }, .text = "muls r0, r1" },
        .{ .bytes = &.{ 0x88, 0x44 }, .text = "add r8, r1" },
        .{ .bytes = &.{ 0x88, 0x45 }, .text = "cmp r8, r1" },
        .{ .bytes = &.{ 0x40, 0x46 }, .text = "mov r0, r8" },
        .{ .bytes = &.{ 0xc0, 0x46 }, .text = "nop" },
        .{ .bytes = &.{ 0x70, 0x47 }, .text = "bx r14" },
        .{ .bytes = &.{ 0x98, 0x47 }, .text = "blx r3" },
        .{ .bytes = &.{ 0x01, 0x48 }, .text = "ldr r0, [pc, #4]" },
        .{ .bytes = &.{ 0x88, 0x58 }, .text = "ldr r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x50 }, .text = "str r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x5a }, .text = "ldrh r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x56 }, .text = "ldrsb r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x5e }, .text = "ldrsh r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x5c }, .text = "ldrb r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x52 }, .text = "strh r0, [r1, r2]" },
        .{ .bytes = &.{ 0x88, 0x54 }, .text = "strb r0, [r1, r2]" },
        .{ .bytes = &.{ 0x48, 0x68 }, .text = "ldr r0, [r1, #4]" },
        .{ .bytes = &.{ 0x48, 0x60 }, .text = "str r0, [r1, #4]" },
        .{ .bytes = &.{ 0x48, 0x70 }, .text = "strb r0, [r1, #1]" },
        .{ .bytes = &.{ 0x48, 0x78 }, .text = "ldrb r0, [r1, #1]" },
        .{ .bytes = &.{ 0x48, 0x80 }, .text = "strh r0, [r1, #2]" },
        .{ .bytes = &.{ 0x48, 0x88 }, .text = "ldrh r0, [r1, #2]" },
        .{ .bytes = &.{ 0x01, 0x90 }, .text = "str r0, [sp, #4]" },
        .{ .bytes = &.{ 0x01, 0x98 }, .text = "ldr r0, [sp, #4]" },
        .{ .bytes = &.{ 0x01, 0xa0 }, .text = "adr r0, 0x0800019c" },
        .{ .bytes = &.{ 0x01, 0xa8 }, .text = "add r0, sp, #4" },
        .{ .bytes = &.{ 0x01, 0xb0 }, .text = "add sp, #4" },
        .{ .bytes = &.{ 0x81, 0xb0 }, .text = "sub sp, #4" },
        .{ .bytes = &.{ 0x00, 0xb2 }, .text = "sxth r0, r0" },
        .{ .bytes = &.{ 0x48, 0xb2 }, .text = "sxtb r0, r1" },
        .{ .bytes = &.{ 0x88, 0xb2 }, .text = "uxth r0, r1" },
        .{ .bytes = &.{ 0xc8, 0xb2 }, .text = "uxtb r0, r1" },
        .{ .bytes = &.{ 0x10, 0xb5 }, .text = "push {r4, lr}" },
        .{ .bytes = &.{ 0x10, 0xbd }, .text = "pop {r4, pc}" },
        .{ .bytes = &.{ 0x03, 0xb4 }, .text = "push {r0, r1}" },
        .{ .bytes = &.{ 0x03, 0xbc }, .text = "pop {r0, r1}" },
        .{ .bytes = &.{ 0x00, 0xba }, .text = "rev r0, r0" },
        .{ .bytes = &.{ 0x48, 0xba }, .text = "rev16 r0, r1" },
        .{ .bytes = &.{ 0xc8, 0xba }, .text = "revsh r0, r1" },
        .{ .bytes = &.{ 0x62, 0xb6 }, .text = "cpsie i" },
        .{ .bytes = &.{ 0x72, 0xb6 }, .text = "cpsid i" },
        .{ .bytes = &.{ 0x71, 0xb6 }, .text = "cpsid f" },
        .{ .bytes = &.{ 0x01, 0xbe }, .text = "bkpt #1" },
        .{ .bytes = &.{ 0x0c, 0xc9 }, .text = "ldmia r1!, {r2, r3}" },
        .{ .bytes = &.{ 0x0c, 0xc1 }, .text = "stmia r1!, {r2, r3}" },
        .{ .bytes = &.{ 0x02, 0xd0 }, .text = "beq 0x080001f0" },
        .{ .bytes = &.{ 0xfe, 0xdb }, .text = "blt 0x080001ec" },
        .{ .bytes = &.{ 0xfe, 0xe7 }, .text = "b 0x080001f0" },
        .{ .bytes = &.{ 0x05, 0xdf }, .text = "swi #5" },
        .{ .bytes = &.{ 0x00, 0xf0, 0x0e, 0xf8 }, .text = "bl 0x08000218" },
        .{ .bytes = &.{ 0x00, 0xf0, 0x0c, 0xe8 }, .text = "blx 0x08000218" },
        .{ .bytes = &.{ 0x00, 0xde }, .text = ".hword 0xde00" },
        .{ .bytes = &.{ 0x00, 0xb1 }, .text = ".hword 0xb100" },
    };
    for (cases, 0..) |c, i| {
        const addr: u32 = 0x08000100 + @as(u32, @intCast(i)) * 4;
        putGba(&rom, addr, c.bytes);
    }
    var core = try Core.init(.gba, &rom);
    core.gba.cpu.cpsr |= 32;
    for (cases, 0..) |c, i| {
        const addr: u32 = 0x08000100 + @as(u32, @intCast(i)) * 4;
        try expectDecoded(&core, addr, c.text, @intCast(c.bytes.len));
        const ins = disassemble(&core, addr);
        for (c.bytes, 0..) |b, bi| try std.testing.expectEqual(b, ins.bytes[bi]);
    }
    // A 0xF000 prefix whose second halfword is not a BL/BLX suffix is not
    // swallowed: the first halfword stays a .hword at width 2.
    putGba(&rom, 0x08000208, &.{ 0x00, 0xf0, 0x00, 0x00 });
    try expectDecoded(&core, 0x08000208, ".hword 0xf000", 2);
    try expectDecoded(&core, 0x0800020a, "lsls r0, r0, #0", 2);
}

test "ARM disassembly covers data processing, transfers, blocks and branches" {
    var rom: [0x400]u8 = @splat(0);
    const Case = struct { word: u32, text: []const u8 };
    const cases = [_]Case{
        .{ .word = 0xe3a0002a, .text = "mov r0, #42" },
        .{ .word = 0xe1a00000, .text = "nop" },
        .{ .word = 0xe0810002, .text = "add r0, r1, r2" },
        .{ .word = 0xe2910001, .text = "adds r0, r1, #1" },
        .{ .word = 0xe0410102, .text = "sub r0, r1, r2, lsl #2" },
        .{ .word = 0xe00431a5, .text = "and r3, r4, r5, lsr #3" },
        .{ .word = 0xe1810352, .text = "orr r0, r1, r2, asr r3" },
        .{ .word = 0xe3510005, .text = "cmp r1, #5" },
        .{ .word = 0xe1120003, .text = "tst r2, r3" },
        .{ .word = 0x03a00001, .text = "moveq r0, #1" },
        .{ .word = 0xe1a00001, .text = "mov r0, r1" },
        .{ .word = 0xe2610000, .text = "rsb r0, r1, #0" },
        .{ .word = 0xe1e00001, .text = "mvn r0, r1" },
        .{ .word = 0xe1c10002, .text = "bic r0, r1, r2" },
        .{ .word = 0xe0000291, .text = "mul r0, r1, r2" },
        .{ .word = 0xe0203291, .text = "mla r0, r1, r2, r3" },
        .{ .word = 0xe0100291, .text = "muls r0, r1, r2" },
        .{ .word = 0xe0810392, .text = "umull r0, r1, r2, r3" },
        .{ .word = 0xe0c10392, .text = "smull r0, r1, r2, r3" },
        .{ .word = 0xe0b10392, .text = "umlals r0, r1, r2, r3" },
        .{ .word = 0xe1020091, .text = "swp r0, r1, [r2]" },
        .{ .word = 0xe1420091, .text = "swpb r0, r1, [r2]" },
        .{ .word = 0xe10f0000, .text = "mrs r0, cpsr" },
        .{ .word = 0xe321f0d3, .text = "msr cpsr_c, #211" },
        .{ .word = 0xe129f000, .text = "msr cpsr_cf, r0" },
        .{ .word = 0xe1d100b2, .text = "ldrh r0, [r1, #2]" },
        .{ .word = 0xe1c320b4, .text = "strh r2, [r3, #4]" },
        .{ .word = 0xe19100d2, .text = "ldrsb r0, [r1, r2]" },
        .{ .word = 0xe1d100f2, .text = "ldrsh r0, [r1, #2]" },
        .{ .word = 0xe5910008, .text = "ldr r0, [r1, #8]" },
        .{ .word = 0xe5032004, .text = "str r2, [r3, #-4]" },
        .{ .word = 0xe7d10002, .text = "ldrb r0, [r1, r2]" },
        .{ .word = 0xe4910004, .text = "ldr r0, [r1], #4" },
        .{ .word = 0xe7a10102, .text = "str r0, [r1, r2, lsl #2]!" },
        .{ .word = 0xe8b0000e, .text = "ldmia r0!, {r1, r2, r3}" },
        .{ .word = 0xe92d4001, .text = "stmdb r13!, {r0, lr}" },
        .{ .word = 0x08d08002, .text = "ldmiaeq r0, {r1, pc}^" },
        .{ .word = 0xe1b00000, .text = "movs r0, r0" },
        .{ .word = 0xe19100b2, .text = "ldrh r0, [r1, r2]" },
        .{ .word = 0xe0d100f2, .text = "ldrsh r0, [r1], #2" },
        .{ .word = 0xeb000002, .text = "bl 0x080000b0" },
        .{ .word = 0x0b000002, .text = "bleq 0x080000b4" },
        .{ .word = 0xea000000, .text = "b 0x080000b0" },
        .{ .word = 0x1afffffe, .text = "bne 0x080000ac" },
        .{ .word = 0xe12fff1e, .text = "bx r14" },
        .{ .word = 0xe12fff33, .text = "blx r3" },
        .{ .word = 0x012fff13, .text = "bxeq r3" },
        .{ .word = 0xef000000, .text = "swi #0" },
        .{ .word = 0xee000000, .text = ".word 0xee000000" },
        .{ .word = 0xdeadbeef, .text = ".word 0xdeadbeef" },
        .{ .word = 0xfa000000, .text = "blx 0x080000d0" },
        .{ .word = 0xe8b0ffff, .text = "ldmia r0!, {r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, sp, lr, pc}" },
        .{ .word = 0xe1b00000, .text = "movs r0, r0" },
        .{ .word = 0xe7910022, .text = "ldr r0, [r1, r2, lsr #32]" },
        .{ .word = 0xe7910042, .text = "ldr r0, [r1, r2, asr #32]" },
        .{ .word = 0xe7910062, .text = "ldr r0, [r1, r2, rrx]" },
        .{ .word = 0xe7910312, .text = "ldr r0, [r1, r2, lsl r3]" },
        .{ .word = 0xe7910392, .text = ".word 0xe7910392" },
    };
    for (cases, 0..) |c, i| {
        std.mem.writeInt(u32, rom[i * 4 ..][0..4], c.word, .little);
    }
    var core = try Core.init(.gba, &rom);
    for (cases, 0..) |c, i| {
        const addr: u32 = 0x08000000 + @as(u32, @intCast(i)) * 4;
        try expectDecoded(&core, addr, c.text, 4);
        const ins = disassemble(&core, addr);
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, c.word, .little);
        for (bytes, 0..) |b, bi| try std.testing.expectEqual(b, ins.bytes[bi]);
    }
}
