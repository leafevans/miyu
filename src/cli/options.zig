// SPDX-License-Identifier: MPL-2.0
//! CLI option parsing/validation for the headless runner. Strings borrow the
//! caller's argument slice; parsing touches no filesystem or core state and
//! only prints the usage synopsis to stderr for malformed positional arguments.
const std = @import("std");
const builtin = @import("builtin");
const miyu = @import("miyu");

pub const Options = struct {
    model: miyu.Model,
    rom_path: []const u8,
    count: u32 = 1,
    output: ?[]const u8 = null,
    bios_path: ?[]const u8 = null,
    patch_path: ?[]const u8 = null,
    input: ?[]const u8 = null,
    save_path: ?[]const u8 = null,
    card: ?[]const u8 = null,
    card_out: ?[]const u8 = null,
    card_scale: ?u8 = null,
    card_margin: ?u16 = null,
    imported: ?[]const u8 = null,
    exported: ?[]const u8 = null,
    mapper: ?miyu.MapperKind = null,
    state_in: ?[]const u8 = null,
    state_out: ?[]const u8 = null,
    kind: ?miyu.Core.SaveKind = null,
    rtc_time: ?i64 = null,
    tilt: ?[2]u16 = null,
    gyro: ?u16 = null,
    solar: ?u8 = null,
    palette: ?miyu.DmgPalette = null,
    wav_path: ?[]const u8 = null,
    avi_path: ?[]const u8 = null,
    mp4_path: ?[]const u8 = null,
    mp4_preset: ?[]const u8 = null,
    mp4_crf: ?u8 = null,
    mp4_audio_bitrate: ?u16 = null,
    webm_path: ?[]const u8 = null,
    webm_crf: ?u8 = null,
    webm_cpu_used: ?u8 = null,
    webm_audio_bitrate: ?u16 = null,
    script_path: ?[]const u8 = null,
    cheats_path: ?[]const u8 = null,
    symbols_path: ?[]const u8 = null,
    gdb_port: ?u16 = null,
    config_path: ?[]const u8 = null,
    version: bool = false,
    debug: bool = false,
    log_level: ?miyu.LogLevel = null,
    frameskip: ?u32 = null,

    pub const usage =
        "miyu [--bios FILE] [--patch FILE] [--card FILE] [--card-out FILE.png] " ++
        "[--card-scale 1..16] [--card-margin N] [--mapper TYPE] [--import-save FILE] " ++
        "[--export-save FILE.sps|FILE.gsv] [--input FRAME:KEYS,...] [--save FILE] " ++
        "[--state-in FILE] [--state-out FILE] [--save-kind TYPE] [--rtc-time UNIX] " ++
        "[--tilt X,Y] [--gyro RATE] [--solar LEVEL] [--palette NAME] [--wav FILE] " ++
        "[--avi FILE] [--mp4 FILE] [--mp4-preset NAME] [--mp4-crf 0..51] " ++
        "[--mp4-audio-bitrate KBPS] [--webm FILE] [--webm-crf 0..63] " ++
        "[--webm-cpu-used 0..5] [--webm-audio-bitrate KBPS] [--script FILE] " ++
        "[--cheats FILE] [--symbols FILE] [--gdb PORT] [--config FILE] " ++
        "[--log-level LEVEL] [--debug] [--frameskip N] [--version] " ++
        "auto|gb|gbc|gbc_auto|sgb|sgb2|gba|mgb|agb|scgb|dmg0|cgb0|cgbe " ++
        "ROM [frames] [output.ppm|output.png]\n";

    /// Parse `args` (including argv[0]) and validate model/path constraints.
    pub fn parse(args: []const []const u8) !Options {
        var opts: Options = .{ .model = .gba, .rom_path = "" };
        var i: usize = 1;
        while (i < args.len and std.mem.startsWith(u8, args[i], "--")) {
            if (std.mem.eql(u8, args[i], "--debug")) {
                opts.debug = true;
                i += 1;
                continue;
            }
            if (std.mem.eql(u8, args[i], "--version")) {
                if (args.len != 2 or i != 1) return error.InvalidArguments;
                opts.version = true;
                return opts;
            }
            if (i + 1 >= args.len) return error.InvalidArguments;
            const option = args[i];
            const value = args[i + 1];
            if (std.mem.eql(u8, option, "--bios")) {
                opts.bios_path = value;
            } else if (std.mem.eql(u8, option, "--patch")) {
                opts.patch_path = value;
            } else if (std.mem.eql(u8, option, "--input")) {
                opts.input = value;
            } else if (std.mem.eql(u8, option, "--card")) {
                opts.card = value;
            } else if (std.mem.eql(u8, option, "--card-out")) {
                opts.card_out = value;
            } else if (std.mem.eql(u8, option, "--card-scale")) {
                const scale = std.fmt.parseInt(u8, value, 10) catch return error.InvalidCardScale;
                if (scale == 0 or @as(u32, scale) > miyu.EReaderScan.max_png_scale) return error.InvalidCardScale;
                opts.card_scale = scale;
            } else if (std.mem.eql(u8, option, "--card-margin")) {
                const margin = std.fmt.parseInt(u16, value, 10) catch return error.InvalidCardMargin;
                if (@as(u32, margin) > miyu.EReaderScan.max_png_margin) return error.InvalidCardMargin;
                opts.card_margin = margin;
            } else if (std.mem.eql(u8, option, "--mapper")) {
                opts.mapper = std.meta.stringToEnum(miyu.MapperKind, value) orelse return error.InvalidMapper;
            } else if (std.mem.eql(u8, option, "--import-save")) {
                opts.imported = value;
            } else if (std.mem.eql(u8, option, "--export-save")) {
                opts.exported = value;
            } else if (std.mem.eql(u8, option, "--save")) {
                opts.save_path = value;
            } else if (std.mem.eql(u8, option, "--state-in")) {
                opts.state_in = value;
            } else if (std.mem.eql(u8, option, "--state-out")) {
                opts.state_out = value;
            } else if (std.mem.eql(u8, option, "--save-kind")) {
                opts.kind = std.meta.stringToEnum(miyu.Core.SaveKind, value) orelse return error.InvalidSaveKind;
            } else if (std.mem.eql(u8, option, "--rtc-time")) {
                opts.rtc_time = std.fmt.parseInt(i64, value, 10) catch return error.InvalidRtcTime;
            } else if (std.mem.eql(u8, option, "--tilt")) {
                const sep = std.mem.indexOfScalar(u8, value, ',') orelse return error.InvalidTilt;
                opts.tilt = .{
                    std.fmt.parseInt(u16, value[0..sep], 10) catch return error.InvalidTilt,
                    std.fmt.parseInt(u16, value[sep + 1 ..], 10) catch return error.InvalidTilt,
                };
            } else if (std.mem.eql(u8, option, "--gyro")) {
                opts.gyro = std.fmt.parseInt(u16, value, 10) catch return error.InvalidGyro;
            } else if (std.mem.eql(u8, option, "--solar")) {
                opts.solar = std.fmt.parseInt(u8, value, 10) catch return error.InvalidSolar;
            } else if (std.mem.eql(u8, option, "--palette")) {
                opts.palette = miyu.dmgPaletteByName(value) orelse return error.InvalidPalette;
            } else if (std.mem.eql(u8, option, "--wav")) {
                opts.wav_path = value;
            } else if (std.mem.eql(u8, option, "--avi")) {
                opts.avi_path = value;
            } else if (std.mem.eql(u8, option, "--mp4")) {
                opts.mp4_path = value;
            } else if (std.mem.eql(u8, option, "--mp4-preset")) {
                if (!miyu.MovieRecorder.isMp4Preset(value)) return error.InvalidMp4Preset;
                opts.mp4_preset = value;
            } else if (std.mem.eql(u8, option, "--mp4-crf")) {
                const crf = std.fmt.parseInt(u8, value, 10) catch return error.InvalidMp4Crf;
                if (crf > miyu.MovieRecorder.max_mp4_crf) return error.InvalidMp4Crf;
                opts.mp4_crf = crf;
            } else if (std.mem.eql(u8, option, "--mp4-audio-bitrate")) {
                opts.mp4_audio_bitrate = parseAudioBitrate(value) orelse return error.InvalidMp4AudioBitrate;
            } else if (std.mem.eql(u8, option, "--webm")) {
                opts.webm_path = value;
            } else if (std.mem.eql(u8, option, "--webm-crf")) {
                const crf = std.fmt.parseInt(u8, value, 10) catch return error.InvalidWebmCrf;
                if (crf > miyu.MovieRecorder.max_webm_crf) return error.InvalidWebmCrf;
                opts.webm_crf = crf;
            } else if (std.mem.eql(u8, option, "--webm-cpu-used")) {
                const cpu = std.fmt.parseInt(u8, value, 10) catch return error.InvalidWebmCpuUsed;
                if (cpu > miyu.MovieRecorder.max_webm_cpu_used) return error.InvalidWebmCpuUsed;
                opts.webm_cpu_used = cpu;
            } else if (std.mem.eql(u8, option, "--webm-audio-bitrate")) {
                opts.webm_audio_bitrate = parseAudioBitrate(value) orelse return error.InvalidWebmAudioBitrate;
            } else if (std.mem.eql(u8, option, "--script")) {
                opts.script_path = value;
            } else if (std.mem.eql(u8, option, "--cheats")) {
                opts.cheats_path = value;
            } else if (std.mem.eql(u8, option, "--symbols")) {
                opts.symbols_path = value;
            } else if (std.mem.eql(u8, option, "--gdb")) {
                opts.gdb_port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidGdbPort;
                if (opts.gdb_port.? == 0) return error.InvalidGdbPort;
            } else if (std.mem.eql(u8, option, "--config")) {
                opts.config_path = value;
            } else if (std.mem.eql(u8, option, "--log-level")) {
                opts.log_level = miyu.LogLevel.parse(value) orelse return error.InvalidLogLevel;
            } else if (std.mem.eql(u8, option, "--frameskip")) {
                opts.frameskip = std.fmt.parseInt(u32, value, 10) catch return error.InvalidFrameskip;
            } else return error.InvalidArguments;
            i += 2;
        }
        const positional = args.len - i;
        if (positional < 2 or positional > 4) {
            std.debug.print("usage: {s}\n", .{usage});
            return error.InvalidArguments;
        }
        opts.model = std.meta.stringToEnum(miyu.Model, args[i]) orelse return error.InvalidModel;
        opts.rom_path = args[i + 1];
        if (positional >= 3) opts.count = try std.fmt.parseInt(u32, args[i + 2], 10);
        if (positional == 4) opts.output = args[i + 3];
        try opts.validate();
        return opts;
    }

    fn validate(opts: *const Options) !void {
        if (opts.debug and opts.log_level != null) return error.ConflictingLogLevels;
        const gba_only =
            opts.card != null or
            opts.card_out != null or
            opts.card_scale != null or
            opts.card_margin != null or
            opts.imported != null or
            opts.exported != null or
            opts.tilt != null or
            opts.gyro != null or
            opts.solar != null or
            opts.rtc_time != null or
            opts.kind != null;
        if (gba_only and opts.model != .gba) return error.ExpectedGba;
        if (opts.palette != null and opts.model == .gba) return error.ExpectedGameBoy;
        if (opts.gdb_port != null and opts.model != .gba) return error.GdbRequiresGba;
        if (opts.card_out != null and opts.card == null) return error.CardOutRequiresCard;
        if (opts.card_out == null and (opts.card_scale != null or opts.card_margin != null)) return error.CardOptionsRequireCardOut;
        if (opts.imported != null and (opts.state_in != null or opts.save_path != null)) return error.ConflictingSaveSources;
        if (opts.state_in != null and opts.save_path != null) return error.ConflictingSaveSources;
        if (opts.mp4_path != null and opts.webm_path != null) return error.ConflictingMediaOutputs;
        if ((opts.mp4_path != null or opts.webm_path != null) and
            (opts.wav_path != null or opts.avi_path != null)) return error.ConflictingMediaOutputs;
        if (opts.mp4_path == null and (opts.mp4_preset != null or opts.mp4_crf != null or opts.mp4_audio_bitrate != null))
            return error.Mp4OptionsRequireMp4;
        if (opts.webm_path == null and (opts.webm_crf != null or opts.webm_cpu_used != null or opts.webm_audio_bitrate != null))
            return error.WebmOptionsRequireWebm;
        if (opts.input) |text| try validateInput(text);
        const outputs = [_]?[]const u8{
            opts.output,
            opts.state_out,
            opts.save_path,
            opts.exported,
            opts.wav_path,
            opts.avi_path,
            opts.mp4_path,
            opts.webm_path,
            opts.card_out,
        };
        const sources = [_]?[]const u8{
            opts.rom_path,
            opts.bios_path,
            opts.patch_path,
            opts.imported,
            opts.card,
            opts.script_path,
            opts.cheats_path,
            opts.symbols_path,
            opts.config_path,
            opts.state_in,
        };
        for (outputs, 0..) |maybe, n| {
            const dest = maybe orelse continue;
            for (sources) |source_path| {
                if (source_path) |source| if (std.mem.eql(u8, dest, source)) return error.ConflictingPaths;
            }
            for (outputs[0..n]) |other| {
                if (other) |previous| if (std.mem.eql(u8, dest, previous)) return error.ConflictingPaths;
            }
        }
    }

    /// Validates output destinations against explicit inputs, sidecars discovered
    /// after parsing, and other outputs. Paths are lexically resolved against
    /// `base_dir` and case-folded on Windows so spelling aliases cannot overwrite
    /// a source or an earlier output.
    pub fn validatePaths(opts: *const Options, allocator: std.mem.Allocator, base_dir: []const u8, extra_sources: []const ?[]const u8) !void {
        const outputs = [_]?[]const u8{
            opts.output,
            opts.state_out,
            opts.save_path,
            opts.exported,
            opts.wav_path,
            opts.avi_path,
            opts.mp4_path,
            opts.webm_path,
            opts.card_out,
        };
        const sources = [_]?[]const u8{
            opts.rom_path,
            opts.bios_path,
            opts.patch_path,
            opts.imported,
            opts.card,
            opts.script_path,
            opts.cheats_path,
            opts.symbols_path,
            opts.config_path,
            opts.state_in,
        };
        var normalized_sources: std.ArrayList([]u8) = .empty;
        defer {
            for (normalized_sources.items) |path| allocator.free(path);
            normalized_sources.deinit(allocator);
        }
        for (sources) |maybe| try appendNormalizedPath(allocator, &normalized_sources, base_dir, maybe);
        for (extra_sources) |maybe| try appendNormalizedPath(allocator, &normalized_sources, base_dir, maybe);
        var normalized_outputs: std.ArrayList([]u8) = .empty;
        defer {
            for (normalized_outputs.items) |path| allocator.free(path);
            normalized_outputs.deinit(allocator);
        }
        for (outputs) |maybe| {
            const dest = maybe orelse continue;
            const normalized = try normalizePath(allocator, base_dir, dest);
            errdefer allocator.free(normalized);
            for (normalized_sources.items) |source| {
                if (std.mem.eql(u8, normalized, source)) return error.ConflictingPaths;
            }
            for (normalized_outputs.items) |previous| {
                if (std.mem.eql(u8, normalized, previous)) return error.ConflictingPaths;
            }
            try normalized_outputs.append(allocator, normalized);
        }
    }
};

