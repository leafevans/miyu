// SPDX-License-Identifier: MPL-2.0
//! Public package entry: the machine API plus optional host features.
//!
//! Hardware-only embedders can import the smaller `miyu-core` module (root:
//! `core.zig`). Host I/O and argument parsing live under `src/cli/` and are
//! deliberately not re-exported here.
const core = @import("core.zig");
const build_options = @import("build_options");

/// Package version reported by CLI `--version` and the C ABI; keep in sync with build.zig.zon.
pub const version = @import("version.zig").string;

// Machine API, re-exported so embedders need a single import.
/// Runtime machine union; build with `Core.init` or `Core.boot`.
pub const Core = core.Core;
/// Four-tone DMG palette for `Core.setDmgPalette`.
pub const DmgPalette = core.DmgPalette;
/// Full twelve-color DMG palette set for `Core.setDmgColors`.
pub const DmgColors = core.DmgColors;
/// Host luminance frame for `Core.setCameraImage`.
pub const CameraImage = core.CameraImage;
/// Battle Chip Gate protocol and flavor selection.
pub const BattleChip = core.BattleChip;
/// Game Boy Player protocol and rumble state.
pub const GameBoyPlayer = core.GameBoyPlayer;
/// Named DMG palette presets and a case-insensitive lookup.
pub const dmgPresets = core.dmgPresets;
/// Looks up a named DMG palette preset (case-insensitive) or null.
pub const dmgPaletteByName = core.dmgPaletteByName;
/// All 48 built-in GB color presets (4 uniform DMG + 44 GBC/SGB).
pub const GbColorPresets = core.GbColorPresets;
/// Looks up a built-in GB color preset by name (case-insensitive).
pub const gbColorPresetByName = core.gbColorPresetByName;
/// Model at construction: `auto` (header-based GB/GBC/SGB choice), `gb`, `gbc`,
/// `gbc_auto` (CGB hardware following the cart's CGB flag), `sgb` (DMG + Super
/// Game Boy ICD2) or `gba`.
pub const Model = core.Model;
/// Borrowed pixels and dimensions of one displayed frame.
pub const Frame = core.Frame;
/// GB/GBC machine type as stored inside `Core`.
pub const GameBoy = core.GameBoy;
/// GBA machine type as stored inside `Core`.
pub const GameBoyAdvance = core.GameBoyAdvance;
/// Cartridge mapper override for `Core.initWithMapper`.
pub const MapperKind = core.MapperKind;
/// Size and MD5 check for boot firmware images.
pub const knownFirmware = core.knownFirmware;
/// Header-based Game Boy family choice used by `Model.auto`.
pub const autoModelForRom = core.autoModelForRom;
/// Known firmware image to model mapping used by automatic selection.
pub const firmwareModel = core.firmwareModel;
/// Cartridge mapper override for Game Boy `mbc` config values.
pub const GbMbc = core.GbMbc;
/// Numeric `mbc` value to `GbMbc`, or null when unsupported.
pub const gbMbcFromValue = core.gbMbcFromValue;

