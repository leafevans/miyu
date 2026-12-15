// SPDX-License-Identifier: MPL-2.0
//! Public package entry: the machine API plus optional host features.
//!
//! Embedders that only emulate hardware can import the smaller `miyu-core`
//! module, whose root is `core.zig`. Host I/O and argument parsing live under
//! `src/cli/` and are deliberately not re-exported here.
const core = @import("core.zig");

// Machine API, re-exported so embedders need a single import.
/// Runtime machine union; construct it with `Core.init` or `Core.boot`.
pub const Core = core.Core;
/// Hardware model passed at construction: `gb`, `gbc`, `gbc_auto` (CGB
/// hardware that follows the cartridge header's CGB flag), `sgb` (DMG
/// hardware plus the Super Game Boy ICD2) or `gba`.
pub const Model = core.Model;
/// Borrowed pixels and dimensions of one displayed frame.
pub const Frame = core.Frame;
/// GB/GBC machine type as stored inside `Core`.
pub const GameBoy = core.GameBoy;
/// GBA machine type as stored inside `Core`.
pub const Advance = core.Advance;
/// Cartridge mapper override accepted by `Core.initWithMapper`.
pub const MapperKind = core.MapperKind;
/// Size and MD5 check for boot firmware images.
pub const knownFirmware = core.knownFirmware;

// Optional features built on the machine API. Each one borrows a `Core`.
/// Two to four locally linked GBA systems sharing one cable clock.
pub const Multiplayer = @import("features/multiplayer.zig");
/// Import and export SharkPort SPS and GSV battery files.
pub const SharkPort = @import("format/sharkport.zig");
/// e-Reader card and dot-code strip emulation.
pub const EReader = @import("gba/ereader.zig").EReader;
/// One machine plus rewind, slots, movies, cheats and speed control.
pub const Session = @import("features/session.zig");
/// Bounded snapshot history for frame-accurate rewind.
pub const Rewind = @import("features/rewind.zig");
/// Controller bindings and input movie recording.
pub const Input = @import("features/input.zig");
/// Ten in-memory save slots with frame previews.
pub const Slots = @import("features/slots.zig");
/// IPS, UPS and BPS ROM patches applied before construction.
pub const Patch = @import("format/patch.zig");
/// Registers, memory inspection, breakpoints and tracing.
pub const Debugger = @import("features/debug.zig");
/// Two-machine GB/GBC or GBA link cable.
pub const Link = @import("features/link.zig");
/// Cheat code parsing and per-frame application.
pub const Cheats = @import("features/cheats.zig");
/// Cartridge devices: solar/gyro GPIO, MBC7 motion and the GB Printer.
pub const Devices = @import("cartridge/devices.zig");
/// Per-title GBA save and cartridge hardware overrides.
pub const GbaOverrides = @import("gba/overrides.zig");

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
    _ = GbaOverrides;
    _ = @import("tests/devices.zig");
    _ = @import("tests/integration.zig");
    _ = @import("tests/gba_checks.zig");
    _ = @import("tests/video_test.zig");
    _ = @import("tests/replay_test.zig");
}
