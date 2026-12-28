// SPDX-License-Identifier: MPL-2.0
//! Host side of persistent script storage (`storage.lua`), the only Lua API
//! that touches the host filesystem: JSON bucket files under
//! `<script dir>/miyu-storage/`, script-directory resolution for `require` and
//! storage, and the final flush before the VM closes. Bucket names are
//! validated before any path is built, and a script without a configured
//! directory keeps buckets in memory only.
const std = @import("std");
const ctx = @import("ctx.zig");
const lua = @import("lua_c");

const storage_folder_name = "miyu-storage";
const max_bucket_name_bytes = 64;
/// Upper bound on one bucket file read into memory (64 MiB).
const max_bucket_bytes = 64 * 1024 * 1024;

/// Registers the `__miyu_storage_read` / `__miyu_storage_write` globals used by
/// `storage.lua`. They are plain globals (not on `emu`) and take a validated
/// bucket name.
pub fn install(vm: *lua.lua_State) void {
    const functions = .{
        .{ "__miyu_storage_read", readBucket },
        .{ "__miyu_storage_write", writeBucket },
    };
    inline for (functions) |function| {
        lua.lua_pushcclosure(vm, function[1], 0);
        lua.lua_setglobal(vm, function[0]);
    }
}

/// Flushes every open storage bucket before the VM is torn down (values
/// written with auto-flush disabled still reach disk).
pub fn flushAll(vm: *lua.lua_State) void {
    const top = lua.lua_gettop(vm);
    _ = lua.lua_getglobal(vm, "__miyu_storage_flush_all");
    if (lua.lua_type(vm, -1) == lua.LUA_TFUNCTION) {
        _ = lua.lua_pcallk(vm, 0, 0, 0, 0, null);
    }
    lua.lua_settop(vm, top);
}

/// Resolves a script path to the directory used for `require` and storage.
/// Existing directories are used as-is, existing files use their parent, and
/// for paths that do not exist a `.lua` suffix (or trailing separator) selects
/// file/directory handling.
pub fn resolveScriptDir(path: []const u8) ![]const u8 {
    if (path.len == 0) return error.InvalidScriptPath;
    if (std.Io.Dir.cwd().statFile(storageIo(), path, .{})) |stat| {
        if (stat.kind == .directory) return path;
        return std.fs.path.dirname(path) orelse ".";
    } else |_| {}
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    if (trimmed.len == 0) return path;
    if (trimmed.len != path.len) return trimmed;
    if (std.mem.endsWith(u8, path, ".lua")) return std.fs.path.dirname(path) orelse ".";
    return path;
}

/// Bucket names are 1-64 ASCII letters, digits, `_` or `-`; the extension and
/// directory are added by the host, so names cannot escape `miyu-storage/`.
fn isValidBucketName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_bucket_name_bytes) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// Reads `<script dir>/miyu-storage/<bucket>.json`. Returns nil (one value) when
/// the bucket name is invalid, no script directory is configured, or the file
/// is missing; an I/O error or a file over the size cap returns `nil, errname`
/// so the Lua shim can raise instead of treating it as an empty bucket.
fn readBucket(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const name = ctx.stringArg(vm, 1) orelse {
        lua.lua_pushnil(vm);
        return 1;
    };
    if (!isValidBucketName(name)) {
        lua.lua_pushnil(vm);
        return 1;
    }
    const dir = scriptDirFromRegistry(vm) orelse {
        lua.lua_pushnil(vm);
        return 1;
    };
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = bucketFilePath(dir, name, &path_buffer) orelse {
        lua.lua_pushnil(vm);
        return 1;
    };
    const cwd = std.Io.Dir.cwd();
    const io = storageIo();
    const stat = cwd.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            lua.lua_pushnil(vm);
            return 1;
        },
        else => return pushReadError(vm, @errorName(err)),
    };
    if (stat.kind != .file) return pushReadError(vm, "not a regular file");
    if (stat.size > max_bucket_bytes) return pushReadError(vm, "file too large");
    // The bytes are read into Lua-managed userdata, so a Lua allocation error
    // while pushing the result string cannot leak a host buffer.
    const top = lua.lua_gettop(vm);
    const size: usize = @intCast(stat.size);
    const pointer = lua.lua_newuserdatauv(vm, size, 0) orelse return 0;
    const buffer: []u8 = @as([*]u8, @ptrCast(pointer))[0..size];
    const file = cwd.openFile(io, path, .{}) catch |err| {
        lua.lua_settop(vm, top);
        return pushReadError(vm, @errorName(err));
    };
    defer file.close(io);
    const read = file.readPositionalAll(io, buffer, 0) catch |err| {
        lua.lua_settop(vm, top);
        return pushReadError(vm, @errorName(err));
    };
    _ = ctx.pushString(vm, buffer[0..read]);
    return 1;
}

