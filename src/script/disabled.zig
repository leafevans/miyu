// SPDX-License-Identifier: MPL-2.0
//! Compile-time stub for `-Dlua=false`: keeps the public `Script` type but
//! refuses to create a VM.
const Core = @import("../core.zig").Core;

pub const Script = struct {
    /// Always returns `error.ScriptingDisabled` in a no-Lua build.
    pub fn init(_: *Core) error{ScriptingDisabled}!Script {
        return error.ScriptingDisabled;
    }
    pub fn deinit(_: *Script) void {}
    pub fn lastError(_: *const Script) ?[]const u8 {
        return null;
    }
    pub fn load(_: *Script, _: []const u8, _: []const u8) error{ScriptingDisabled}!void {
        return error.ScriptingDisabled;
    }
    pub fn frame(_: *Script) error{ScriptingDisabled}!void {
        return error.ScriptingDisabled;
    }
};