fn normalizePath(allocator: std.mem.Allocator, base_dir: []const u8, path: []const u8) ![]u8 {
    const resolved = try std.fs.path.resolve(allocator, &.{ base_dir, path });
    if (builtin.os.tag == .windows) {
        for (resolved) |*c| c.* = std.ascii.toLower(c.*);
    }
    return resolved;
}

fn appendNormalizedPath(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), base_dir: []const u8, maybe: ?[]const u8) !void {
    const path = maybe orelse return;
    const normalized = try normalizePath(allocator, base_dir, path);
    errdefer allocator.free(normalized);
    try list.append(allocator, normalized);
}

/// Validates a `--input FRAME:KEYS,...` schedule: every event needs a decimal
/// frame index, a `:` and a hexadecimal key mask, and frames must be
/// non-decreasing. Checked before the run starts so a malformed schedule can
/// never fail midway after warmup frames or media outputs exist. Events past
/// the requested frame count are ignored by the runner.
fn validateInput(text: []const u8) !void {
    var events = std.mem.tokenizeScalar(u8, text, ',');
    var next: u32 = 0;
    while (events.next()) |event| {
        const sep = std.mem.indexOfScalar(u8, event, ':') orelse return error.InvalidInput;
        const at = std.fmt.parseInt(u32, event[0..sep], 10) catch return error.InvalidInput;
        if (at < next) return error.InvalidInput;
        _ = std.fmt.parseInt(u16, event[sep + 1 ..], 16) catch return error.InvalidInput;
        next = at;
    }
}

