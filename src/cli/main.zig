// SPDX-License-Identifier: MPL-2.0
//! Headless CLI: parse options, prepare cartridge images, run a fixed frame
//! count, then write snapshots/battery data, media (WAV/AVI/MP4/WebM), PPM/PNG
//! frames or exchange/card files, with optional GDB and Lua scripting.
//!
//! Paths are borrowed from the arg arena. The core lives on the heap since a
//! machine embeds several hundred KiB of RAM.
const std = @import("std");
const miyu = @import("miyu");
const Options = @import("options.zig").Options;
const persistence = @import("persistence.zig");
const sidecar = @import("sidecar.zig");
const cheat_cli = @import("cheats.zig");

/// Process-wide CLI logger; level and sink are reset at the start of `main`.
var cli_log: miyu.Logger = .{};

// Maps GBX mapper metadata onto the GB mapper override table. Special boards take
// rumble/timer behavior from the GBX flags; unknown ids leave header detection as-is.
fn gbxMapper(meta: miyu.Gbx.Meta) ?miyu.Core.GbMbc {
    return switch (meta.mapper) {
        .rom => .none,
        .mbc1 => .mbc1,
        .mbc2 => .mbc2,
        .mbc3 => if (meta.timer) .mbc3_rtc else .mbc3,
        .mbc5 => if (meta.rumble) .mbc5_rumble else .mbc5,
        .mbc7 => .mbc7,
        .mbc1m => .mbc1m,
        .mmm01 => .mmm01,
        .camera => .camera,
        .huc1 => .huc1,
        .huc3 => .huc3,
        .tama5 => .tama5,
        .mbc6 => .mbc6,
        .unknown => null,
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const raw = try init.minimal.args.toSlice(arena);
    var opts = try Options.parse(raw);
    if (opts.version) {
        var version_buffer: [64]u8 = undefined;
        const version_text = try std.fmt.bufPrint(&version_buffer, "miyu {s}\n", .{miyu.version});
        try std.Io.File.stdout().writeStreamingAll(init.io, version_text);
        return;
    }
    cli_log = .{};
    cli_log.setLevel(opts.log_level orelse if (opts.debug) .debug else .info);
    const requested_model = opts.model;
    const count = opts.count;
    const output = opts.output;
    const bios_path = opts.bios_path;
    var patch_path = opts.patch_path;
    const input = opts.input;
    var save_path = opts.save_path;
    const card = opts.card;
    const card_out = opts.card_out;
    const card_scale: u32 = opts.card_scale orelse 1;
    const card_margin: u32 = opts.card_margin orelse 0;
    const imported = opts.imported;
    const exported = opts.exported;
    const mapper = opts.mapper;
    var state_in = opts.state_in;
    const state_out = opts.state_out;
    const kind = opts.kind;
    const rtc_time = opts.rtc_time;
    const tilt = opts.tilt;
    const gyro = opts.gyro;
    const solar = opts.solar;
    const palette = opts.palette;
    const wav_path = opts.wav_path;
    const avi_path = opts.avi_path;
    const mp4_path = opts.mp4_path;
    const webm_path = opts.webm_path;
    const script_path = opts.script_path;
    var cheats_path = opts.cheats_path;
    var symbols_path = opts.symbols_path;
    const gdb_port = opts.gdb_port;
    var config_path = opts.config_path;
    const replay = input != null;
    const cwd = std.Io.Dir.cwd();
    // ROM-adjacent sidecars: explicit flags always win. Find the first existing
    // same-stem patch/save/cheats/state beside the ROM. Explicit save sources
    // (`--state-in`, `--import-save`, `--save`) suppress the competing auto
    // sidecar: a stale rom.sav must not conflict with an explicit state/import,
    // and a rom.state must not override an explicitly chosen battery image.
    const explicit_save_source = save_path != null or imported != null or state_in != null;
    const explicit_battery_source = save_path != null or imported != null;
    if (patch_path == null) patch_path = try sidecar.findFirst(init.io, cwd, arena, opts.rom_path, &sidecar.patch_extensions);
    if (save_path == null and !explicit_save_source) save_path = try sidecar.findFirst(init.io, cwd, arena, opts.rom_path, &sidecar.save_extensions);
    if (cheats_path == null) cheats_path = try sidecar.findFirst(init.io, cwd, arena, opts.rom_path, &sidecar.cheats_extensions);
    if (state_in == null and !explicit_battery_source) state_in = try sidecar.findFirst(init.io, cwd, arena, opts.rom_path, &sidecar.state_extensions);
    if (symbols_path == null) symbols_path = try sidecar.findFirst(init.io, cwd, arena, opts.rom_path, &sidecar.symbols_extensions);
    const source = try cwd.readFileAlloc(init.io, opts.rom_path, arena, .limited(64 * 1024 * 1024 + 1));
    // GBX images append a 64-byte metadata footer. Strip it before header/model
    // detection and patching; plain GB images raise NotGbx and pass through
    // unchanged, while an invalid footer is a hard error.
    const gbx_meta: ?miyu.Gbx.Meta = miyu.Gbx.parse(source) catch |err| switch (err) {
        error.NotGbx => null,
        error.InvalidGbx => return err,
    };
    const rom_image = if (gbx_meta) |meta| meta.romBytes(source) else source;
    var rom: []const u8 = if (patch_path) |path| try miyu.Patch.apply(arena, rom_image, try cwd.readFileAlloc(init.io, path, arena, .limited(64 * 1024 * 1024))) else rom_image;
    // Without --config, look for miyu.ini in the portable/user config directory;
    // a missing default file is ignored, while an explicit path remains an error.
    if (config_path == null) {
        var dirs = try miyu.Paths.resolve(arena, init.environ_map);
        defer dirs.deinit();
        const candidate = try std.fs.path.join(arena, &.{ dirs.config_dir, miyu.Paths.config_file_name });
        if (cwd.statFile(init.io, candidate, .{})) |_| {
            config_path = candidate;
            cli_log.debug(.config, "auto config: {s}", .{candidate});
        } else |_| {}
    }
    // Sidecars are discovered after `Options.parse`; recheck every effective
    // input (explicit or auto) against outputs with normalized path comparison.
    // The adopted save sidecar is an output too: promote it into `opts` so an
    // explicit output/wav/state-out/export path cannot clobber it (or be
    // clobbered by it), matching the explicit `--save` validation rules.
    opts.save_path = save_path;
    const cwd_path = try cwd.realPathFileAlloc(init.io, ".", arena);
    try opts.validatePaths(arena, cwd_path, &.{ patch_path, cheats_path, state_in, symbols_path, config_path });
    // Parse the override INI once before construction: a GB section can pick
    // the model and `mbc` override; applyGba/applyGb run right after init,
    // before save/RTC load and `--save-kind`. Global [miyu] log_level/frameskip
    // defaults apply only when no explicit CLI flag was given.
    var config_opt: ?miyu.Config = null;
    defer if (config_opt) |*config| config.deinit();
    if (config_path) |path| {
        const config_text = try cwd.readFileAlloc(init.io, path, arena, .limited(1024 * 1024));
        config_opt = miyu.Config.parse(arena, config_text) catch |err| {
            cli_log.err(.config, "Config error: {s}", .{@errorName(err)});
            return err;
        };
        if (opts.log_level == null and !opts.debug) {
            if (config_opt.?.log_level) |level| cli_log.setLevel(level);
        }
    }
    // Load firmware before model selection so known BIOS resolves `auto`; the
    // 16385-byte cap preserves the existing size validation.
    var bios_image: ?[]const u8 = null;
    if (bios_path) |path| bios_image = try cwd.readFileAlloc(init.io, path, arena, .limited(16385));
    // Effective model: CLI model > per-title GB override > known BIOS > header.
    // A config `model = auto` falls through.
    const model: miyu.Model = if (requested_model != .auto)
        requested_model
    else blk: {
        if (config_opt) |*config| {
            if (config.gbModelOverride(rom)) |configured| {
                if (configured != .auto) break :blk configured;
            }
        }
        if (bios_image) |image| {
            if (miyu.firmwareModel(image)) |detected| break :blk detected;
        }
        break :blk miyu.autoModelForRom(rom);
    };
    // Load cheats before construction: static ROM patches (GB Game Genie + GBA
    // ROM patches) alter the caller-owned ROM copy used for Core.init.
    // prepareRom leaves the image untouched on platform mismatch.
    var cheats: miyu.Cheats = .{};
    if (cheats_path) |path| {
        const cheat_source = try cwd.readFileAlloc(init.io, path, arena, .limited(4 * 1024 * 1024));
        _ = miyu.CheatFiles.loadIntoAlloc(arena, &cheats, cheat_source) catch |err| {
            cli_log.err(.cheats, "Cheat file error: {s}", .{@errorName(err)});
            return err;
        };
        rom = (try cheat_cli.prepareRom(arena, rom, &cheats, model)).rom;
    }
    const core = try arena.create(miyu.Core);
    // GB mapper priority: `--mapper` > config `mbc` key > header/board detection.
    // GBA keeps the old path, ignores GB sections; explicit GBA mapper still fails.
    const gb_mbc: ?miyu.Core.GbMbc = if (model == .gba or mapper != null)
        null
    else if (config_opt) |*config| config.gbMbcOverride(rom) orelse (if (gbx_meta) |meta| gbxMapper(meta) else null) else if (gbx_meta) |meta| gbxMapper(meta) else null;
    if (bios_image) |image| {
        const known = try miyu.knownFirmware(model, image);
        cli_log.info(.core, "BIOS: {s}", .{if (known) "known" else "custom"});
        try core.bootIntoWithMbc(model, rom, image, mapper, gb_mbc);
    } else try core.initIntoWithMbc(model, rom, mapper, gb_mbc);
    var cheat_hook: cheat_cli.CheatHook = .{ .cheats = &cheats };
    if (cheats.hook_pc != null) core.setStepHook(.{ .context = &cheat_hook, .callback = cheat_cli.CheatHook.run });
    if (gbx_meta) |meta| {
        if (isGb(core) and meta.ram_size > 0 and meta.ram_size <= core.gb.bus.sram.len)
            core.gb.bus.ram_size = @intCast(meta.ram_size);
    }
    if (isGb(core) and core.gb.bus.flashSize() != 0) {
        // MBC6 keeps its 1 MiB flash off the machine; the CLI owns the buffer.
        const flash = try arena.create([0x100000]u8);
        @memset(flash, 0xff);
        core.gb.bus.flash = flash;
    }
    // Both appliers are gated on the effective model (GB never touches GBA, and
    // vice versa). `--palette` still beats a configured palette; the GB `mbc`
    // key was already resolved before construction.
    if (config_opt) |*config| {
        if (model == .gba) {
            _ = config.applyGba(core) catch |err| {
                cli_log.err(.config, "Config error: {s}", .{@errorName(err)});
                return err;
            };
        } else {
            _ = config.applyGb(core) catch |err| {
                cli_log.err(.config, "Config error: {s}", .{@errorName(err)});
                return err;
            };
        }
    }
    if (kind) |k| try core.setSaveKind(k);
    const host_now = rtc_time orelse std.Io.Clock.real.now(init.io).toSeconds();
    var loaded_size: ?usize = null;
    if (save_path) |path| {
        loaded_size = try persistence.load(init.io, arena, core, path, host_now);
    }
    if (imported) |path| {
        const raw_save = try miyu.SharkPort.decode(arena, rom, try cwd.readFileAlloc(init.io, path, arena, .limited(1024 * 1024)));
        // An explicit non-auto `--save-kind` wins; otherwise unmarked carts
        // adopt the chip matching the raw image length like `--save` images.
        try persistence.importBattery(core, raw_save, kind != null and kind.? != .auto);
    }
    if (isGba(core) and core.gba.bus.reader != null) miyu.EReader.calibrate(core.gba.bus.save.bytes());
    if (state_in) |path| {
        const data = try cwd.readFileAlloc(init.io, path, arena, .limited(4 * 1024 * 1024));
        defer arena.free(data);
        try core.loadState(arena, data);
    } else if (bios_path != null) {
        var elapsed: u64 = 0;
        // Cap boot at roughly ten seconds of emulated time (about 597 frames).
        const entry: u32 = if (model == .gba) 0x08000000 else 0x100;
        const budget: u64 = if (model == .gba) 167772160 else 41943040;
        errdefer cli_log.err(.core, "Boot failed: pc=0x{x} cycles={d}", .{ core.pc(), elapsed });
        while (core.pc() != entry or (model != .gba and core.gb.bus.boot != null)) {
            if (elapsed >= budget) return error.BootTimeout;
            elapsed += try core.step();
        }
        cli_log.info(.core, "Boot: pc=0x{x} cycles={d}", .{ core.pc(), elapsed });
    }
    // Live host sensors override initial/restored values. Fresh RTC starts from
    // the host clock (or --rtc-time); an existing battery trailer/snapshot keeps
    // its persisted calendar.
    if (tilt) |xy| core.setTilt(xy[0], xy[1]);
    if (gyro) |rate| core.setGyro(rate);
    if (solar) |light| core.setSolar(light);
    if (palette) |colors| try core.setDmgPalette(colors);
    if (isGba(core) and core.gba.bus.rtc.enabled and loaded_size == null and state_in == null)
        try core.setRtcTime(rtc_time orelse host_now);
    if (card) |path| {
        const reader = if (core.gba.bus.reader) |*device| device else return error.ExpectedEReader;
        const card_data = try cwd.readFileAlloc(init.io, path, arena, .limited(32 * 1024 * 1024));
        var strip: miyu.EReaderScan.Strip = undefined;
        if (miyu.Png.isPng(card_data)) {
            strip = try miyu.EReaderScan.scanPng(arena, card_data, .{});
            if (!reader.queueStrip(strip)) return error.CardQueueFull;
        } else {
            const slot: u4 = @truncate(@as(u8, reader.head) +% reader.queued);
            if (reader.queued == reader.cards.len) return error.CardQueueFull;
            if (!reader.queueCard(card_data)) return error.InvalidCard;
            strip = reader.cards[@intCast(slot)];
        }
        if (card_out) |out_path| {
            const rendered = try miyu.EReaderScan.encodePng(arena, strip, .{ .scale = card_scale, .margin = card_margin });
            try persistence.writeAtomic(init.io, out_path, rendered);
        }
    }
    var script: ?miyu.Script = null;
    defer if (script) |*s| s.deinit();
    if (script_path) |path| {
        const script_source = try cwd.readFileAlloc(init.io, path, arena, .limited(4 * 1024 * 1024));
        script = try miyu.Script.initWithScriptPath(core, path);
        script.?.load(script_source, path) catch |err| {
            cli_log.err(.script, "Script error: {s}", .{script.?.lastError() orelse @errorName(err)});
            return err;
        };
    }
    if (gdb_port) |port| {
        var server = try miyu.Gdb.Server.init(arena, init.io, port);
        defer server.deinit();
        cli_log.info(.gdb, "GDB server listening on 127.0.0.1:{d}", .{server.port()});
        try server.accept();
        var symbols: ?miyu.Symbols.Symbols = null;
        defer if (symbols) |*s| s.deinit(arena);
        if (symbols_path) |path| {
            const data = try cwd.readFileAlloc(init.io, path, arena, .limited(4 * 1024 * 1024));
            symbols = miyu.Symbols.Symbols.loadAny(arena, data) catch |err| {
                cli_log.err(.debugger, "Symbols error: {s}", .{@errorName(err)});
                return err;
            };
        }
        var debugger = miyu.Debugger.init(core);
        if (symbols) |*s| debugger.setSymbols(s);
        var stub = miyu.Gdb.GdbStub.init(&debugger);
        while (true) {
            switch (try server.pump(&stub, 200_000)) {
                .disconnected => break,
                .paused, .idle => std.Io.sleep(init.io, .fromMilliseconds(1), .awake) catch {},
                .running => {},
            }
        }
    }
    var wav_recorder: ?miyu.WavRecorder = null;
    if (wav_path != null) wav_recorder = miyu.WavRecorder.init(arena);
    var avi_recorder: ?miyu.AviRecorder = null;
    if (avi_path != null) avi_recorder = miyu.AviRecorder.init(arena);
    const movie_container: ?miyu.MovieRecorder.Container = if (mp4_path != null) .mp4 else if (webm_path != null) .webm else null;
    const movie_path = mp4_path orelse webm_path;
    var movie_recorder: ?miyu.MovieRecorder = null;
    if (movie_path) |path| movie_recorder = try miyu.MovieRecorder.init(arena, init.io, cwd, movie_container.?, path);
    defer if (movie_recorder) |*recorder| recorder.deinit();
    const movie_options: ?miyu.MovieRecorder.EncodeOptions = if (movie_container) |container| switch (container) {
        .mp4 => .{ .mp4 = .{
            .preset = opts.mp4_preset orelse miyu.MovieRecorder.default_mp4_preset,
            .crf = opts.mp4_crf orelse miyu.MovieRecorder.default_mp4_crf,
            .audio_bitrate_kbps = opts.mp4_audio_bitrate orelse miyu.MovieRecorder.default_mp4_audio_bitrate,
        } },
        .webm => .{ .webm = .{
            .crf = opts.webm_crf orelse miyu.MovieRecorder.default_webm_crf,
            .cpu_used = opts.webm_cpu_used orelse miyu.MovieRecorder.default_webm_cpu_used,
            .audio_bitrate_kbps = opts.webm_audio_bitrate orelse miyu.MovieRecorder.default_webm_audio_bitrate,
        } },
    } else null;
    const encoder = blk: {
        if (init.environ_map.get("MIYU_ENCODER")) |configured| {
            const trimmed = std.mem.trim(u8, configured, " \t\r\n");
            if (trimmed.len != 0) break :blk trimmed;
        }
        break :blk miyu.MovieRecorder.default_encoder;
    };
    const frameskip: u32 = opts.frameskip orelse if (config_opt) |cfg| cfg.frameskip orelse 0 else 0;
    cli_log.debug(.cli, "run: model={s} rom_bytes={d} frames={d} frameskip={d}", .{ @tagName(model), rom.len, count, frameskip });
    if (frameskip > 0) {
        cli_log.debug(.cli, "frameskip: advancing {d} warmup frames before input, capture and script callbacks", .{frameskip});
        var discard_audio: [4096][2]i16 = undefined;
        for (0..frameskip) |_| {
            // Warmup frames are still emulated gameplay: apply per-frame runtime
            // cheats like `stepFrame` does; PC-hook sets already run via the
            // installed step hook, so both cheat styles match frameskip 0.
            if (cheats.hook_pc == null) cheats.apply(core);
            _ = try core.runFrame();
            // Queued audio from skipped frames must not leak into WAV/MP4/WebM.
            while (core.drainAudio(&discard_audio) != 0) {}
        }
    }
    const origin = if (model == .gba) core.gba.cycles / 280896 * 280896 else 0;
    var frame_apply: cheat_cli.FrameApply = .{ .origin = origin };
    var next: u32 = 0;
    if (input) |events_text| {
        var events = std.mem.tokenizeScalar(u8, events_text, ',');
        while (events.next()) |event| {
            const sep = std.mem.indexOfScalar(u8, event, ':') orelse return error.InvalidInput;
            const at = try std.fmt.parseInt(u32, event[0..sep], 10);
            if (at < next) return error.InvalidInput;
            if (at >= count) break;
            // Cinema samples input at the preceding VBlank, before line zero.
            if (model == .gba and at != 0) {
                // Record every full frame before the event's preceding frame
                // instead of skipping straight to its VBlank: AVI/MP4/WebM,
                // script frame callbacks and frame-indexed cheats must see
                // those frames just like the non-replay path.
                const event_frame_start = origin + @as(u64, at - 1) * 280896;
                while (core.gba.cycles < event_frame_start) {
                    frame_apply.run(core, &cheats);
                    try stepFrame(core, &cheats, &avi_recorder, &wav_recorder, &movie_recorder, &script, false);
                }
                frame_apply.run(core, &cheats);
                const cycle = event_frame_start + 160 * 1232;
                while (core.gba.cycles < cycle) _ = try core.step();
                try captureAudio(core, &wav_recorder, &movie_recorder);
            } else for (next..at) |_| {
                try stepFrame(core, &cheats, &avi_recorder, &wav_recorder, &movie_recorder, &script, true);
            }
            core.setKeys(try std.fmt.parseInt(u16, event[sep + 1 ..], 16));
            next = at;
        }
    }
    if (replay and model == .gba) {
        while (core.gba.cycles < origin + @as(u64, count) * 280896) {
            frame_apply.run(core, &cheats);
            try stepFrame(core, &cheats, &avi_recorder, &wav_recorder, &movie_recorder, &script, false);
        }
    } else for (next..count) |_| {
        try stepFrame(core, &cheats, &avi_recorder, &wav_recorder, &movie_recorder, &script, true);
    }
    if (wav_recorder) |*recorder| {
        try captureAudio(core, &wav_recorder, &movie_recorder);
        const wav = try recorder.encode(arena);
        try cwd.writeFile(init.io, .{ .sub_path = wav_path.?, .data = wav });
    }
    if (avi_recorder) |*recorder| {
        const avi = try recorder.encode(arena);
        try cwd.writeFile(init.io, .{ .sub_path = avi_path.?, .data = avi });
    }
    if (movie_recorder) |*recorder| {
        recorder.encode(encoder, movie_options.?) catch |err| {
            if (err == error.EncoderUnavailable) cli_log.err(.media, "{s} encoder not found: set MIYU_ENCODER or install {s} on PATH", .{ if (movie_container.? == .mp4) "MP4" else "WebM", miyu.MovieRecorder.default_encoder });
            return err;
        };
    }
    if (exported) |path| {
        const format: miyu.SharkPort.Format = if (std.ascii.endsWithIgnoreCase(path, ".gsv")) .gsv else if (std.ascii.endsWithIgnoreCase(path, ".sps") or std.ascii.endsWithIgnoreCase(path, ".xps")) .sps else return error.InvalidSaveFormat;
        const encoded = try miyu.SharkPort.encode(arena, format, rom, core.gba.bus.save.bytes());
        try persistence.writeAtomic(init.io, path, encoded);
    }
    if (save_path) |path| try persistence.save(init.io, arena, core, path, loaded_size, host_now);
    if (state_out) |path| {
        const data = try core.saveState(arena);
        defer arena.free(data);
        try persistence.writeAtomic(init.io, path, data);
    }
    const frame = core.frame();
    cli_log.info(.cli, "{s} {d}x{d} frames={d}", .{ @tagName(model), frame.width, frame.height, count });
    if (output) |path| {
        if (std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".png")) {
            const rgb = try arena.alloc(u8, frame.pixels.len * 3);
            frame.rgb24(rgb);
            const encoded = try miyu.Png.encode(arena, rgb, frame.width, frame.height, .rgb);
            try cwd.writeFile(init.io, .{ .sub_path = path, .data = encoded });
        } else {
            const data = try arena.alloc(u8, 32 + frame.pixels.len * 3);
            const header = try std.fmt.bufPrint(data, "P6\n{d} {d}\n255\n", .{ frame.width, frame.height });
            const end = header.len + frame.pixels.len * 3;
            frame.rgb24(data[header.len..end]);
            try cwd.writeFile(init.io, .{ .sub_path = path, .data = data[0..end] });
        }
    }
}

