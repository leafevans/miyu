// SPDX-License-Identifier: MPL-2.0
//! Optional MP4/WebM capture: streams RGB24 frames and stereo PCM into temp raw
//! files, then delegates encoding/muxing to an external encoder.
//!
//! MP4 = H.264 + AAC; WebM = VP9 + Opus. WAV/AVI stay the zero-dependency path;
//! this module never links a codec into the core. Temp files sit beside the
//! output and are removed once the encoder exits.
const std = @import("std");
const Frame = @import("../core.zig").Frame;

/// Streaming RGB24/PCM recorder that delegates compressed movie encoding to an
/// external encoder. Raw frames never stay in memory.
pub const MovieRecorder = struct {
    /// Output container and codec family.
    pub const Container = enum { mp4, webm };

    /// Encoder executable looked up on PATH when `MIYU_ENCODER` is unset.
    pub const default_encoder = "ffmpeg";
    /// Captured video runs at a fixed 60 fps, matching the AVI recorder.
    pub const default_rate: u32 = 60;
    /// Default PCM rate; use `initWithSampleRate` for a custom Core rate.
    pub const default_sample_rate: u32 = 48000;
    /// MP4 (H.264/AAC) defaults; `mp4_presets` lists supported x264 presets.
    pub const default_mp4_preset = "veryfast";
    /// Default x264 CRF (0..51).
    pub const default_mp4_crf: u8 = 18;
    /// Default MP4 audio bitrate in kbps.
    pub const default_mp4_audio_bitrate: u16 = 192;
    /// x264 preset names accepted by `isMp4Preset` and `encode`.
    pub const mp4_presets = [_][]const u8{
        "ultrafast", "superfast", "veryfast", "faster",   "fast",
        "medium",    "slow",      "slower",   "veryslow", "placebo",
    };
    /// WebM (VP9/Opus) defaults.
    pub const default_webm_crf: u8 = 32;
    /// Default VP9 `-cpu-used` value (0..5).
    pub const default_webm_cpu_used: u8 = 2;
    /// Default WebM audio bitrate in kbps.
    pub const default_webm_audio_bitrate: u16 = 128;
    /// Encoder tuning bounds, also enforced by `encode`.
    pub const max_mp4_crf: u8 = 51;
    /// Maximum accepted WebM CRF.
    pub const max_webm_crf: u8 = 63;
    /// Maximum accepted VP9 `-cpu-used` value.
    pub const max_webm_cpu_used: u8 = 5;
    /// Minimum accepted audio bitrate in kbps.
    pub const min_audio_bitrate_kbps: u16 = 8;
    /// Maximum accepted audio bitrate in kbps.
    pub const max_audio_bitrate_kbps: u16 = 512;

    /// MP4 encoder controls; `preset` must be one of `mp4_presets`.
    pub const Mp4Options = struct {
        preset: []const u8 = default_mp4_preset,
        crf: u8 = default_mp4_crf,
        audio_bitrate_kbps: u16 = default_mp4_audio_bitrate,
    };

    /// WebM encoder controls.
    pub const WebmOptions = struct {
        crf: u8 = default_webm_crf,
        cpu_used: u8 = default_webm_cpu_used,
        audio_bitrate_kbps: u16 = default_webm_audio_bitrate,
    };

    /// Encoder controls; the active tag must match the recorder container.
    pub const EncodeOptions = union(Container) {
        mp4: Mp4Options,
        webm: WebmOptions,
    };

    /// True when `preset` names a supported x264 preset (`mp4_presets`).
    pub fn isMp4Preset(preset: []const u8) bool {
        for (mp4_presets) |known| if (std.mem.eql(u8, preset, known)) return true;
        return false;
    }

    /// True when `kbps` lies in the encoder's accepted audio bitrate range.
    pub fn isValidAudioBitrate(kbps: u16) bool {
        return kbps >= min_audio_bitrate_kbps and kbps <= max_audio_bitrate_kbps;
    }

    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    container: Container,
    output_path: []const u8,
    video_path: []u8,
    audio_path: []u8,
    video_file: ?std.Io.File,
    audio_file: ?std.Io.File,
    rgb: std.ArrayList(u8) = .empty,
    width: u16 = 0,
    height: u16 = 0,
    sample_rate: u32 = default_sample_rate,
    frame_count: u32 = 0,
    audio_bytes: u64 = 0,

    /// Open temp raw video/audio files beside `output_path` for streaming.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, container: Container, output_path: []const u8) !MovieRecorder {
        return initWithSampleRate(allocator, io, cwd, container, output_path, default_sample_rate);
    }

    /// Use when the Core runs at a non-default output sample rate.
    pub fn initWithSampleRate(allocator: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, container: Container, output_path: []const u8, sample_rate: u32) !MovieRecorder {
        const video_path = try std.fmt.allocPrint(allocator, "{s}.miyu-video.tmp", .{output_path});
        errdefer allocator.free(video_path);
        const audio_path = try std.fmt.allocPrint(allocator, "{s}.miyu-audio.tmp", .{output_path});
        errdefer allocator.free(audio_path);
        const video_file = try cwd.createFile(io, video_path, .{});
        // Also owns the video temp file: if opening the audio file fails, this
        // closes and removes it exactly once (closing here as well would close
        // the same handle twice).
        errdefer {
            video_file.close(io);
            cwd.deleteFile(io, video_path) catch {};
        }
        const audio_file = try cwd.createFile(io, audio_path, .{});
        return .{
            .allocator = allocator,
            .io = io,
            .cwd = cwd,
            .container = container,
            .output_path = output_path,
            .video_path = video_path,
            .audio_path = audio_path,
            .video_file = video_file,
            .audio_file = audio_file,
            .sample_rate = sample_rate,
        };
    }

    /// Close raw files if still open and remove temp files. Safe after `encode`.
    pub fn deinit(self: *MovieRecorder) void {
        self.closeFiles();
        self.cwd.deleteFile(self.io, self.video_path) catch {};
        self.cwd.deleteFile(self.io, self.audio_path) catch {};
        self.allocator.free(self.video_path);
        self.allocator.free(self.audio_path);
        self.rgb.deinit(self.allocator);
        self.* = undefined;
    }

    fn closeFiles(self: *MovieRecorder) void {
        if (self.video_file) |file| {
            file.close(self.io);
            self.video_file = null;
        }
        if (self.audio_file) |file| {
            file.close(self.io);
            self.audio_file = null;
        }
    }

    /// Append one displayed frame as top-down RGB24. The first frame sets the
    /// output dimensions; later frames must match.
    pub fn append(self: *MovieRecorder, frame: Frame) !void {
        if (frame.width == 0 or frame.height == 0 or frame.pixels.len != @as(usize, frame.width) * frame.height)
            return error.InvalidFrame;
        const first = self.frame_count == 0;
        if (!first and (self.width != frame.width or self.height != frame.height)) {
            return error.FrameSizeMismatch;
        }
        const file = self.video_file orelse return error.RecorderClosed;
        const byte_len = frame.pixels.len * 3;
        if (self.rgb.items.len < byte_len) try self.rgb.resize(self.allocator, byte_len);
        const bytes = self.rgb.items[0..byte_len];
        frame.rgb24(bytes);
        try file.writeStreamingAll(self.io, bytes);
        // Dimensions are committed only after the frame has been written, so a
        // failed or rejected first append leaves the recorder unconfigured.
        if (first) {
            self.width = frame.width;
            self.height = frame.height;
        }
        self.frame_count += 1;
    }

    /// Append stereo PCM frames as little-endian interleaved s16le.
    pub fn appendAudio(self: *MovieRecorder, samples: []const [2]i16) !void {
        if (samples.len == 0) return;
        const file = self.audio_file orelse return error.RecorderClosed;
        var pcm: [4096 * 4]u8 = undefined;
        var offset: usize = 0;
        while (offset < samples.len) {
            const n = @min(samples.len - offset, 4096);
            for (samples[offset..][0..n], 0..) |channels, i| {
                const base = i * 4;
                std.mem.writeInt(i16, pcm[base..][0..2], channels[0], .little);
                std.mem.writeInt(i16, pcm[base + 2 ..][0..2], channels[1], .little);
            }
            try file.writeStreamingAll(self.io, pcm[0 .. n * 4]);
            offset += n;
        }
        self.audio_bytes += samples.len * 4;
    }

    /// Encode streamed raw files to the recorder container using `encoder`
    /// (a path or a name resolved via PATH) and remove the temp files.
    /// Relative paths use the `cwd` passed to `init`, also the encoder's
    /// working dir.
    ///
    /// Errors: `NoFrames`, `InvalidFrame`, `FrameSizeMismatch`, `RecorderClosed`,
    /// `ContainerMismatch`, `InvalidEncodeOptions`, `EncoderUnavailable`
    /// (missing/unstartable encoder), `EncoderFailed` (non-zero exit or
    /// diagnostic overflow), plus I/O and alloc errors.
    pub fn encode(self: *MovieRecorder, encoder: []const u8, options: EncodeOptions) !void {
        if (self.frame_count == 0) return error.NoFrames;
        if (std.meta.activeTag(options) != self.container) return error.ContainerMismatch;
        switch (options) {
            .mp4 => |o| if (o.crf > max_mp4_crf or !isMp4Preset(o.preset) or !isValidAudioBitrate(o.audio_bitrate_kbps)) return error.InvalidEncodeOptions,
            .webm => |o| if (o.crf > max_webm_crf or o.cpu_used > max_webm_cpu_used or !isValidAudioBitrate(o.audio_bitrate_kbps)) return error.InvalidEncodeOptions,
        }
        self.closeFiles();
        defer {
            self.cwd.deleteFile(self.io, self.video_path) catch {};
            self.cwd.deleteFile(self.io, self.audio_path) catch {};
        }

        var size_buf: [32]u8 = undefined;
        const video_size = try std.fmt.bufPrint(&size_buf, "{d}x{d}", .{ self.width, self.height });
        var fps_buf: [8]u8 = undefined;
        const fps_text = try std.fmt.bufPrint(&fps_buf, "{d}", .{default_rate});
        var rate_buf: [16]u8 = undefined;
        const rate_text = try std.fmt.bufPrint(&rate_buf, "{d}", .{self.sample_rate});
        var crf_buf: [8]u8 = undefined;
        var cpu_buf: [8]u8 = undefined;
        var audio_rate_buf: [16]u8 = undefined;

        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(self.allocator);
        try args.appendSlice(self.allocator, &.{
            encoder,    "-hide_banner", "-loglevel", "error", "-y",
            "-f",       "rawvideo",     "-pix_fmt",  "rgb24", "-video_size",
            video_size, "-framerate",   fps_text,    "-i",    self.video_path,
        });
        const has_audio = self.audio_bytes != 0;
        if (has_audio) try args.appendSlice(self.allocator, &.{
            "-f", "s16le", "-ar", rate_text, "-ac", "2", "-i", self.audio_path,
        });
        const label = switch (self.container) {
            .mp4 => "MP4",
            .webm => "WebM",
        };
        switch (options) {
            .mp4 => |o| {
                const crf_text = try std.fmt.bufPrint(&crf_buf, "{d}", .{o.crf});
                const audio_rate_text = try std.fmt.bufPrint(&audio_rate_buf, "{d}k", .{o.audio_bitrate_kbps});
                try args.appendSlice(self.allocator, &.{
                    "-c:v", "libx264", "-preset", o.preset, "-crf", crf_text, "-pix_fmt", "yuv420p",
                });
                if (has_audio) try args.appendSlice(self.allocator, &.{
                    "-c:a", "aac", "-b:a", audio_rate_text, "-shortest",
                });
                try args.appendSlice(self.allocator, &.{ "-movflags", "+faststart", "-f", "mp4", self.output_path });
            },
            .webm => |o| {
                const crf_text = try std.fmt.bufPrint(&crf_buf, "{d}", .{o.crf});
                const cpu_text = try std.fmt.bufPrint(&cpu_buf, "{d}", .{o.cpu_used});
                const audio_rate_text = try std.fmt.bufPrint(&audio_rate_buf, "{d}k", .{o.audio_bitrate_kbps});
                try args.appendSlice(self.allocator, &.{
                    "-c:v", "libvpx-vp9", "-b:v", "0", "-crf", crf_text, "-deadline", "good", "-cpu-used", cpu_text, "-row-mt", "1", "-pix_fmt", "yuv420p",
                });
                if (has_audio) try args.appendSlice(self.allocator, &.{
                    "-c:a", "libopus", "-b:a", audio_rate_text, "-shortest",
                });
                try args.appendSlice(self.allocator, &.{ "-f", "webm", self.output_path });
            },
        }

        const result = std.process.run(self.allocator, self.io, .{
            .argv = args.items,
            .cwd = .{ .dir = self.cwd },
            .stderr_limit = .limited(64 * 1024),
            .stdout_limit = .limited(4096),
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.EncoderFailed,
            else => return error.EncoderUnavailable,
        };
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) {
            const detail = std.mem.trimEnd(u8, result.stderr, "\r\n");
            if (detail.len != 0) std.debug.print("{s} encoder failed: {s}\n", .{ label, detail });
            return error.EncoderFailed;
        }
    }
};

