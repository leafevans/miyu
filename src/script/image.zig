// SPDX-License-Identifier: MPL-2.0
//! Lua image userdata: a thin RGBA8 wrapper over the host PNG codec and the
//! current frame. Scripts get `image.new`, `image.fromRgba`, `image.fromRgb24`
//! and `image.fromPng` constructors, pixel access (`getPixel`/`setPixel`/
//! `fill`), `copy`/`crop`, raw RGBA8/RGB24 access (`toRgba`/`toRgb24`) and PNG
//! encode/save (`toPng`/`savePng`); `emu:screenshot()` snapshots the displayed
//! frame. Image pixels are host-owned (c_allocator) and released by Lua `__gc`;
//! transient buffers handed to Lua as strings are staged in Lua-managed
//! userdata so a Lua allocation error cannot leak host memory.
const std = @import("std");
const png = @import("../format/png.zig");
const ctx = @import("api/ctx.zig");
const lua = @import("lua_c");

const c_alloc = std.heap.c_allocator;
const metatable_name = "miyu.image";
const methods_registry = "miyu.image.methods";
const owned_bytes_metatable = "miyu.owned_bytes";

const ImageData = struct {
    width: u32,
    height: u32,
    pixels: []u8,
};

/// Lua userdata holder that owns a c_allocator buffer until `__gc` runs. Used
/// for encoded PNG bytes: a Lua error while pushing the result string must not
/// leak the host allocation.
const OwnedBytes = struct { ptr: ?[*]u8 = null, len: usize = 0 };

fn raise(vm: *lua.lua_State, message: []const u8) c_int {
    _ = lua.lua_pushlstring(vm, message.ptr, message.len);
    return lua.lua_error(vm);
}

fn raiseErr(vm: *lua.lua_State, what: []const u8, err: anyerror) c_int {
    var buffer: [160]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "{s}: {s}", .{ what, @errorName(err) }) catch what;
    return raise(vm, message);
}

fn checkImage(vm: *lua.lua_State, index: c_int) *ImageData {
    const pointer = lua.luaL_checkudata(vm, index, metatable_name) orelse {
        _ = raise(vm, "image: expected image userdata");
        unreachable;
    };
    return @ptrCast(@alignCast(pointer));
}

fn pushImage(vm: *lua.lua_State, width: u32, height: u32, pixels: []u8) c_int {
    const pointer = lua.lua_newuserdatauv(vm, @sizeOf(ImageData), 0) orelse {
        c_alloc.free(pixels);
        return raise(vm, "out of memory");
    };
    const data: *ImageData = @ptrCast(@alignCast(pointer));
    data.* = .{ .width = width, .height = height, .pixels = pixels };
    _ = lua.lua_getfield(vm, lua.LUA_REGISTRYINDEX, metatable_name);
    _ = lua.lua_setmetatable(vm, -2);
    return 1;
}

fn argsSize(vm: *lua.lua_State, width_arg: c_int, height_arg: c_int) ?struct { width: u32, height: u32, count: usize } {
    const w = lua.luaL_checkinteger(vm, width_arg);
    const h = lua.luaL_checkinteger(vm, height_arg);
    const limit: i64 = @intCast(png.max_pixels);
    if (w <= 0 or h <= 0 or w > limit or h > limit) return null;
    // Both factors are below max_pixels, so the product cannot overflow u64.
    const count: u64 = @as(u64, @intCast(w)) * @as(u64, @intCast(h));
    if (count > png.max_pixels) return null;
    return .{ .width = @intCast(w), .height = @intCast(h), .count = @intCast(count) };
}

fn colorArg(vm: *lua.lua_State, arg: c_int, default: i64) ?u8 {
    const value = lua.luaL_optinteger(vm, arg, default);
    if (value < 0 or value > 255) return null;
    return @intCast(value);
}

fn luaNew(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const size = argsSize(vm, 1, 2) orelse return raise(vm, "image: invalid dimensions");
    const r = colorArg(vm, 3, 0) orelse return raise(vm, "image: color out of range");
    const g = colorArg(vm, 4, 0) orelse return raise(vm, "image: color out of range");
    const b = colorArg(vm, 5, 0) orelse return raise(vm, "image: color out of range");
    const a = colorArg(vm, 6, 255) orelse return raise(vm, "image: color out of range");
    const pixels = c_alloc.alloc(u8, size.count * 4) catch return raise(vm, "out of memory");
    var i: usize = 0;
    while (i < size.count) : (i += 1) pixels[i * 4 ..][0..4].* = .{ r, g, b, a };
    return pushImage(vm, size.width, size.height, pixels);
}