/// Parses an audio bitrate shared by the MP4 and WebM options; null when the
/// value is not a decimal integer in the encoder's accepted range.
fn parseAudioBitrate(value: []const u8) ?u16 {
    const bitrate = std.fmt.parseInt(u16, value, 10) catch return null;
    if (!miyu.MovieRecorder.isValidAudioBitrate(bitrate)) return null;
    return bitrate;
}

const expect = std.testing.expectEqual;

test "parse host peripherals and optional positional arguments" {
    const args = [_][]const u8{ "miyu", "--rtc-time", "1700000000", "--tilt", "321,654", "--gyro", "1200", "--solar", "9", "gba", "cart.gba", "3", "out.ppm" };
    const opts = try Options.parse(&args);
    try expect(miyu.Model.gba, opts.model);
    try std.testing.expectEqualStrings("cart.gba", opts.rom_path);
    try expect(3, opts.count);
    try std.testing.expectEqualStrings("out.ppm", opts.output.?);
    try expect(1_700_000_000, opts.rtc_time.?);
    try expect([2]u16{ 321, 654 }, opts.tilt.?);
    try expect(1200, opts.gyro.?);
    try expect(9, opts.solar.?);
}

test "parse named DMG palette and reject it on GBA" {
    const args = [_][]const u8{ "miyu", "--palette", "dmg green", "gb", "rom.gb" };
    const opts = try Options.parse(&args);
    try std.testing.expectEqual([4]u16{ 0x2691, 0x19a9, 0x1105, 0x04a3 }, opts.palette.?);
    const bad = [_][]const u8{ "miyu", "--palette", "sepia", "gb", "rom.gb" };
    try std.testing.expectError(error.InvalidPalette, Options.parse(&bad));
    const gba = [_][]const u8{ "miyu", "--palette", "Grayscale", "gba", "rom.gba" };
    try std.testing.expectError(error.ExpectedGameBoy, Options.parse(&gba));
}