test "movie recorder streams RGB24 frames and little-endian stereo PCM" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var recorder = try MovieRecorder.init(allocator, io, tmp.dir, .mp4, "capture.mp4");
    defer recorder.deinit();
    const pixels = [_]u16{ 0x001f, 0x03e0, 0x7c00, 0x7fff };
    try recorder.append(.{ .width = 2, .height = 2, .pixels = &pixels });
    try recorder.appendAudio(&.{ .{ 1, -1 }, .{ 0x1234, -0x1234 } });
    recorder.closeFiles();
    const video = try tmp.dir.readFileAlloc(io, "capture.mp4.miyu-video.tmp", allocator, .limited(1024));
    defer allocator.free(video);
    try std.testing.expectEqualSlices(u8, &.{
        255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255,
    }, video);
    const audio = try tmp.dir.readFileAlloc(io, "capture.mp4.miyu-audio.tmp", allocator, .limited(1024));
    defer allocator.free(audio);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 255, 255, 0x34, 0x12, 0xcc, 0xed }, audio);
    try std.testing.expectEqual(@as(u32, 1), recorder.frame_count);
    try std.testing.expectEqual(@as(u16, 2), recorder.width);
    try std.testing.expectEqual(@as(u16, 2), recorder.height);
}

test "movie recorder leaves state clean after failed init and rejected appends" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A directory blocking the audio temp path makes opening it fail. init must
    // close and remove the already-created video temp file, leaving the blocker.
    try tmp.dir.createDir(io, "capture.mp4.miyu-audio.tmp", .default_dir);
    try std.testing.expectError(error.IsDir, MovieRecorder.init(allocator, io, tmp.dir, .mp4, "capture.mp4"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "capture.mp4.miyu-video.tmp", .{}));
    try tmp.dir.deleteDir(io, "capture.mp4.miyu-audio.tmp");

    var recorder = try MovieRecorder.init(allocator, io, tmp.dir, .mp4, "capture.mp4");
    defer recorder.deinit();
    const pixels = [_]u16{0x001f};
    const frame: Frame = .{ .width = 1, .height = 1, .pixels = &pixels };
    // Rejected or closed appends must not lock in dimensions for a frame that
    // was never recorded.
    try std.testing.expectError(error.InvalidFrame, recorder.append(.{ .width = 1, .height = 1, .pixels = &.{} }));
    try std.testing.expectEqual(@as(u16, 0), recorder.width);
    recorder.closeFiles();
    try std.testing.expectError(error.RecorderClosed, recorder.append(frame));
    try std.testing.expectEqual(@as(u16, 0), recorder.width);
    try std.testing.expectEqual(@as(u16, 0), recorder.height);
    try std.testing.expectEqual(@as(u32, 0), recorder.frame_count);
}