// Optional features built on the machine API. Each borrows a `Core`.
/// Two to four locally linked GBA systems sharing one cable clock.
pub const Multiplayer = @import("features/link/multiplayer.zig");
/// SharkPort SPS and GSV battery file import/export.
pub const SharkPort = @import("format/sharkport.zig");
/// e-Reader card and dot-code strip emulation.
pub const EReader = @import("gba/ereader/device.zig").EReader;
/// Rectified luminance-image scanner producing e-Reader dot strips.
pub const EReaderScan = core.EReaderScan;
/// Borrowed luminance image for `Core.queueEreaderScan`.
pub const EReaderImage = core.EReaderImage;
/// Scanner options for `Core.queueEreaderScan`.
pub const EReaderScanOptions = core.EReaderScanOptions;
/// One machine plus rewind, slots, movies, cheats and speed control.
pub const Session = @import("features/session/session.zig");
/// Bounded snapshot history for frame-accurate rewind.
pub const Rewind = @import("features/session/rewind.zig");
/// Controller bindings and input movie recording.
pub const Input = @import("features/session/input.zig");
/// Ten in-memory save slots with frame previews.
pub const Slots = @import("features/session/slots.zig");
/// IPS, UPS and BPS ROM patches applied before construction.
pub const Patch = @import("format/patch.zig");
/// GBX v1.0 cartridge metadata footer reader.
pub const Gbx = @import("format/gbx.zig");
/// Registers, memory inspection, breakpoints and tracing.
pub const Debugger = @import("debugger/debugger.zig");
/// Two-machine GB/GBC or GBA link cable.
pub const Link = @import("features/link/link.zig");
/// Side-effect-free value search and candidate refinement for cheat discovery.
pub const Search = @import("features/search.zig");
/// ELF32/ELF64 and `.sym` text symbol readers for debugger trace names.
pub const Symbols = @import("debugger/symbols.zig");
/// 48 kHz stereo i16 PCM recorder with canonical WAV encoding.
pub const WavRecorder = @import("media/wav.zig").WavRecorder;
/// Uncompressed 24-bit BGR video recorder with RIFF/AVI output.
pub const AviRecorder = @import("media/avi.zig").AviRecorder;
/// Optional movie recorder: streams RGB24/PCM to MP4 (H.264/AAC) or WebM (VP9/Opus) through an external encoder.
pub const MovieRecorder = @import("media/movie.zig").MovieRecorder;
/// Transport-agnostic GDB RSP stub and frame codec.
pub const Gdb = @import("debugger/gdb_stub.zig");
/// Lua scripting host (or a disabled stub for `-Dlua=false`).
pub const Script = if (build_options.lua)
    @import("script/host.zig").Script
else
    @import("script/disabled.zig").Script;
/// Cheat code parsing and per-frame application.
pub const Cheats = @import("features/cheats/cheats.zig");
/// `.cheats`, libretro `.cht` and EZ Flash CHT cheat-file parsing.
pub const CheatFiles = @import("features/cheats/files.zig");
/// Per-title INI overrides (`[override.XXXX]`): GBA save type and hardware.
pub const Config = @import("host/config.zig").Config;
/// Cartridge devices: solar/gyro GPIO, MBC7 motion and the GB Printer.
pub const Devices = @import("cartridge/devices.zig");
/// Per-title GBA save and cartridge hardware overrides.
pub const GbaOverrides = @import("gba/overrides.zig");
/// Whether this build records an instruction trace digest (Debug/ReleaseSafe).
pub const TraceSupported = @import("trace.zig").supported;
/// Rolling host-only instruction digest exposed by `zig build measure`.
pub const TraceDigest = @import("trace.zig").Digest;
/// Zero-dependency PNG codec for host images (RGBA8 decode, RGB/RGBA encode).
pub const Png = @import("format/png.zig");
/// Categorized, level-filtered host logger with callback sink.
pub const Logger = @import("host/log.zig").Logger;
/// Log severity accepted by `Logger` and CLI `--log-level`.
pub const LogLevel = @import("host/log.zig").Level;
/// Log category used for filtering and callback records.
pub const LogCategory = @import("host/log.zig").Category;
/// Portable config/data/cache directory resolver (`MIYU_HOME`, `MIYU_*_DIR`).
pub const Paths = @import("host/paths.zig").Paths;

test {
    _ = Multiplayer;
    _ = SharkPort;
    _ = EReader;
    _ = EReaderScan;
    _ = Session;
    _ = Rewind;
    _ = Input;
    _ = Slots;
    _ = Patch;
    _ = Gbx;
    _ = Debugger;
    _ = Link;
    _ = Search;
    _ = Symbols;
    _ = WavRecorder;
    _ = AviRecorder;
    _ = MovieRecorder;
    _ = Gdb;
    _ = Script;
    _ = Cheats;
    _ = CheatFiles;
    _ = Config;
    _ = Devices;
    _ = GbaOverrides;
    _ = Png;
    _ = Logger;
    _ = LogLevel;
    _ = LogCategory;
    _ = Paths;
    _ = @import("tests/devices.zig");
    _ = @import("tests/integration.zig");
    _ = @import("tests/gba_checks.zig");
    _ = @import("tests/video_test.zig");
    _ = @import("tests/replay_test.zig");
}