/// Pushes `nil, message` for a failed bucket read and returns two results.
fn pushReadError(vm: *lua.lua_State, message: []const u8) c_int {
    lua.lua_pushnil(vm);
    _ = lua.lua_pushlstring(vm, message.ptr, message.len);
    return 2;
}

/// Writes `<script dir>/miyu-storage/<bucket>.json`. Returns true on success,
/// nil when no script directory is configured (memory-only), and false plus an
/// error name on I/O failure.
fn writeBucket(vm_opt: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_opt.?;
    const name = ctx.stringArg(vm, 1) orelse return pushWriteError(vm, "missing bucket name");
    if (!isValidBucketName(name)) return pushWriteError(vm, "invalid bucket name");
    const content = ctx.stringArg(vm, 2) orelse return pushWriteError(vm, "missing content");
    const dir = scriptDirFromRegistry(vm) orelse {
        lua.lua_pushnil(vm);
        return 1;
    };
    var folder_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const folder = std.fmt.bufPrint(&folder_buffer, "{s}/{s}", .{ dir, storage_folder_name }) catch
        return pushWriteError(vm, "path too long");
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(storageIo(), folder) catch |err| return pushWriteError(vm, @errorName(err));
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}.json", .{ folder, name }) catch
        return pushWriteError(vm, "path too long");
    // Replace the bucket through a synced temp file + rename, so a crash or
    // full disk mid-write leaves the previous JSON image intact.
    const io = storageIo();
    var tmp = cwd.createFileAtomic(io, path, .{ .replace = true }) catch |err| return pushWriteError(vm, @errorName(err));
    defer tmp.deinit(io);
    tmp.file.writeStreamingAll(io, content) catch |err| return pushWriteError(vm, @errorName(err));
    tmp.file.sync(io) catch |err| return pushWriteError(vm, @errorName(err));
    tmp.replace(io) catch |err| return pushWriteError(vm, @errorName(err));
    lua.lua_pushboolean(vm, 1);
    return 1;
}

/// Returns the configured script directory from the Lua registry, with
/// trailing path separators removed.
fn scriptDirFromRegistry(vm: *lua.lua_State) ?[]const u8 {
    _ = lua.lua_getfield(vm, lua.LUA_REGISTRYINDEX, ctx.script_dir_registry_key);
    defer lua.lua_settop(vm, -2);
    if (lua.lua_type(vm, -1) != lua.LUA_TSTRING) return null;
    var dir = ctx.stringArg(vm, -1) orelse return null;
    while (dir.len > 1 and (dir[dir.len - 1] == '/' or dir[dir.len - 1] == '\\')) {
        dir = dir[0 .. dir.len - 1];
    }
    return dir;
}

/// Formats the bucket path into caller-provided storage; null when it does not
/// fit.
fn bucketFilePath(dir: []const u8, bucket: []const u8, out: []u8) ?[]const u8 {
    return std.fmt.bufPrint(out, "{s}/{s}/{s}.json", .{
        dir,
        storage_folder_name,
        bucket,
    }) catch null;
}

/// Blocking file I/O for storage. The scripting API has no Io parameter, so it
/// uses the standard library's global single-threaded implementation
/// (synchronous reads/writes only, safe alongside the CLI's own Io instance).
fn storageIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Pushes `false, message` for a failed write and returns two Lua results.
fn pushWriteError(vm: *lua.lua_State, message: []const u8) c_int {
    lua.lua_pushboolean(vm, 0);
    _ = lua.lua_pushlstring(vm, message.ptr, message.len);
    return 2;
}