test "parse defaults and rejects conflicts or GBA-only flags on GB" {
    const defaults = [_][]const u8{ "miyu", "gb", "rom.gb" };
    const d = try Options.parse(&defaults);
    try expect(miyu.Model.gb, d.model);
    try expect(1, d.count);
    try std.testing.expect(d.output == null);
    const both = [_][]const u8{ "miyu", "--save", "a.sav", "--state-in", "a.state", "gb", "rom.gb" };
    try std.testing.expectError(error.ConflictingSaveSources, Options.parse(&both));
    const gb_rtc = [_][]const u8{ "miyu", "--rtc-time", "1700000000", "gb", "rom.gb" };
    try std.testing.expectError(error.ExpectedGba, Options.parse(&gb_rtc));
    const bad_tilt = [_][]const u8{ "miyu", "--tilt", "1", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidTilt, Options.parse(&bad_tilt));
}

test "parse logger, debug, frameskip and version flags" {
    const info = [_][]const u8{ "miyu", "--log-level", "info", "--frameskip", "3", "gba", "rom.gba" };
    const info_opts = try Options.parse(&info);
    try std.testing.expectEqual(miyu.LogLevel.info, info_opts.log_level.?);
    try expect(3, info_opts.frameskip.?);
    try std.testing.expect(!info_opts.debug);
    try std.testing.expect(info_opts.frameskip != null);
    const debug = [_][]const u8{ "miyu", "--debug", "--log-level", "trace", "gba", "rom.gba" };
    try std.testing.expectError(error.ConflictingLogLevels, Options.parse(&debug));
    const dbg = [_][]const u8{ "miyu", "--debug", "gba", "rom.gba" };
    const dbg_opts = try Options.parse(&dbg);
    try std.testing.expect(dbg_opts.debug and dbg_opts.log_level == null);
    for ([_][]const u8{ "error", "err", "WARN", "warning", "info", "debug", "trace" }) |name| {
        const args_level = [_][]const u8{ "miyu", "--log-level", name, "gba", "rom.gba" };
        _ = try Options.parse(&args_level);
    }
    const bad_level = [_][]const u8{ "miyu", "--log-level", "loud", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidLogLevel, Options.parse(&bad_level));
    const bad_skip = [_][]const u8{ "miyu", "--frameskip", "-1", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidFrameskip, Options.parse(&bad_skip));
    const version = [_][]const u8{ "miyu", "--version" };
    const version_opts = try Options.parse(&version);
    try std.testing.expect(version_opts.version);
    const extra = [_][]const u8{ "miyu", "--version", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidArguments, Options.parse(&extra));
}