fn luaFromRgba(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const size = argsSize(vm, 1, 2) orelse return raise(vm, "image: invalid dimensions");
    var length: usize = 0;
    const ptr = lua.luaL_checklstring(vm, 3, &length) orelse return raise(vm, "image: missing RGBA data");
    if (length != size.count * 4) return raise(vm, "image: RGBA data has wrong length");
    const pixels = c_alloc.alloc(u8, length) catch return raise(vm, "out of memory");
    @memcpy(pixels, ptr[0..length]);
    return pushImage(vm, size.width, size.height, pixels);
}

fn luaFromRgb24(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const size = argsSize(vm, 1, 2) orelse return raise(vm, "image: invalid dimensions");
    var length: usize = 0;
    const ptr = lua.luaL_checklstring(vm, 3, &length) orelse return raise(vm, "image: missing RGB data");
    if (length != size.count * 3) return raise(vm, "image: RGB data has wrong length");
    const pixels = c_alloc.alloc(u8, size.count * 4) catch return raise(vm, "out of memory");
    for (0..size.count) |i| {
        pixels[i * 4 ..][0..4].* = .{ ptr[i * 3], ptr[i * 3 + 1], ptr[i * 3 + 2], 255 };
    }
    return pushImage(vm, size.width, size.height, pixels);
}

fn luaFromPng(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    var length: usize = 0;
    const ptr = lua.luaL_checklstring(vm, 1, &length) orelse return raise(vm, "image.fromPng: missing PNG data");
    const decoded = png.decode(c_alloc, ptr[0..length]) catch |err| return raiseErr(vm, "image.fromPng", err);
    return pushImage(vm, decoded.width, decoded.height, decoded.pixels);
}

/// `emu:screenshot()` callback: snapshots the displayed frame into a new image
/// userdata.
pub fn luaScreenshot(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const frame = ctx.coreFrom(vm).frame();
    const count: usize = @as(usize, frame.width) * frame.height;
    const pixels = c_alloc.alloc(u8, count * 4) catch return raise(vm, "out of memory");
    for (frame.pixels, 0..) |pixel, i| {
        pixels[i * 4] = @intCast((((pixel >> 0) & 31) << 3) | (((pixel >> 0) & 31) >> 2));
        pixels[i * 4 + 1] = @intCast((((pixel >> 5) & 31) << 3) | (((pixel >> 5) & 31) >> 2));
        pixels[i * 4 + 2] = @intCast((((pixel >> 10) & 31) << 3) | (((pixel >> 10) & 31) >> 2));
        pixels[i * 4 + 3] = 255;
    }
    return pushImage(vm, frame.width, frame.height, pixels);
}

fn luaGc(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const pointer = lua.lua_touserdata(vm, 1) orelse return 0;
    const data: *ImageData = @ptrCast(@alignCast(pointer));
    if (data.pixels.len != 0) c_alloc.free(data.pixels);
    data.pixels = @constCast(&[_]u8{});
    return 0;
}

fn ownedBytesGc(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const pointer = lua.lua_touserdata(vm, 1) orelse return 0;
    const data: *OwnedBytes = @ptrCast(@alignCast(pointer));
    if (data.ptr) |bytes| c_alloc.free(bytes[0..data.len]);
    data.* = .{};
    return 0;
}

fn luaIndex(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const data = checkImage(vm, 1);
    var length: usize = 0;
    const ptr = lua.lua_tolstring(vm, 2, &length) orelse {
        lua.lua_pushnil(vm);
        return 1;
    };
    const key = ptr[0..length];
    if (std.mem.eql(u8, key, "width")) {
        lua.lua_pushinteger(vm, data.width);
        return 1;
    }
    if (std.mem.eql(u8, key, "height")) {
        lua.lua_pushinteger(vm, data.height);
        return 1;
    }
    _ = lua.lua_getfield(vm, lua.LUA_REGISTRYINDEX, methods_registry);
    _ = lua.lua_pushlstring(vm, ptr, length);
    _ = lua.lua_gettable(vm, -2);
    lua.lua_rotate(vm, -2, -1);
    lua.lua_settop(vm, -2);
    return 1;
}

