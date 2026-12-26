// SPDX-License-Identifier: MPL-2.0
//! Host-only rolling digest of executed instructions for differential tests.
//! Not serialized; the GBA hot loops compile the call away outside Debug/
//! ReleaseSafe builds.
pub const supported = switch (@import("builtin").mode) {
    .Debug, .ReleaseSafe => true,
    else => false,
};

pub const Digest = struct {
    hash: u64 = 0xcbf29ce484222325,
    count: u64 = 0,

    /// Folds the state at one instruction boundary into the rolling hash.
    pub inline fn instruction(self: *Digest, pc: u32, cycles: u64, cpsr: u32) void {
        self.hash = (self.hash ^ pc) *% 0x100000001b3;
        self.hash = (self.hash ^ cycles) *% 0x100000001b3;
        self.hash = (self.hash ^ cpsr) *% 0x100000001b3;
        self.count += 1;
    }
};