test "parse --script and reject conflicting input/output paths" {
    const args = [_][]const u8{ "miyu", "--script", "hook.lua", "gb", "rom.gb" };
    const opts = try Options.parse(&args);
    try std.testing.expectEqualStrings("hook.lua", opts.script_path.?);
    const conflict = [_][]const u8{ "miyu", "--script", "out.ppm", "gb", "rom.gb", "1", "out.ppm" };
    try std.testing.expectError(error.ConflictingPaths, Options.parse(&conflict));
}

test "parse --input validates every event before the run starts" {
    const ok = [_][]const u8{ "miyu", "--input", "0:1,3:10,3:0", "gba", "rom.gba", "4" };
    const parsed = try Options.parse(&ok);
    try std.testing.expectEqualStrings("0:1,3:10,3:0", parsed.input.?);
    // Malformed events now fail in parsing with InvalidInput, before any
    // warmup frame, script callback or media output can run.
    const bad = [_][]const []const u8{
        &.{ "miyu", "--input", "0:1,bad", "gba", "rom.gba", "4" },
        &.{ "miyu", "--input", "0:1,2", "gba", "rom.gba", "4" },
        &.{ "miyu", "--input", "5:nothex", "gba", "rom.gba", "1" }, // event past count
        &.{ "miyu", "--input", "2:1,1:0", "gba", "rom.gba", "4" }, // decreasing frame
        &.{ "miyu", "--input", "0:10000", "gba", "rom.gba", "4" }, // mask above u16
        &.{ "miyu", "--input", ":1", "gba", "rom.gba", "4" },
        &.{ "miyu", "--input", "0:", "gba", "rom.gba", "4" },
    };
    for (bad) |args| try std.testing.expectError(error.InvalidInput, Options.parse(args));
}

test "parse --cheats and --gdb, rejecting bad ports and GB targets" {
    const args = [_][]const u8{ "miyu", "--cheats", "codes.cheats", "--gdb", "2345", "gba", "rom.gba" };
    const opts = try Options.parse(&args);
    try std.testing.expectEqualStrings("codes.cheats", opts.cheats_path.?);
    try expect(2345, opts.gdb_port.?);
    const zero = [_][]const u8{ "miyu", "--gdb", "0", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidGdbPort, Options.parse(&zero));
    const gb = [_][]const u8{ "miyu", "--gdb", "2345", "gb", "rom.gb" };
    try std.testing.expectError(error.GdbRequiresGba, Options.parse(&gb));
}