fn pixelIndex(vm: *lua.lua_State, data: *const ImageData, x_arg: c_int, y_arg: c_int) ?usize {
    const x = lua.luaL_checkinteger(vm, x_arg);
    const y = lua.luaL_checkinteger(vm, y_arg);
    if (x < 0 or y < 0 or x >= @as(i64, data.width) or y >= @as(i64, data.height)) return null;
    return (@as(usize, @intCast(y)) * data.width + @as(usize, @intCast(x))) * 4;
}

fn luaGetPixel(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const data = checkImage(vm, 1);
    const index = pixelIndex(vm, data, 2, 3) orelse return raise(vm, "image: pixel out of bounds");
    lua.lua_pushinteger(vm, data.pixels[index]);
    lua.lua_pushinteger(vm, data.pixels[index + 1]);
    lua.lua_pushinteger(vm, data.pixels[index + 2]);
    lua.lua_pushinteger(vm, data.pixels[index + 3]);
    return 4;
}

fn luaSetPixel(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const data = checkImage(vm, 1);
    const index = pixelIndex(vm, data, 2, 3) orelse return raise(vm, "image: pixel out of bounds");
    const r = colorArg(vm, 4, 0) orelse return raise(vm, "image: color out of range");
    const g = colorArg(vm, 5, 0) orelse return raise(vm, "image: color out of range");
    const b = colorArg(vm, 6, 0) orelse return raise(vm, "image: color out of range");
    const a = colorArg(vm, 7, 255) orelse return raise(vm, "image: color out of range");
    data.pixels[index..][0..4].* = .{ r, g, b, a };
    return 0;
}

fn luaFill(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const data = checkImage(vm, 1);
    const r = colorArg(vm, 2, 0) orelse return raise(vm, "image: color out of range");
    const g = colorArg(vm, 3, 0) orelse return raise(vm, "image: color out of range");
    const b = colorArg(vm, 4, 0) orelse return raise(vm, "image: color out of range");
    const a = colorArg(vm, 5, 255) orelse return raise(vm, "image: color out of range");
    var i: usize = 0;
    while (i < data.pixels.len) : (i += 4) data.pixels[i..][0..4].* = .{ r, g, b, a };
    return 0;
}

fn luaToRgba(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const data = checkImage(vm, 1);
    _ = lua.lua_pushlstring(vm, data.pixels.ptr, data.pixels.len);
    return 1;
}

fn luaToRgb24(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const data = checkImage(vm, 1);
    const count = data.pixels.len / 4;
    const pointer = lua.lua_newuserdatauv(vm, count * 3, 0) orelse return raise(vm, "out of memory");
    const rgb: []u8 = @as([*]u8, @ptrCast(pointer))[0 .. count * 3];
    for (0..count) |i| {
        rgb[i * 3] = data.pixels[i * 4];
        rgb[i * 3 + 1] = data.pixels[i * 4 + 1];
        rgb[i * 3 + 2] = data.pixels[i * 4 + 2];
    }
    _ = lua.lua_pushlstring(vm, rgb.ptr, rgb.len);
    return 1;
}

fn luaToPng(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const data = checkImage(vm, 1);
    // Create the owning holder before encoding so an allocation error while
    // creating userdata cannot leak the encoded buffer; the holder's __gc frees
    // the buffer if pushing the result string raises a Lua memory error.
    const pointer = lua.lua_newuserdatauv(vm, @sizeOf(OwnedBytes), 0) orelse return raise(vm, "out of memory");
    const owned: *OwnedBytes = @ptrCast(@alignCast(pointer));
    owned.* = .{};
    _ = lua.lua_getfield(vm, lua.LUA_REGISTRYINDEX, owned_bytes_metatable);
    _ = lua.lua_setmetatable(vm, -2);
    const bytes = png.encode(c_alloc, data.pixels, data.width, data.height, .rgba) catch |err| return raiseErr(vm, "image: PNG encode", err);
    owned.ptr = bytes.ptr;
    owned.len = bytes.len;
    _ = lua.lua_pushlstring(vm, bytes.ptr, bytes.len);
    return 1;
}