fn isGb(core: *const miyu.Core) bool {
    return switch (core.*) {
        .gb => true,
        .gba => false,
    };
}

fn isGba(core: *const miyu.Core) bool {
    return !isGb(core);
}

fn stepFrame(core: *miyu.Core, cheats: *const miyu.Cheats, video: *?miyu.AviRecorder, audio: *?miyu.WavRecorder, movie: *?miyu.MovieRecorder, script: *?miyu.Script, apply_cheats: bool) !void {
    if (apply_cheats and cheats.hook_pc == null) cheats.apply(core);
    _ = try core.runFrame();
    try captureFrame(core, video, audio, movie, script);
}

fn captureFrame(core: *miyu.Core, video: *?miyu.AviRecorder, audio: *?miyu.WavRecorder, movie: *?miyu.MovieRecorder, script: *?miyu.Script) !void {
    if (video.*) |*recorder| try recorder.append(core.frame());
    if (movie.*) |*recorder| try recorder.append(core.frame());
    try captureAudio(core, audio, movie);
    if (script.*) |*host| host.frame() catch |err| {
        cli_log.err(.script, "Script error: {s}", .{host.lastError() orelse @errorName(err)});
        return err;
    };
}

fn captureAudio(core: *miyu.Core, wav: *?miyu.WavRecorder, movie: *?miyu.MovieRecorder) !void {
    if (wav.* == null and movie.* == null) return;
    var buffer: [4096][2]i16 = undefined;
    while (true) {
        const frames = core.drainAudio(&buffer);
        if (frames == 0) break;
        if (wav.*) |*recorder| try recorder.append(buffer[0..frames]);
        if (movie.*) |*recorder| try recorder.appendAudio(buffer[0..frames]);
        if (frames < buffer.len) break;
    }
}