test "cheat files accept GB targets" {
    const gb = [_][]const u8{ "miyu", "--cheats", "codes.cheats", "gb", "rom.gb" };
    const opts = try Options.parse(&gb);
    try std.testing.expectEqualStrings("codes.cheats", opts.cheats_path.?);
}

test "parse --config as a source path" {
    const args = [_][]const u8{ "miyu", "--config", "miyu.ini", "gba", "rom.gba" };
    const opts = try Options.parse(&args);
    try std.testing.expectEqualStrings("miyu.ini", opts.config_path.?);
    const conflict = [_][]const u8{ "miyu", "--config", "same.ini", "--save", "same.ini", "gba", "rom.gba" };
    try std.testing.expectError(error.ConflictingPaths, Options.parse(&conflict));
    // `--config` applies to every model, incl. auto: GBA sections plus GB
    // `[gb.override.*]` sections are parsed.
    for ([_][]const u8{ "auto", "gb", "gbc", "gbc_auto", "sgb", "sgb2", "gba" }) |model| {
        const args_m = [_][]const u8{ "miyu", "--config", "miyu.ini", model, "rom.gb" };
        const parsed = try Options.parse(&args_m);
        try std.testing.expectEqualStrings("miyu.ini", parsed.config_path.?);
    }
}

test "parse model auto and keep GBA-only options rejected on it" {
    const auto = [_][]const u8{ "miyu", "auto", "rom.gb" };
    const opts = try Options.parse(&auto);
    try expect(miyu.Model.auto, opts.model);
    try std.testing.expect(opts.config_path == null);
    // A named DMG tint and --mapper apply to the auto-selected Game Boy family.
    const tinted = [_][]const u8{ "miyu", "--palette", "Grayscale", "auto", "rom.gb" };
    const tinted_opts = try Options.parse(&tinted);
    try std.testing.expect(tinted_opts.palette != null);
    const mapped = [_][]const u8{ "miyu", "--mapper", "wisdom_tree", "auto", "rom.gb" };
    const mapped_opts = try Options.parse(&mapped);
    try expect(miyu.MapperKind.wisdom_tree, mapped_opts.mapper.?);
    // Every other GBA-only flag still rejects auto before any core is built.
    const gba_only = [_][]const []const u8{
        &.{ "miyu", "--card", "card.bin", "auto", "rom.gb" },
        &.{ "miyu", "--import-save", "a.sps", "auto", "rom.gb" },
        &.{ "miyu", "--export-save", "a.sps", "auto", "rom.gb" },
        &.{ "miyu", "--rtc-time", "1700000000", "auto", "rom.gb" },
        &.{ "miyu", "--tilt", "321,654", "auto", "rom.gb" },
        &.{ "miyu", "--gyro", "1200", "auto", "rom.gb" },
        &.{ "miyu", "--solar", "9", "auto", "rom.gb" },
    };
    for (gba_only) |args| {
        try std.testing.expectError(error.ExpectedGba, Options.parse(args));
    }
    const gdb = [_][]const u8{ "miyu", "--gdb", "2345", "auto", "rom.gb" };
    try std.testing.expectError(error.GdbRequiresGba, Options.parse(&gdb));
    const cheats = [_][]const u8{ "miyu", "--cheats", "codes.cheats", "auto", "rom.gb" };
    try std.testing.expectEqualStrings("codes.cheats", (try Options.parse(&cheats)).cheats_path.?);
    // Unknown model names are still rejected as InvalidModel.
    const bad = [_][]const u8{ "miyu", "MGB", "rom.gb" };
    try std.testing.expectError(error.InvalidModel, Options.parse(&bad));
}

test "parse e-Reader PNG export options and reject invalid combinations" {
    const args = [_][]const u8{ "miyu", "--card", "card.bin", "--card-out", "card.png", "--card-scale", "3", "--card-margin", "12", "gba", "rom.gba" };
    const opts = try Options.parse(&args);
    try std.testing.expectEqualStrings("card.bin", opts.card.?);
    try std.testing.expectEqualStrings("card.png", opts.card_out.?);
    try expect(3, opts.card_scale.?);
    try expect(12, opts.card_margin.?);
    const bad_scale = [_][]const u8{ "miyu", "--card", "card.bin", "--card-out", "card.png", "--card-scale", "0", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidCardScale, Options.parse(&bad_scale));
    const huge_scale = [_][]const u8{ "miyu", "--card", "card.bin", "--card-out", "card.png", "--card-scale", "17", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidCardScale, Options.parse(&huge_scale));
    const bad_margin = [_][]const u8{ "miyu", "--card", "card.bin", "--card-out", "card.png", "--card-margin", "4097", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidCardMargin, Options.parse(&bad_margin));
    const no_card = [_][]const u8{ "miyu", "--card-out", "card.png", "gba", "rom.gba" };
    try std.testing.expectError(error.CardOutRequiresCard, Options.parse(&no_card));
    const orphan_scale = [_][]const u8{ "miyu", "--card", "card.bin", "--card-scale", "2", "gba", "rom.gba" };
    try std.testing.expectError(error.CardOptionsRequireCardOut, Options.parse(&orphan_scale));
    const collision = [_][]const u8{ "miyu", "--card", "same.png", "--card-out", "same.png", "gba", "rom.gba" };
    try std.testing.expectError(error.ConflictingPaths, Options.parse(&collision));
    const gb = [_][]const u8{ "miyu", "--card", "card.bin", "--card-out", "card.png", "gb", "rom.gb" };
    try std.testing.expectError(error.ExpectedGba, Options.parse(&gb));
}