fn luaSavePng(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const data = checkImage(vm, 1);
    var length: usize = 0;
    const ptr = lua.luaL_checklstring(vm, 2, &length) orelse return raise(vm, "image: missing path");
    const bytes = png.encode(c_alloc, data.pixels, data.width, data.height, .rgba) catch |err| return raiseErr(vm, "image: PNG encode", err);
    // Write through a synced temp file and rename it over the target, so a
    // failed or interrupted save never replaces an existing PNG with a
    // truncated one. Errors are captured first so the cleanup defers run
    // before Lua raises (lua_error longjmps past Zig defers).
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = ptr[0..length];
    const write_result: anyerror!void = blk: {
        var tmp = std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true }) catch |err| break :blk err;
        defer tmp.deinit(io);
        tmp.file.writeStreamingAll(io, bytes) catch |err| break :blk err;
        tmp.file.sync(io) catch |err| break :blk err;
        tmp.replace(io) catch |err| break :blk err;
        break :blk {};
    };
    c_alloc.free(bytes);
    write_result catch |err| return raiseErr(vm, "image: write", err);
    lua.lua_pushboolean(vm, 1);
    return 1;
}

fn luaCopy(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const data = checkImage(vm, 1);
    const pixels = c_alloc.alloc(u8, data.pixels.len) catch return raise(vm, "out of memory");
    @memcpy(pixels, data.pixels);
    return pushImage(vm, data.width, data.height, pixels);
}

fn luaCrop(vm_state: ?*lua.lua_State) callconv(.c) c_int {
    const vm = vm_state.?;
    const data = checkImage(vm, 1);
    const x = lua.luaL_checkinteger(vm, 2);
    const y = lua.luaL_checkinteger(vm, 3);
    const w = lua.luaL_checkinteger(vm, 4);
    const h = lua.luaL_checkinteger(vm, 5);
    if (x < 0 or y < 0 or w <= 0 or h <= 0) return raise(vm, "image: invalid crop rectangle");
    // Compare against the image bounds before adding so huge Lua integers
    // cannot overflow the rectangle check.
    if (w > @as(i64, data.width) or h > @as(i64, data.height) or
        x > @as(i64, data.width) - w or y > @as(i64, data.height) - h)
        return raise(vm, "image: crop out of bounds");
    const out_w: usize = @intCast(w);
    const out_h: usize = @intCast(h);
    const count = std.math.mul(usize, out_w, out_h) catch return raise(vm, "image: crop too large");
    if (count > png.max_pixels) return raise(vm, "image: crop too large");
    const pixels = c_alloc.alloc(u8, count * 4) catch return raise(vm, "out of memory");
    for (0..out_h) |row| {
        const src = (@as(usize, @intCast(y + @as(i64, @intCast(row)))) * data.width + @as(usize, @intCast(x))) * 4;
        @memcpy(pixels[row * out_w * 4 ..][0 .. out_w * 4], data.pixels[src..][0 .. out_w * 4]);
    }
    return pushImage(vm, @intCast(w), @intCast(h), pixels);
}

/// Registers the global `image` constructors and the `miyu.image` metatable.
pub fn register(vm: *lua.lua_State) void {
    _ = lua.luaL_newmetatable(vm, metatable_name);
    lua.lua_pushcclosure(vm, luaGc, 0);
    lua.lua_setfield(vm, -2, "__gc");
    lua.lua_pushcclosure(vm, luaIndex, 0);
    lua.lua_setfield(vm, -2, "__index");
    lua.lua_settop(vm, -2);
    _ = lua.luaL_newmetatable(vm, owned_bytes_metatable);
    lua.lua_pushcclosure(vm, ownedBytesGc, 0);
    lua.lua_setfield(vm, -2, "__gc");
    lua.lua_settop(vm, -2);
    lua.lua_createtable(vm, 0, 10);
    const methods = .{
        .{ "getPixel", luaGetPixel }, .{ "setPixel", luaSetPixel }, .{ "fill", luaFill },
        .{ "toRgba", luaToRgba },     .{ "toRgb24", luaToRgb24 },   .{ "toPng", luaToPng },
        .{ "savePng", luaSavePng },   .{ "copy", luaCopy },         .{ "crop", luaCrop },
    };
    inline for (methods) |entry| {
        lua.lua_pushcclosure(vm, entry[1], 0);
        lua.lua_setfield(vm, -2, entry[0]);
    }
    lua.lua_setfield(vm, lua.LUA_REGISTRYINDEX, methods_registry);
    lua.lua_createtable(vm, 0, 5);
    const constructors = .{
        .{ "new", luaNew }, .{ "fromRgba", luaFromRgba }, .{ "fromRgb24", luaFromRgb24 }, .{ "fromPng", luaFromPng },
    };
    inline for (constructors) |entry| {
        lua.lua_pushcclosure(vm, entry[1], 0);
        lua.lua_setfield(vm, -2, entry[0]);
    }
    lua.lua_setglobal(vm, "image");
}