test "movie encode rejects empty/mismatched captures and cleans raw files when the encoder is missing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var recorder = try MovieRecorder.init(allocator, io, tmp.dir, .mp4, "capture.mp4");
    defer recorder.deinit();
    try std.testing.expectError(error.NoFrames, recorder.encode("missing-encoder", .{ .mp4 = .{} }));
    const pixels = [_]u16{0x001f};
    try recorder.append(.{ .width = 1, .height = 1, .pixels = &pixels });
    try std.testing.expectError(error.ContainerMismatch, recorder.encode("missing-encoder", .{ .webm = .{} }));
    // Unknown x264 presets are rejected like out-of-range numeric tuning, before
    // the raw streams are closed, so the recorder can still be used or cleaned up.
    try std.testing.expectError(error.InvalidEncodeOptions, recorder.encode("miyu-no-such-encoder", .{ .mp4 = .{ .preset = "turbo" } }));
    try std.testing.expectError(error.InvalidEncodeOptions, recorder.encode("miyu-no-such-encoder", .{ .mp4 = .{ .preset = "" } }));
    _ = try tmp.dir.statFile(io, "capture.mp4.miyu-video.tmp", .{});
    try std.testing.expectError(error.EncoderUnavailable, recorder.encode("miyu-no-such-encoder", .{ .mp4 = .{ .preset = "medium" } }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "capture.mp4.miyu-video.tmp", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "capture.mp4.miyu-audio.tmp", .{}));

    var webm = try MovieRecorder.init(allocator, io, tmp.dir, .webm, "capture.webm");
    defer webm.deinit();
    try webm.append(.{ .width = 1, .height = 1, .pixels = &pixels });
    try std.testing.expectError(error.InvalidEncodeOptions, webm.encode("miyu-no-such-encoder", .{ .webm = .{ .crf = 64 } }));
    try std.testing.expectError(error.EncoderUnavailable, webm.encode("miyu-no-such-encoder", .{ .webm = .{} }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "capture.webm.miyu-video.tmp", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "capture.webm.miyu-audio.tmp", .{}));
}