test "parse --mp4 and reject combined or colliding media outputs" {
    const args = [_][]const u8{ "miyu", "--mp4", "clip.mp4", "gb", "rom.gb", "2" };
    const opts = try Options.parse(&args);
    try std.testing.expectEqualStrings("clip.mp4", opts.mp4_path.?);
    try expect(2, opts.count);
    const tuned = [_][]const u8{ "miyu", "--mp4", "clip.mp4", "--mp4-preset", "fast", "--mp4-crf", "23", "--mp4-audio-bitrate", "160", "gb", "rom.gb" };
    const tuned_opts = try Options.parse(&tuned);
    try std.testing.expectEqualStrings("fast", tuned_opts.mp4_preset.?);
    try expect(23, tuned_opts.mp4_crf.?);
    try expect(160, tuned_opts.mp4_audio_bitrate.?);
    const bad_preset = [_][]const u8{ "miyu", "--mp4", "clip.mp4", "--mp4-preset", "turbo", "gb", "rom.gb" };
    try std.testing.expectError(error.InvalidMp4Preset, Options.parse(&bad_preset));
    const bad_crf = [_][]const u8{ "miyu", "--mp4", "clip.mp4", "--mp4-crf", "52", "gb", "rom.gb" };
    try std.testing.expectError(error.InvalidMp4Crf, Options.parse(&bad_crf));
    const bad_bitrate = [_][]const u8{ "miyu", "--mp4", "clip.mp4", "--mp4-audio-bitrate", "4", "gb", "rom.gb" };
    try std.testing.expectError(error.InvalidMp4AudioBitrate, Options.parse(&bad_bitrate));
    const orphan = [_][]const u8{ "miyu", "--mp4-crf", "20", "gb", "rom.gb" };
    try std.testing.expectError(error.Mp4OptionsRequireMp4, Options.parse(&orphan));
    const with_wav = [_][]const u8{ "miyu", "--mp4", "clip.mp4", "--wav", "clip.wav", "gb", "rom.gb" };
    try std.testing.expectError(error.ConflictingMediaOutputs, Options.parse(&with_wav));
    const with_avi = [_][]const u8{ "miyu", "--mp4", "clip.mp4", "--avi", "clip.avi", "gb", "rom.gb" };
    try std.testing.expectError(error.ConflictingMediaOutputs, Options.parse(&with_avi));
    const collision = [_][]const u8{ "miyu", "--mp4", "out.ppm", "gb", "rom.gb", "1", "out.ppm" };
    try std.testing.expectError(error.ConflictingPaths, Options.parse(&collision));
}

test "parse --webm and reject conflicts or out-of-range WebM tuning" {
    const tuned = [_][]const u8{ "miyu", "--webm", "clip.webm", "--webm-crf", "36", "--webm-cpu-used", "4", "--webm-audio-bitrate", "128", "gba", "rom.gba" };
    const opts = try Options.parse(&tuned);
    try std.testing.expectEqualStrings("clip.webm", opts.webm_path.?);
    try expect(36, opts.webm_crf.?);
    try expect(4, opts.webm_cpu_used.?);
    try expect(128, opts.webm_audio_bitrate.?);
    const bad_crf = [_][]const u8{ "miyu", "--webm", "clip.webm", "--webm-crf", "64", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidWebmCrf, Options.parse(&bad_crf));
    const bad_cpu = [_][]const u8{ "miyu", "--webm", "clip.webm", "--webm-cpu-used", "6", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidWebmCpuUsed, Options.parse(&bad_cpu));
    const bad_bitrate = [_][]const u8{ "miyu", "--webm", "clip.webm", "--webm-audio-bitrate", "513", "gba", "rom.gba" };
    try std.testing.expectError(error.InvalidWebmAudioBitrate, Options.parse(&bad_bitrate));
    const orphan = [_][]const u8{ "miyu", "--webm-crf", "30", "gba", "rom.gba" };
    try std.testing.expectError(error.WebmOptionsRequireWebm, Options.parse(&orphan));
    const both = [_][]const u8{ "miyu", "--mp4", "a.mp4", "--webm", "b.webm", "gba", "rom.gba" };
    try std.testing.expectError(error.ConflictingMediaOutputs, Options.parse(&both));
    const with_wav = [_][]const u8{ "miyu", "--webm", "clip.webm", "--wav", "clip.wav", "gba", "rom.gba" };
    try std.testing.expectError(error.ConflictingMediaOutputs, Options.parse(&with_wav));
    const with_avi = [_][]const u8{ "miyu", "--webm", "clip.webm", "--avi", "clip.avi", "gba", "rom.gba" };
    try std.testing.expectError(error.ConflictingMediaOutputs, Options.parse(&with_avi));
    const collision = [_][]const u8{ "miyu", "--webm", "out.ppm", "gba", "rom.gba", "1", "out.ppm" };
    try std.testing.expectError(error.ConflictingPaths, Options.parse(&collision));
}

