// SPDX-License-Identifier: MPL-2.0
//! Public package entry. The emulation core can also be used on its own.

const core = @import("core.zig");

pub const Core = core.Core;
pub const Model = core.Model;
pub const Frame = core.Frame;
pub const GameBoy = core.GameBoy;
pub const Advance = core.Advance;
pub const MapperKind = core.MapperKind;
pub const knownFirmware = core.knownFirmware;

pub const Multiplayer = @import("features/multiplayer.zig");
pub const SharkPort = @import("cartridge/sharkport.zig");
pub const EReader = @import("cartridge/ereader.zig").EReader;
pub const Session = @import("features/session.zig");
pub const Rewind = @import("features/rewind.zig");
pub const Input = @import("features/input.zig");
pub const Slots = @import("features/slots.zig");
pub const Patch = @import("cartridge/patch.zig");
pub const Debugger = @import("features/debug.zig");
pub const Link = @import("features/link.zig");
pub const Cheats = @import("features/cheats.zig");
pub const Devices = @import("cartridge/devices.zig");

test {
    _ = Multiplayer;
    _ = SharkPort;
    _ = EReader;
    _ = Session;
    _ = Rewind;
    _ = Input;
    _ = Slots;
    _ = Patch;
    _ = Debugger;
    _ = Link;
    _ = Cheats;
    _ = Devices;
    _ = @import("tests/devices.zig");
    _ = @import("tests/integration.zig");
    _ = @import("tests/gba_checks.zig");
    _ = @import("tests/video_test.zig");
    _ = @import("tests/replay_test.zig");
}
