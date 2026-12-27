// SPDX-License-Identifier: MPL-2.0
//! Compile-time stub for `-Dlua=false`: keeps the public `Script` type but
//! refuses to create a VM.
const Core = @import("../core.zig").Core;

pub const Script = struct {
    /// Callback payload value (stub mirror of the Lua-enabled type).
    pub const ScriptArg = union(enum) {
        boolean: bool,
        integer: i64,
        text: []const u8,
    };

    /// Always returns `error.ScriptingDisabled` in a no-Lua build.
    pub fn init(_: *Core) error{ScriptingDisabled}!Script {
        return error.ScriptingDisabled;
    }

    pub fn initWithScriptPath(_: *Core, _: []const u8) error{ScriptingDisabled}!Script {
        return error.ScriptingDisabled;
    }

    pub fn deinit(_: *Script) void {}

    pub fn setScriptPath(_: *Script, _: []const u8) error{ScriptingDisabled}!void {
        return error.ScriptingDisabled;
    }

    pub fn scriptDir(_: *const Script) ?[]const u8 {
        return null;
    }

    pub fn lastError(_: *const Script) ?[]const u8 {
        return null;
    }

    pub fn load(_: *Script, _: []const u8, _: []const u8) error{ScriptingDisabled}!void {
        return error.ScriptingDisabled;
    }

    pub fn frame(_: *Script) error{ScriptingDisabled}!void {
        return error.ScriptingDisabled;
    }

    pub fn reset(_: *Script, _: i64) error{ScriptingDisabled}!void {
        return error.ScriptingDisabled;
    }

    pub fn dispatch(_: *Script, _: []const u8) error{ScriptingDisabled}!void {
        return error.ScriptingDisabled;
    }

    pub fn dispatchArgs(_: *Script, _: []const u8, _: []const ScriptArg) error{ScriptingDisabled}!void {
        return error.ScriptingDisabled;
    }
};