test "parse rejects state input and GBA save-kind collisions on other models" {
    const state_conflict = [_][]const u8{ "miyu", "--state-in", "same.state", "gba", "rom.gba", "1", "same.state" };
    try std.testing.expectError(error.ConflictingPaths, Options.parse(&state_conflict));
    for ([_][]const u8{ "auto", "gb", "gbc", "gbc_auto", "sgb", "sgb2" }) |model| {
        const args = [_][]const u8{ "miyu", "--save-kind", "sram", model, "rom.gb" };
        try std.testing.expectError(error.ExpectedGba, Options.parse(&args));
    }
}

test "validatePaths resolves aliases and discovered sidecar sources" {
    const allocator = std.testing.allocator;
    const rom_alias: Options = .{ .model = .gba, .rom_path = "dir/../rom.gba", .output = "./rom.gba" };
    try std.testing.expectError(error.ConflictingPaths, rom_alias.validatePaths(allocator, ".", &.{}));
    const sidecar_alias: Options = .{ .model = .gba, .rom_path = "rom.gba", .output = "out/save.sav" };
    try std.testing.expectError(error.ConflictingPaths, sidecar_alias.validatePaths(allocator, ".", &.{"out/../out/save.sav"}));
    const distinct: Options = .{ .model = .gba, .rom_path = "rom.gba", .output = "out/out.ppm" };
    try distinct.validatePaths(allocator, ".", &.{"rom.sav"});
    if (builtin.os.tag == .windows) {
        const cased: Options = .{ .model = .gba, .rom_path = "C:\\work\\rom.gba", .output = "c:/work/ROM.GBA" };
        try std.testing.expectError(error.ConflictingPaths, cased.validatePaths(allocator, "C:\\work", &.{}));
    }
}

test "validatePaths rejects outputs colliding with an adopted sidecar save" {
    const allocator = std.testing.allocator;
    // main promotes an auto-discovered save into opts.save_path before calling
    // validatePaths; an output alias of that sidecar must be rejected.
    var output_alias: Options = .{
        .model = .gb,
        .rom_path = "dir/rom.gb",
        .save_path = "dir/rom.sav",
        .output = "./dir/rom.sav",
    };
    try std.testing.expectError(error.ConflictingPaths, output_alias.validatePaths(allocator, ".", &.{}));
    // --wav/--state-out/--export-save are outputs too (same normalized path).
    var media_alias: Options = .{
        .model = .gb,
        .rom_path = "dir/rom.gb",
        .save_path = "dir/rom.srm",
        .wav_path = "dir/../dir/rom.srm",
    };
    try std.testing.expectError(error.ConflictingPaths, media_alias.validatePaths(allocator, ".", &.{}));
    var state_alias: Options = .{
        .model = .gb,
        .rom_path = "dir/rom.gb",
        .save_path = "dir/rom.sav",
        .state_out = "dir/rom.sav",
    };
    try std.testing.expectError(error.ConflictingPaths, state_alias.validatePaths(allocator, ".", &.{}));
    var export_alias: Options = .{
        .model = .gb,
        .rom_path = "dir/rom.gb",
        .save_path = "dir/rom.sav",
        .exported = "dir/rom.sav",
    };
    try std.testing.expectError(error.ConflictingPaths, export_alias.validatePaths(allocator, ".", &.{}));
    // A ROM whose own filename is the sidecar candidate (rom.sav) must not be
    // overwritten by the adopted save either.
    var rom_as_save: Options = .{ .model = .gb, .rom_path = "rom.sav", .save_path = "rom.sav" };
    try std.testing.expectError(error.ConflictingPaths, rom_as_save.validatePaths(allocator, ".", &.{}));
    // Unrelated outputs still pass.
    var distinct: Options = .{
        .model = .gb,
        .rom_path = "dir/rom.gb",
        .save_path = "dir/rom.sav",
        .output = "dir/out.ppm",
    };
    try distinct.validatePaths(allocator, ".", &.{});
}
