// SPDX-License-Identifier: MPL-2.0
//! Shared streaming scanner for GDB RSP `$payload#xx` frames. The stub and TCP
//! pump use one implementation so escape and checksum handling cannot drift.

const std = @import("std");

/// Decodes one ASCII hexadecimal digit, or null for any other byte.
pub fn digit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// One scanned frame: raw payload (escaped bytes preserved), input bytes
/// consumed including the wrapper, and checksum validity.
pub const Frame = struct { payload: []const u8, consumed: usize, valid: bool };

/// Locates one `$payload#xx` frame. Escaped bytes (`}` followed by any byte)
/// cannot terminate a frame; the checksum covers bytes verbatim. A non-hex
/// checksum still forms a complete invalid frame so transports can discard it.
/// Returns null when more bytes are needed.
pub fn scanFrame(bytes: []const u8) ?Frame {
    if (bytes.len < 4 or bytes[0] != '$') return null;
    var i: usize = 1;
    while (i < bytes.len) : (i += 1) {
        const b = bytes[i];
        if (b == '}') {
            if (i + 1 >= bytes.len) return null;
            i += 1;
            continue;
        }
        if (b == '#') break;
    }
    if (i >= bytes.len) return null;
    if (i + 2 >= bytes.len) return null;
    const hi = digit(bytes[i + 1]) orelse return .{ .payload = bytes[1..i], .consumed = i + 3, .valid = false };
    const lo = digit(bytes[i + 2]) orelse return .{ .payload = bytes[1..i], .consumed = i + 3, .valid = false };
    var sum: u8 = 0;
    for (bytes[1..i]) |byte| sum +%= byte;
    return .{ .payload = bytes[1..i], .consumed = i + 3, .valid = sum == ((hi << 4) | lo) };
}

test "frame scanner handles escapes, incomplete input and bad checksums" {
    const frame = "$p0#zz";
    const bad = scanFrame(frame).?;
    try std.testing.expect(!bad.valid and bad.consumed == frame.len);
    try std.testing.expect(scanFrame("$p0#z") == null);
    try std.testing.expect(scanFrame("$}") == null);
    const wrong = scanFrame("$qSupported#00").?;
    try std.testing.expect(!wrong.valid and wrong.consumed == "$qSupported#00".len);
}