test "GBX mapper metadata maps to the GB override table" {
    const base: miyu.Gbx.Meta = .{
        .mapper_id = "MBC6".*,
        .mapper = .mbc6,
        .battery = true,
        .rumble = false,
        .timer = false,
        .rom_size = 0x200000,
        .ram_size = 0x8000,
        .vars = @splat(0),
        .footer_size = 64,
        .major = 1,
        .minor = 0,
    };
    try std.testing.expectEqual(@as(?miyu.Core.GbMbc, .mbc6), gbxMapper(base));
    var meta = base;
    meta.mapper = .mbc3;
    meta.timer = true;
    try std.testing.expectEqual(@as(?miyu.Core.GbMbc, .mbc3_rtc), gbxMapper(meta));
    meta.timer = false;
    try std.testing.expectEqual(@as(?miyu.Core.GbMbc, .mbc3), gbxMapper(meta));
    meta.mapper = .mbc5;
    meta.rumble = true;
    try std.testing.expectEqual(@as(?miyu.Core.GbMbc, .mbc5_rumble), gbxMapper(meta));
    meta.rumble = false;
    try std.testing.expectEqual(@as(?miyu.Core.GbMbc, .mbc5), gbxMapper(meta));
    meta.mapper = .rom;
    try std.testing.expectEqual(@as(?miyu.Core.GbMbc, .none), gbxMapper(meta));
    meta.mapper = .unknown;
    try std.testing.expect(gbxMapper(meta) == null);
}
