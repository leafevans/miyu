// SPDX-License-Identifier: MPL-2.0
//! Behaviour tests for the Lua scripting host: `emu` memory/register/timing
//! APIs, memory domains, callbacks-manager dispatch, buffered state and
//! battery flags, reset semantics, storage buckets, sibling `require` and the
//! image userdata API. `host.zig` imports this file from its test block so
//! `zig build test` discovers the tests with the `miyu` module.
const std = @import("std");
const Core = @import("../core.zig").Core;
const Script = @import("host.zig").Script;

const testing = std.testing;

/// Runs a test chunk and prints the captured Lua error on failure so assertion
/// failures identify the offending chunk and line.
fn expectLua(script: *Script, source: []const u8, name: []const u8) !void {
    script.load(source, name) catch |err| {
        std.debug.print("Lua chunk '{s}' failed: {s}\n", .{ name, script.lastError() orelse @errorName(err) });
        return err;
    };
}

test "Lua script reads and writes emulator memory and runs a frame callback" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    core.gb.bus.write(0xc000, 0x34);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local v = emu.read8(0xc000)\n" ++
            "emu.write8(0xc010, v + 1)\n" ++
            "emu.write16(0xc012, 0x1234)\n" ++
            "function on_frame() emu.write8(0xc020, emu.read8(0xc020) + 1) end\n" ++
            "emu.write8(0xc020, 5)\n",
        "test_chunk",
    );
    try testing.expectEqual(@as(u8, 0x35), core.gb.bus.read(0xc010));
    try testing.expectEqual(@as(u8, 0x34), core.gb.bus.read(0xc012));
    try testing.expectEqual(@as(u8, 0x12), core.gb.bus.read(0xc013));
    try testing.expectEqual(@as(u8, 5), core.gb.bus.read(0xc020));
    try script.frame();
    try testing.expectEqual(@as(u8, 6), core.gb.bus.read(0xc020));
    try script.frame();
    try testing.expectEqual(@as(u8, 7), core.gb.bus.read(0xc020));
}

test "Lua image API constructs, edits, crops, encodes, saves and screenshots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    var slash_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (dir, 0..) |c, i| slash_buf[i] = if (c == '\\') '/' else c;
    const lua_dir = slash_buf[0..dir.len];
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    const source = try std.fmt.allocPrint(allocator,
        \\local img = image.new(3, 2, 10, 20, 30, 40)
        \\assert(img.width == 3 and img.height == 2)
        \\local r, g, b, a = img:getPixel(1, 1)
        \\assert(r == 10 and g == 20 and b == 30 and a == 40)
        \\img:setPixel(1, 1, 200, 150, 100)
        \\r, g, b, a = img:getPixel(1, 1)
        \\assert(r == 200 and g == 150 and b == 100 and a == 255)
        \\local rgba = img:toRgba()
        \\assert(#rgba == 24 and string.byte(rgba, 1) == 10 and string.byte(rgba, 17) == 200 and string.byte(rgba, 20) == 255)
        \\local rgb = img:toRgb24()
        \\assert(#rgb == 18 and string.byte(rgb, 13) == 200)
        \\local copy = img:copy()
        \\copy:setPixel(0, 0, 1, 2, 3, 4)
        \\assert(select(1, img:getPixel(0, 0)) == 10 and select(1, copy:getPixel(0, 0)) == 1)
        \\local crop = img:crop(1, 0, 2, 2)
        \\assert(crop.width == 2 and crop.height == 2)
        \\r, g, b, a = crop:getPixel(0, 1)
        \\assert(r == 200 and g == 150 and b == 100 and a == 255)
        \\local png = img:toPng()
        \\local back = image.fromPng(png)
        \\assert(back.width == 3 and back.height == 2)
        \\r, g, b, a = back:getPixel(1, 1)
        \\assert(r == 200 and g == 150 and b == 100 and a == 255)
        \\local raw = image.fromRgba(1, 1, string.char(9, 8, 7, 6))
        \\r, g, b, a = raw:getPixel(0, 0)
        \\assert(r == 9 and g == 8 and b == 7 and a == 6)
        \\local rgb_img = image.fromRgb24(1, 1, string.char(4, 5, 6))
        \\rgb_img:fill(33, 44, 55)
        \\r, g, b, a = rgb_img:getPixel(0, 0)
        \\assert(r == 33 and g == 44 and b == 55 and a == 255)
        \\assert(img:savePng('{s}/image.png'))
        \\local shot = emu:screenshot()
        \\assert(shot.width == 240 and shot.height == 160 and #shot:toPng() > 100)
        \\assert(not pcall(function() img:getPixel(3, 0) end))
        \\assert(not pcall(function() img:crop(2, 1, 2, 1) end))
        \\assert(not pcall(image.fromPng, 'not png'))
        \\assert(not pcall(image.new, 0, 4))
        \\assert(not pcall(image.new, math.maxinteger, 2))
        \\assert(not pcall(image.new, 2, math.maxinteger))
        \\assert(not pcall(function() img:crop(math.maxinteger, 0, 1, 1) end))
        \\assert(not pcall(function() img:crop(0, 0, math.maxinteger, 1) end))
        \\assert(not pcall(function() img:setPixel(0, 0, 300, 0, 0) end))
        \\assert(not pcall(function() image.fromRgba(1, 1, 'bad') end))
    , .{lua_dir});
    defer allocator.free(source);
    try expectLua(&script, source, "image_test");
    const image_path = try std.fs.path.join(allocator, &.{ dir, "image.png" });
    defer allocator.free(image_path);
    const saved = try std.Io.Dir.cwd().readFileAlloc(io, image_path, allocator, .limited(1024 * 1024));
    defer allocator.free(saved);
    var decoded = try @import("../format/png.zig").decode(allocator, saved);
    defer decoded.deinit();
    try testing.expectEqual(@as(u32, 3), decoded.width);
    try testing.expectEqual(@as(u32, 2), decoded.height);
    try testing.expectEqualSlices(u8, &.{
        10, 20, 30, 40, 10,  20,  30,  40,  10, 20, 30, 40,
        10, 20, 30, 40, 200, 150, 100, 255, 10, 20, 30, 40,
    }, decoded.pixels);
}

test "Lua script errors keep a message and a later load recovers" {
    const rom = [_]u8{ 0, 0, 0, 0 };
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try testing.expectError(error.LuaError, script.load("error(\"boom\")", "bad"));
    try testing.expect(std.mem.indexOf(u8, script.lastError().?, "boom") != null);
    try script.load("emu.write8(0x02000000, 0x5a)", "ok");
    try testing.expectEqual(@as(u8, 0x5a), core.gba.bus.read8(0x02000000));
    try testing.expect(script.lastError() == null);
}

test "Lua emu methods support colon syntax, ranges and frame stepping" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    core.gb.bus.write(0xc000, 0x34);
    core.gb.bus.write(0xc001, 0x12);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local v = emu:read16(0xc000)\n" ++
            "emu:write16(0xc002, v)\n" ++
            "local r = emu:readRange(0xc000, 4)\n" ++
            "emu:write8(0xc004, string.byte(r, 1))\n" ++
            "emu:write8(0xc005, string.byte(r, 4))\n" ++
            "emu:setKeys(0x10)\n",
        "colon_chunk",
    );
    try testing.expectEqual(@as(u8, 0x34), core.gb.bus.read(0xc002));
    try testing.expectEqual(@as(u8, 0x12), core.gb.bus.read(0xc003));
    try testing.expectEqual(@as(u8, 0x34), core.gb.bus.read(0xc004));
    try testing.expectEqual(@as(u8, 0x12), core.gb.bus.read(0xc005));
    const before_frame = core.gb.cycles;
    try script.load("emu:runFrame()", "frame_chunk");
    try testing.expect(core.gb.cycles > before_frame);
    const before_step = core.gb.cycles;
    try script.load("emu:step()", "step_chunk");
    try testing.expect(core.gb.cycles > before_step);
}

test "Lua memory domains expose GBA raw ranges and metadata" {
    var rom: [0x200]u8 = @splat(0);
    rom[0] = 0x42;
    var core = try Core.init(.gba, &rom);
    core.gba.bus.ewram[0x123] = 0xab;
    core.gba.bus.ewram[0x124] = 0xcd;
    core.gba.bus.iwram[0x7fff] = 0xcd;
    core.gba.bus.palette[2] = 0x12;
    core.gba.bus.vram[0x10] = 0x56;
    core.gba.bus.oam[0] = 0x78;
    core.gba.bus.save.kind = .sram;
    core.gba.bus.save.data[0] = 0x99;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu.memory.wram:name() == 'EWRAM')\n" ++
            "assert(emu.memory.wram:base() == 0x02000000)\n" ++
            "assert(emu.memory.wram:bound() == 0x02040000)\n" ++
            "assert(emu.memory.wram:size() == 0x40000)\n" ++
            "assert(emu.memory.wram:read8(0x123) == 0xab)\n" ++
            "assert(emu.memory.wram:read16(0x123) == 0xcdab)\n" ++
            "emu.memory.wram:write16(0x200, 0x1234)\n" ++
            "assert(emu.memory.wram:read16(0x200) == 0x1234)\n" ++
            "assert(emu.memory.iwram:read8(0x7fff) == 0xcd)\n" ++
            "assert(emu.memory.vram:read8(0x10) == 0x56)\n" ++
            "assert(emu.memory.palette:read8(2) == 0x12)\n" ++
            "assert(emu.memory.oam:read8(0) == 0x78)\n" ++
            "assert(emu.memory.cart0:read8(0) == 0x42)\n" ++
            "assert(emu.memory.cart0:size() == 0x200)\n" ++
            "assert(emu.memory.sram:read8(0) == 0x99)\n" ++
            "assert(emu.memory.sram:base() == 0x0e000000)\n" ++
            "emu.memory.sram:write8(1, 0x5a)\n" ++
            "assert(emu.memory.sram:readRange(0, 2) == string.char(0x99, 0x5a))\n" ++
            "assert(emu.memory.flash == nil and emu.memory.eeprom == nil)\n",
        "gba_domains",
    );
    try testing.expectEqual(@as(u8, 0x34), core.gba.bus.ewram[0x200]);
    try testing.expectEqual(@as(u8, 0x12), core.gba.bus.ewram[0x201]);
    try testing.expectEqual(@as(u8, 0x5a), core.gba.bus.save.data[1]);
}

test "Lua memory domains expose GB banks, RAM and metadata" {
    var rom: [0x3000]u8 = @splat(0);
    rom[0] = 0x42;
    rom[0x2000] = 0x34;
    var core = try Core.init(.gb, &rom);
    core.gb.bus.video.vram[0][0x12] = 0x34;
    core.gb.bus.wram[0x100] = 0x56;
    core.gb.bus.sram[0] = 0x78;
    core.gb.bus.ram_size = 0x8000;
    core.gb.bus.video.oam[0] = 0x9a;
    core.gb.bus.io[0x10] = 0xbc;
    core.gb.bus.io[0x80] = 0xde;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu.memory.cart0:read8(0) == 0x42)\n" ++
            "assert(emu.memory.cart0:size() == 0x800000)\n" ++
            "assert(emu.memory.vram:size() == 0x2000)\n" ++
            "assert(emu.memory.vram:read8(0x12) == 0x34)\n" ++
            "assert(emu.memory.wram:size() == 0x2000)\n" ++
            "assert(emu.memory.wram:read8(0x100) == 0x56)\n" ++
            "assert(emu.memory.sram:read8(0) == 0x78)\n" ++
            "assert(emu.memory.oam:read8(0) == 0x9a)\n" ++
            "assert(emu.memory.io:read8(0x10) == 0xbc)\n" ++
            "assert(emu.memory.hram:read8(0) == 0xde)\n" ++
            "assert(emu.memory.hram:base() == 0xff80 and emu.memory.hram:size() == 0x7f)\n" ++
            "emu.memory.wram:write8(0x101, 0x11)\n" ++
            "emu.memory.sram:write8(1, 0x22)\n" ++
            "assert(emu.memory.wram:read16(0x100) == 0x1156)\n" ++
            "assert(emu.memory.cart0:read8(0x2000) == 0x34)\n",
        "gb_domains",
    );
    try testing.expectEqual(@as(u8, 0x11), core.gb.bus.wram[0x101]);
    try testing.expectEqual(@as(u8, 0x22), core.gb.bus.sram[1]);
}

test "Lua emu metadata and key APIs for GBA" {
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0xa0..0xac], "MIYU TEST\x00\x00\x00");
    @memcpy(rom[0xac..0xb0], "YMUE");
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu:platform() == 0)\n" ++
            "assert(emu:frameCycles() == 280896)\n" ++
            "assert(emu:frequency() == 16777216)\n" ++
            "assert(emu:romSize() == 0x200)\n" ++
            "assert(emu:getGameTitle() == 'MIYU TEST')\n" ++
            "assert(emu:getGameCode() == 'YMUE')\n" ++
            "assert(emu:frameCounter() == 0)\n" ++
            "assert(emu:getKeys() == 0)\n" ++
            "emu:addKeys(0x101); assert(emu:getKeys() == 0x101)\n" ++
            "assert(emu:getKey(0) == 1 and emu:getKey(8) == 1 and emu:getKey(1) == 0)\n" ++
            "emu:clearKey(0); assert(emu:getKeys() == 0x100)\n" ++
            "emu:addKey(1); assert(emu:getKeys() == 0x102)\n" ++
            "emu:clearKeys(0x100); assert(emu:getKeys() == 0x2)\n" ++
            "emu:setKeys(0x3ff); assert(emu:getKeys() == 0x3ff)\n" ++
            "emu:busWrite8(0x02000000, 0x5a); assert(emu:busRead8(0x02000000) == 0x5a)\n" ++
            "emu:runFrame(); assert(emu:frameCounter() == 1)\n",
        "gba_metadata",
    );
    try testing.expectEqual(@as(u8, 0x5a), core.gba.bus.ewram[0]);
    try testing.expectEqual(@as(u16, 0x3ff), core.keys());
}

test "Lua emu metadata and game info for GB" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0x134..0x13f], "POKEMON\x00\x00\x00\x00");
    @memcpy(rom[0x13f..0x143], "MIYU");
    rom[0x14b] = 0x33;
    var core = try Core.init(.gb, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu:platform() == 1)\n" ++
            "assert(emu:frameCycles() == 70224)\n" ++
            "assert(emu:frequency() == 4194304)\n" ++
            "assert(emu:romSize() == 0x150)\n" ++
            "assert(emu:getGameTitle() == 'POKEMON')\n" ++
            "assert(emu:getGameCode() == 'MIYU')\n" ++
            "emu:addKey(0); assert(emu:getKeys() == 1 and emu:getKey(0) == 1)\n" ++
            "emu:clearKey(0); assert(emu:getKeys() == 0 and emu:getKey(0) == 0)\n",
        "gb_metadata",
    );
}

test "Lua callbacks manager supports add, oneshot, remove and frame dispatch" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local n = 0\n" ++
            "callbacks:add('frame', function() n = n + 1; emu:write8(0xc000, n) end)\n" ++
            "callbacks:oneshot('frame', function() emu:write8(0xc001, emu:read8(0xc001) + 1) end)\n" ++
            "local gone = callbacks:add('frame', function() emu:write8(0xc002, 1) end)\n" ++
            "callbacks:remove(gone)\n" ++
            "callbacks:add('reset', function() emu:write8(0xc003, 9) end)\n",
        "callbacks_setup",
    );
    try script.frame();
    try testing.expectEqual(@as(u8, 1), core.gb.bus.read(0xc000));
    try testing.expectEqual(@as(u8, 1), core.gb.bus.read(0xc001));
    try testing.expectEqual(@as(u8, 0), core.gb.bus.read(0xc002));
    try script.dispatch("reset");
    try testing.expectEqual(@as(u8, 9), core.gb.bus.read(0xc003));
    try script.frame();
    try testing.expectEqual(@as(u8, 2), core.gb.bus.read(0xc000));
    try testing.expectEqual(@as(u8, 1), core.gb.bus.read(0xc001));
    try testing.expectEqual(@as(u8, 0), core.gb.bus.read(0xc002));
}

test "Lua state buffer round trips machine state and restores after mutation" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    core.gb.bus.wram[0x100] = 0x34;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local snap = emu:saveStateBuffer()\n" ++
            "assert(type(snap) == 'string' and #snap > 0)\n" ++
            "emu:write8(0xc100, 0x99)\n" ++
            "assert(emu:loadStateBuffer(snap) == true)\n" ++
            "assert(emu:read8(0xc100) == 0x34)\n" ++
            "assert(emu:loadStateBuffer('bad') == false)\n" ++
            "assert(emu:read16(0xc100) == 0x34)\n",
        "state_buffer",
    );
    try testing.expectEqual(@as(u8, 0x34), core.gb.bus.wram[0x100]);
}

test "Lua battery buffer returns and accepts GBA SRAM bytes" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .sram;
    core.gba.bus.save.data[0] = 0x99;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local data = emu:getSaveData(1700000000)\n" ++
            "assert(#data == 0x8000)\n" ++
            "assert(string.byte(data, 1) == 0x99)\n" ++
            "assert(emu:setSaveData(string.char(0x77) .. string.sub(data, 2), 1700000000) == true)\n" ++
            "assert(string.byte(emu:getSaveData(1700000000), 1) == 0x77)\n" ++
            "assert(emu:setSaveData('x', 0) == false)\n",
        "battery_buffer",
    );
    try testing.expectEqual(@as(u8, 0x77), core.gba.bus.save.data[0]);
}

test "Lua register APIs read and write GBA and GB CPU registers" {
    var gba_rom: [0x200]u8 = @splat(0);
    var gba_core = try Core.init(.gba, &gba_rom);
    var gba_script = try Script.init(&gba_core);
    defer gba_script.deinit();
    try gba_script.load(
        "assert(emu:readRegister('pc') == 0x08000000)\n" ++
            "assert(emu:writeRegister('r0', 0x12345678))\n" ++
            "assert(emu:readRegister('r0') == 0x12345678)\n" ++
            "assert(emu:writeRegister('sp', 0x03007f00))\n" ++
            "assert(emu:readRegister('sp') == 0x03007f00)\n" ++
            "assert(emu:readRegister('bogus') == nil and emu:writeRegister('bogus', 1) == false)\n",
        "gba_registers",
    );
    try testing.expectEqual(@as(u32, 0x12345678), gba_core.gba.cpu.r[0]);
    try testing.expectEqual(@as(u32, 0x03007f00), gba_core.gba.cpu.r[13]);
    var gb_rom: [0x150]u8 = @splat(0);
    var gb_core = try Core.init(.gb, &gb_rom);
    var gb_script = try Script.init(&gb_core);
    defer gb_script.deinit();
    try gb_script.load(
        "assert(emu:readRegister('a') == 1)\n" ++
            "assert(emu:writeRegister('bc', 0x1234))\n" ++
            "assert(emu:readRegister('b') == 0x12 and emu:readRegister('c') == 0x34)\n" ++
            "assert(emu:writeRegister('f', 0xff))\n" ++
            "assert(emu:readRegister('f') == 0xf0)\n" ++
            "assert(emu:writeRegister('a', 0x42))\n" ++
            "assert(emu:readRegister('af') == 0x42f0)\n",
        "gb_registers",
    );
    try testing.expectEqual(@as(u16, 0x1234), gb_core.gb.cpu.bc);
    try testing.expectEqual(@as(u8, 0x42), gb_core.gb.cpu.a);
}

test "Lua checksum supports CRC32, MD5 and SHA1" {
    var rom: [0x150]u8 = @splat(0);
    @memcpy(rom[0..3], "abc");
    var core = try Core.init(.gb, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "local function hex(s) return (s:gsub('.', function(c) return string.format('%02x', string.byte(c)) end)) end\n" ++
            "assert(hex(emu:checksum(0)) == '62d836cf')\n" ++
            "assert(hex(emu:checksum(1)) == 'b2e68e31d3e986dae8f36dc9db97aaf0')\n" ++
            "assert(hex(emu:checksum(2)) == '7d7bc6d782a9e26fa73fff0dc283d99ba882f6d6')\n" ++
            "assert(emu:checksum(3) == nil)\n",
        "checksums",
    );
}

test "Lua reset clears GBA working state, keeps SRAM and dispatches host event" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .sram;
    core.gba.bus.save.data[0] = 0x99;
    core.gba.bus.ewram[0] = 0x55;
    core.gba.cpu.r[0] = 0x1234;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu:reset(1700000000) == true)\n" ++
            "assert(emu:pc() == 0x08000000)\n" ++
            "assert(emu:read8(0x02000000) == 0)\n" ++
            "assert(string.byte(emu:getSaveData(1700000000), 1) == 0x99)\n" ++
            "callbacks:add('reset', function() emu:write8(0x02000000, 0x42) end)\n",
        "gba_reset",
    );
    try testing.expectEqual(@as(u8, 0), core.gba.bus.ewram[0]);
    try script.reset(1700000000);
    try testing.expectEqual(@as(u8, 0x42), core.gba.bus.ewram[0]);
    try testing.expectEqual(@as(u32, 0x08000000), core.pc());
}

test "Lua reset restores GB post-boot state while keeping battery RAM" {
    var rom: [0x150]u8 = @splat(0);
    rom[0x147] = 0x03; // MBC1+RAM so the fresh reset keeps a battery window
    var core = try Core.init(.gb, &rom);
    core.gb.bus.sram[0] = 0x99;
    core.gb.bus.wram[0] = 0x55;
    core.gb.cpu.pc = 0x123;
    var script = try Script.init(&core);
    defer script.deinit();
    try script.load(
        "assert(emu:reset(1700000000) == true)\n" ++
            "assert(emu:pc() == 0x100)\n" ++
            "assert(emu:read8(0xc000) == 0)\n" ++
            "assert(emu.memory.sram:read8(0) == 0x99)\n",
        "gb_reset",
    );
    try testing.expectEqual(@as(u16, 0x100), core.gb.cpu.pc);
    try testing.expectEqual(@as(u8, 0x99), core.gb.bus.sram[0]);
}

test "Lua memory exposes 64K Flash saves through the sram domain" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .flash64;
    core.gba.bus.save.data[0] = 0x99;
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "assert(emu.memory.sram ~= nil and emu.memory.flash ~= nil)\n" ++
            "for _, d in ipairs({emu.memory.sram, emu.memory.flash}) do\n" ++
            "  assert(d:name() == 'Flash')\n" ++
            "  assert(d:base() == 0x0e000000)\n" ++
            "  assert(d:bound() == 0x0e010000)\n" ++
            "  assert(d:size() == 0x10000)\n" ++
            "end\n" ++
            "assert(emu.memory.eeprom == nil)\n" ++
            "assert(emu.memory.sram:read8(0) == 0x99)\n" ++
            "emu.memory.sram:write8(1, 0x5a)\n" ++
            "assert(emu.memory.flash:read8(1) == 0x5a)\n" ++
            "emu.memory.flash:write16(2, 0x1234)\n" ++
            "assert(emu.memory.sram:read16(2) == 0x1234)\n" ++
            "assert(emu.memory.sram:readRange(0, 4) == string.char(0x99, 0x5a, 0x34, 0x12))\n" ++
            "emu.memory.sram:write8(0x10000, 0x77)\n" ++
            "assert(emu.memory.sram:read8(0) == 0x77)\n" ++
            "assert(emu.memory.sram:read8(0x10001) == 0x5a)\n",
        "flash64_sram_alias",
    );
    try testing.expectEqual(@as(u8, 0x77), core.gba.bus.save.data[0]);
    try testing.expectEqual(@as(u8, 0x5a), core.gba.bus.save.data[1]);
    try testing.expectEqual(@as(u8, 0x34), core.gba.bus.save.data[2]);
    try testing.expectEqual(@as(u8, 0x12), core.gba.bus.save.data[3]);
}

test "Lua memory exposes 128K Flash with block metadata and banked window" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .flash128;
    core.gba.bus.save.data[0] = 0x11;
    core.gba.bus.save.data[0x10000] = 0x22;
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "assert(emu.memory.sram ~= nil and emu.memory.flash ~= nil)\n" ++
            "for _, d in ipairs({emu.memory.sram, emu.memory.flash}) do\n" ++
            "  assert(d:name() == 'Flash')\n" ++
            "  assert(d:base() == 0x0e000000)\n" ++
            "  assert(d:bound() == 0x0e010000)\n" ++
            "  assert(d:size() == 0x20000)\n" ++
            "end\n" ++
            "assert(emu.memory.sram:read8(0) == 0x11)\n" ++
            "assert(emu.memory.sram:read8(0x10000) == 0x11)\n" ++
            "emu.memory.sram:write8(0x20, 0x33)\n" ++
            "assert(emu.memory.flash:read8(0x20) == 0x33)\n" ++
            "assert(emu.memory.flash:read8(0x10020) == 0x33)\n",
        "flash128_sram_alias",
    );
    try testing.expectEqual(@as(u8, 0x33), core.gba.bus.save.data[0x20]);
    try testing.expectEqual(@as(u8, 0x22), core.gba.bus.save.data[0x10000]);
    // The 128K part's upper bank is selected by command, and the domain view
    // follows the banked 64K window just like the raw GBA view.
    core.gba.bus.save.bank = 0x10000;
    try expectLua(
        &script,
        "assert(emu.memory.sram:read8(0) == 0x22)\n" ++
            "assert(emu.memory.flash:read8(0) == 0x22)\n" ++
            "emu.memory.sram:write8(1, 0x44)\n" ++
            "assert(emu.memory.sram:read8(1) == 0x44)\n" ++
            "assert(emu.memory.sram:read8(0x10001) == 0x44)\n",
        "flash128_bank",
    );
    try testing.expectEqual(@as(u8, 0x44), core.gba.bus.save.data[0x10001]);
    try testing.expectEqual(@as(u8, 0xff), core.gba.bus.save.data[1]);
}

test "Lua memory withholds sram for EEPROM and empty saves and keeps SRAM naming" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    {
        core.gba.bus.save.kind = .sram;
        core.gba.bus.save.data[0] = 0x99;
        var script = try Script.init(&core);
        defer script.deinit();
        try expectLua(
            &script,
            "assert(emu.memory.sram ~= nil and emu.memory.flash == nil and emu.memory.eeprom == nil)\n" ++
                "assert(emu.memory.sram:name() == 'SRAM' and emu.memory.sram:base() == 0x0e000000)\n" ++
                "assert(emu.memory.sram:bound() == 0x0e008000 and emu.memory.sram:size() == 0x8000)\n" ++
                "assert(emu.memory.sram:read8(0) == 0x99)\n",
            "sram_only",
        );
    }
    {
        core.gba.bus.save.kind = .eeprom512;
        core.gba.bus.save.data[0] = 0x66;
        core.gba.bus.save.data[1] = 0xff;
        var script = try Script.init(&core);
        defer script.deinit();
        try expectLua(
            &script,
            "assert(emu.memory.sram == nil and emu.memory.flash == nil)\n" ++
                "assert(emu.memory.eeprom ~= nil and emu.memory.eeprom:name() == 'EEPROM')\n" ++
                "assert(emu.memory.eeprom:base() == 0 and emu.memory.eeprom:size() == 512)\n" ++
                "assert(emu.memory.eeprom:read8(0) == 0x66)\n" ++
                "emu.memory.eeprom:write8(1, 0x5a)\n" ++
                "assert(emu.memory.eeprom:read8(1) == 0x5a)\n" ++
                "assert(emu.memory.eeprom:read8(512) == 0x66)\n",
            "eeprom_no_sram",
        );
        try testing.expectEqual(@as(u8, 0x5a), core.gba.bus.save.data[1]);
    }
    {
        core.gba.bus.save.kind = .none;
        var script = try Script.init(&core);
        defer script.deinit();
        try expectLua(
            &script,
            "assert(emu.memory.sram == nil and emu.memory.flash == nil and emu.memory.eeprom == nil)\n",
            "no_save_domains",
        );
    }
}

test "Lua unmapped domain metadata returns nil" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .sram;
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(&script, "saved = emu.memory.sram\nassert(saved ~= nil)\n", "capture_domain");
    core.gba.bus.save.kind = .eeprom512;
    try expectLua(
        &script,
        "assert(saved:base() == nil and saved:bound() == nil)\n" ++
            "assert(saved:size() == nil and saved:name() == nil)\n",
        "unmapped_domain",
    );
}

test "Lua emu:reset dispatches reset callbacks after a successful reset" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.ewram[0] = 0x55;
    core.gba.cpu.r[0] = 0x1234;
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "local n = 0\n" ++
            "callbacks:add('reset', function() n = n + 1; emu:write8(0x02000000, 0x40 + n) end)\n" ++
            "callbacks:oneshot('reset', function() emu:write8(0x02000001, 0x77) end)\n" ++
            "assert(emu:reset(1700000000) == true)\n" ++
            "assert(n == 1)\n" ++
            "assert(emu:read8(0x02000000) == 0x41 and emu:read8(0x02000001) == 0x77)\n" ++
            "assert(emu:pc() == 0x08000000)\n" ++
            "assert(emu:reset(1700000000) == true)\n" ++
            "assert(n == 2)\n" ++
            "assert(emu:read8(0x02000000) == 0x42)\n" ++
            "assert(emu:read8(0x02000001) == 0x00)\n",
        "reset_dispatch",
    );
    try testing.expectEqual(@as(u8, 0x42), core.gba.bus.ewram[0]);
    try testing.expectEqual(@as(u8, 0), core.gba.bus.ewram[1]);
    try testing.expectEqual(@as(u32, 0x08000000), core.pc());
}

test "Lua emu:reset skips reset callbacks when Core.reset fails" {
    var rom: [0x200]u8 = @splat(0);
    @memcpy(rom[0..8], "SIIRTC_V"); // RTC cartridge: save image carries a 16-byte RTC trailer
    var core = try Core.init(.gba, &rom);
    core.gba.bus.rtc.clock[1] = 13; // invalid month makes RTC restore fail
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "n = 0\n" ++
            "callbacks:add('reset', function() n = n + 1 end)\n" ++
            "assert(emu:reset(1700000000) == false)\n" ++
            "assert(n == 0)\n",
        "reset_failure",
    );
    // The host helper propagates the error and also does not dispatch.
    try testing.expectError(error.InvalidRtc, script.reset(1700000000));
    try expectLua(&script, "assert(n == 0)", "reset_failure_after_host");
}

test "Lua emu:reset contains errors raised by reset callbacks" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "local calls, after = 0, false\n" ++
            "callbacks:add('reset', function() calls = calls + 1; error('reset boom') end)\n" ++
            "local saved_print, saved_stderr = print, io.stderr\n" ++
            "local errors = {}\n" ++
            "print = function(msg) errors[#errors + 1] = tostring(msg) end\n" ++
            "io.stderr = { write = function(self, s) errors[#errors + 1] = tostring(s) end, flush = function() end }\n" ++
            "local ok = emu:reset(1700000000)\n" ++
            "print, io.stderr = saved_print, saved_stderr\n" ++
            "assert(ok == true and calls == 1)\n" ++
            "assert(#errors == 1 and string.find(errors[1], 'reset boom', 1, true) ~= nil)\n" ++
            "callbacks:add('reset', function() after = true end)\n" ++
            "assert(emu:reset(1700000000) == true)\n" ++
            "assert(calls == 2 and after == true)\n" ++
            "emu:write8(0x02000000, 0x12)\n" ++
            "assert(emu:read8(0x02000000) == 0x12)\n",
        "reset_callback_error",
    );
    try testing.expectEqual(@as(u8, 0x12), core.gba.bus.ewram[0]);
}

test "Lua emu:reset returns false when the event dispatcher is missing or raises" {
    var rom: [0x150]u8 = @splat(0);
    var core = try Core.init(.gb, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "emu:write8(0xc000, 0x5a)\n" ++
            "__miyu_dispatch_event = nil\n" ++
            "assert(emu:reset(0) == false)\n" ++
            "assert(emu:read8(0xc000) == 0)\n" ++
            "__miyu_dispatch_event = function(name) if name ~= 'reset' then error('bad event') end end\n" ++
            "assert(emu:reset(0) == true)\n" ++
            "__miyu_dispatch_event = function() error('dispatch boom') end\n" ++
            "assert(emu:reset(0) == false)\n",
        "reset_dispatcher_failure",
    );
}

test "Lua stdlib exposes C constants, system metadata and bitmask helpers" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "assert(C and C.PLATFORM and C.CHECKSUM and C.SAVESTATE and C.GBA_KEY and C.GB_KEY)\n" ++
            "assert(C.PLATFORM.NONE == -1 and C.PLATFORM.GBA == 0 and C.PLATFORM.GB == 1)\n" ++
            "assert(C.CHECKSUM.CRC32 == 0 and C.CHECKSUM.MD5 == 1 and C.CHECKSUM.SHA1 == 2)\n" ++
            "assert(C.SAVESTATE.SCREENSHOT == 1 and C.SAVESTATE.SAVEDATA == 2 and C.SAVESTATE.CHEATS == 4)\n" ++
            "assert(C.SAVESTATE.RTC == 8 and C.SAVESTATE.METADATA == 16 and C.SAVESTATE.ALL == 31)\n" ++
            "for name, value in pairs({A=0, B=1, SELECT=2, START=3, RIGHT=4, LEFT=5, UP=6, DOWN=7, R=8, L=9}) do\n" ++
            "  assert(C.GBA_KEY[name] == value, name)\n" ++
            "end\n" ++
            "for name, value in pairs({A=0, B=1, SELECT=2, START=3, RIGHT=4, LEFT=5, UP=6, DOWN=7}) do\n" ++
            "  assert(C.GB_KEY[name] == value, name)\n" ++
            "end\n" ++
            "assert(C.GBA_KEY.R == 8 and C.GBA_KEY.L == 9 and C.GB_KEY.DOWN == 7)\n" ++
            "assert(system.version == '0.0.0' and system.program == 'Miyu')\n" ++
            "assert(system.branch == '' and system.commit == '' and system.revision == -1)\n" ++
            "assert(util and util.makeBitmask and util.expandBitmask and util.newRectangle and util.newSize)\n" ++
            "assert(util.makeBitmask{0} == 1)\n" ++
            "assert(util.makeBitmask{1} == 2)\n" ++
            "assert(util.makeBitmask{0, 1} == 3)\n" ++
            "assert(util.makeBitmask{1, 1} == 2)\n" ++
            "assert(util.makeBitmask{} == 0)\n" ++
            "assert(util.makeBitmask{63} == math.mininteger)\n" ++
            "assert(util.makeBitmask{64} == 0 and util.makeBitmask{-1} == 0)\n" ++
            "assert(util.makeBitmask{'2', 1.5, 'x', 4} == 20)\n" ++
            "assert(#util.expandBitmask(0) == 0)\n" ++
            "assert(util.expandBitmask(1)[1] == 0 and #util.expandBitmask(1) == 1)\n" ++
            "assert(util.expandBitmask(2)[1] == 1 and #util.expandBitmask(2) == 1)\n" ++
            "assert(#util.expandBitmask(3) == 2 and #util.expandBitmask(6) == 2)\n" ++
            "assert(#util.expandBitmask(7) == 3 and #util.expandBitmask(11) == 3 and #util.expandBitmask(15) == 4)\n" ++
            "local bits = util.expandBitmask(util.makeBitmask{0, 2, 62})\n" ++
            "assert(#bits == 3 and bits[1] == 0 and bits[2] == 2 and bits[3] == 62)\n" ++
            "assert(util.expandBitmask(math.mininteger)[1] == 63 and #util.expandBitmask(math.mininteger) == 1)\n" ++
            "emu:addKey(C.GBA_KEY.START)\n" ++
            "assert(emu:getKeys() == 8 and emu:getKey(C.GBA_KEY.START) == 1)\n" ++
            "emu:clearKey(C.GBA_KEY.START)\n" ++
            "assert(emu:getKeys() == 0)\n",
        "c_constants",
    );
}

test "Lua util rectangles and sizes follow expected geometry semantics" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "local testRect = util.newRectangle(1, 2, 3, 4)\n" ++
            "assert(testRect.x == 1 and testRect.y == 2 and testRect.width == 3 and testRect.height == 4)\n" ++
            "testRect.x = 10; testRect.y = 11; testRect.width = 20; testRect.height = 21\n" ++
            "local newRect = util.newRectangle(5, 6, 10, 11)\n" ++
            "assert(newRect.x == 5 and newRect.y == 6 and newRect.width == 10 and newRect.height == 11)\n" ++
            "local testRect2 = testRect:copy()\n" ++
            "assert(testRect2 ~= testRect and testRect2.x == 10 and testRect2.y == 11)\n" ++
            "assert(testRect2.width == 20 and testRect2.height == 21)\n" ++
            "assert(testRect2:intersection(newRect) == true)\n" ++
            "assert(testRect2.x == 10 and testRect2.y == 11 and testRect2.width == 5 and testRect2.height == 6)\n" ++
            "testRect2:union(testRect)\n" ++
            "assert(testRect2.x == 10 and testRect2.y == 11 and testRect2.width == 20 and testRect2.height == 21)\n" ++
            "assert(testRect.x == 10 and testRect.width == 20)\n" ++
            "local testSize = testRect:size()\n" ++
            "assert(testSize.width == testRect.width and testSize.height == testRect.height)\n" ++
            "assert(testSize:copy() ~= testSize and testSize:copy().width == 20 and testSize:copy().height == 21)\n" ++
            "local s = util.newSize(5, 6)\n" ++
            "assert(s.width == 5 and s.height == 6)\n" ++
            "s.width = 3; s.height = 4\n" ++
            "local s2 = s:copy()\n" ++
            "assert(s2.width == 3 and s2.height == 4 and s2 ~= s and s.width == 3)\n" ++
            "local a = util.newRectangle(0, 0, 5, 5)\n" ++
            "local b = util.newRectangle(10, 10, 5, 5)\n" ++
            "assert(a:intersection(b) == false)\n" ++
            "assert(a.x == 0 and a.y == 0 and a.width == 5 and a.height == 5)\n" ++
            "assert(a:intersection(util.newRectangle(5, 0, 5, 5)) == false)\n" ++
            "assert(a:intersection(a) == true and a.width == 5)\n" ++
            "local u = util.newRectangle(-1, -1, 1, 1)\n" ++
            "u:union(util.newRectangle(0, 0, 1, 1))\n" ++
            "assert(u.x == -1 and u.y == -1 and u.width == 2 and u.height == 2)\n" ++
            "local outer = util.newRectangle(10, 20, 100, 50)\n" ++
            "local inner = util.newRectangle(0, 0, 20, 10)\n" ++
            "outer:center(inner)\n" ++
            "assert(inner.x == 50 and inner.y == 40 and outer.x == 10 and outer.width == 100)\n" ++
            "local odd = util.newRectangle(0, 0, 5, 5)\n" ++
            "local small = util.newRectangle(0, 0, 2, 2)\n" ++
            "odd:center(small)\n" ++
            "assert(small.x == 1 and small.y == 1)\n" ++
            "local neg = util.newRectangle(0, 0, 2, 2)\n" ++
            "local big = util.newRectangle(0, 0, 5, 5)\n" ++
            "neg:center(big)\n" ++
            "assert(big.x == -1 and big.y == -1)\n" ++
            "assert(util.newRectangle(0, 0, 1, 1):union(util.newRectangle(1, 1, 1, 1)) == nil)\n",
        "util_geometry",
    );
}

test "Lua console shim prints through the expected streams and supports text buffers" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "assert(console and console.log and console.warn and console.error and console.createBuffer)\n" ++
            "local saved_print, saved_stderr = print, io.stderr\n" ++
            "local out, err = {}, {}\n" ++
            "print = function(...) local a = {}; for i = 1, select('#', ...) do a[i] = tostring((select(i, ...))) end; out[#out + 1] = table.concat(a, '\\t') .. '\\n' end\n" ++
            "io.stderr = { write = function(self, s) err[#err + 1] = s end, flush = function() end }\n" ++
            "console:log('hello')\n" ++
            "console.log('dot')\n" ++
            "console:warn('careful')\n" ++
            "console.warn('dot warn')\n" ++
            "console:error('oops')\n" ++
            "console.error('dot err')\n" ++
            "print, io.stderr = saved_print, saved_stderr\n" ++
            "assert(table.concat(out) == 'hello\\ndot\\n')\n" ++
            "assert(table.concat(err) == 'careful\\ndot warn\\noops\\ndot err\\n')\n" ++
            "local b = console:createBuffer('Party')\n" ++
            "assert(type(b) == 'table' and b:cols() == 80 and b:rows() == 24)\n" ++
            "assert(b:getX() == 0 and b:getY() == 0)\n" ++
            "b:clear(); b:setSize(5, 2)\n" ++
            "assert(b:cols() == 5 and b:rows() == 2)\n" ++
            "b:print('ab\\ncd')\n" ++
            "local function row(buf, i) return table.concat(buf._lines[i] or {}) end\n" ++
            "assert(row(b, 1) == 'ab' and row(b, 2) == 'cd')\n" ++
            "assert(b:getX() == 2 and b:getY() == 1)\n" ++
            "b:clear(); assert(b:getX() == 0 and b:getY() == 0 and #b._lines == 0)\n" ++
            "b:setSize(4, 3)\n" ++
            "b:print('abcdef')\n" ++
            "assert(row(b, 1) == 'abcd' and row(b, 2) == 'ef' and b:getX() == 2 and b:getY() == 1)\n" ++
            "b:clear(); b:moveCursor(2, 1); b:print('Z')\n" ++
            "assert(row(b, 1) == '' and row(b, 2) == '  Z' and b:getX() == 3 and b:getY() == 1)\n" ++
            "b:clear(); b:moveCursor(3, 0); b:advance(1)\n" ++
            "assert(b:getX() == 0 and b:getY() == 1)\n" ++
            "b:advance(-1)\n" ++
            "assert(b:getX() == 3 and b:getY() == 0)\n" ++
            "b:clear(); b:print('aa\\nbb\\ncc\\ndd')\n" ++
            "assert(row(b, 1) == 'bb' and row(b, 2) == 'cc' and row(b, 3) == 'dd')\n" ++
            "assert(b:getX() == 2 and b:getY() == 2)\n" ++
            "b:setName('Renamed'); assert(b._name == 'Renamed')\n" ++
            "b:clear(); b:setSize(80, 24); b:print(string.format('%-10s (Lv%3i %10s): %3i/%3i\\n', 'PIKACHU', 5, 'Pikachu', 20, 25))\n" ++
            "assert(b:getY() == 1 and b:getX() == 0)\n" ++
            "local utf = console:createBuffer('UTF')\n" ++
            "utf:setSize(10, 2); utf:print('\\195\\169!')\n" ++
            "assert(utf:getX() == 2 and row(utf, 1) == '\\195\\169!')\n" ++
            "local dotbuf = console.createBuffer('Dot')\n" ++
            "assert(type(dotbuf) == 'table' and dotbuf:cols() == 80)\n",
        "console_shim",
    );
}

test "Lua emu currentCycle and currentFrame alias the existing counters" {
    var gba_rom: [0x200]u8 = @splat(0);
    // Keep the CPU in cartridge ROM for the whole frame: an all-zero short
    // image would run off the end and make runFrame return an error early.
    std.mem.writeInt(u32, gba_rom[0..4], 0xEAFFFFFE, .little); // b .
    var gba_core = try Core.init(.gba, &gba_rom);
    var gba_script = try Script.init(&gba_core);
    defer gba_script.deinit();
    try expectLua(
        &gba_script,
        "local c0 = emu:currentCycle()\n" ++
            "assert(c0 == emu:cycles() and emu.currentCycle() == c0)\n" ++
            "assert(emu:currentFrame() == 0 and emu:frameCounter() == 0)\n" ++
            "emu:runFrame()\n" ++
            "assert(emu:currentFrame() == 1 and emu:frameCounter() == 1)\n" ++
            "assert(emu:currentCycle() == emu:cycles() and emu:currentCycle() > c0)\n" ++
            "assert(emu:currentCycle() >= emu:frameCycles())\n",
        "gba_aliases",
    );
    var gb_rom: [0x150]u8 = @splat(0);
    var gb_core = try Core.init(.gb, &gb_rom);
    var gb_script = try Script.init(&gb_core);
    defer gb_script.deinit();
    try expectLua(
        &gb_script,
        "local c0 = emu:currentCycle()\n" ++
            "assert(emu:currentFrame() == 0)\n" ++
            "emu:runFrame()\n" ++
            "assert(emu:currentFrame() == 1 and emu:frameCounter() == 1)\n" ++
            "assert(emu:currentCycle() == emu:cycles() and emu:currentCycle() > c0)\n",
        "gb_aliases",
    );
}
test "Lua state flags select battery and RTC preservation on load for GBA" {
    // Debug builds of state.decode have a very large frame; run on a 32 MiB
    // worker stack so the flag matrix fits comfortably.
    const Runner = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.body() catch |err| {
                self.failure = err;
            };
        }
        fn body(self: *@This()) !void {
            _ = self;
            const allocator = std.testing.allocator;
            var rom: [0x200]u8 = @splat(0);
            @memcpy(rom[0x20..0x28], "SIIRTC_V");
            const core = try allocator.create(Core);
            defer allocator.destroy(core);
            try core.initInto(.gba, &rom, null);
            core.gba.bus.save.kind = .sram;
            core.gba.bus.save.data[0] = 0x11;
            core.gba.bus.save.data[1] = 0x22;
            core.gba.bus.ewram[0] = 0x33;
            try core.setRtcTime(1_700_000_000);
            var script = try Script.init(core);
            defer script.deinit();
            try expectLua(
                &script,
                "snap = emu:saveStateBuffer(C.SAVESTATE.ALL)\n" ++
                    "assert(type(snap) == 'string' and #snap > 0)\n" ++
                    "assert(type(emu:saveStateBuffer(C.SAVESTATE.SAVEDATA | 0x100)) == 'string')\n" ++
                    "assert(emu:loadStateBuffer('bad') == false)\n",
                "state_flag_save",
            );
            const snap_time = [7]u8{ 23, 11, 14, 2, 22, 13, 20 };
            const now_time = [7]u8{ 23, 11, 14, 2, 23, 13, 20 };
            const Case = struct { flags: ?u32, battery: [2]u8, rtc: [7]u8 };
            const cases = [_]Case{
                // Default flags = ALL & ~SAVEDATA (29) and explicit 29: keep the
                // current raw battery, take RTC from the snapshot.
                .{ .flags = null, .battery = .{ 0xAA, 0xBB }, .rtc = snap_time },
                .{ .flags = 29, .battery = .{ 0xAA, 0xBB }, .rtc = snap_time },
                // Both clear: battery and RTC both survive; CPU/RAM come from the snapshot.
                .{ .flags = 0, .battery = .{ 0xAA, 0xBB }, .rtc = now_time },
                // SAVEDATA only: battery from the snapshot, current RTC kept.
                .{ .flags = 2, .battery = .{ 0x11, 0x22 }, .rtc = now_time },
                // RTC only: current battery kept, RTC from the snapshot.
                .{ .flags = 8, .battery = .{ 0xAA, 0xBB }, .rtc = snap_time },
                // ALL: both from the snapshot.
                .{ .flags = 31, .battery = .{ 0x11, 0x22 }, .rtc = snap_time },
            };
            var call_buffer: [128]u8 = undefined;
            for (cases) |case| {
                core.gba.bus.save.data[0] = 0xAA;
                core.gba.bus.save.data[1] = 0xBB;
                core.gba.bus.ewram[0] = 0x99;
                try core.setRtcTime(1_700_003_600);
                const call = if (case.flags) |flags|
                    try std.fmt.bufPrint(&call_buffer, "assert(emu:loadStateBuffer(snap, {d}, 1700000000) == true)\n", .{flags})
                else
                    "assert(emu:loadStateBuffer(snap) == true)\n";
                try expectLua(&script, call, "state_flag_load");
                try testing.expectEqual(case.battery[0], core.gba.bus.save.data[0]);
                try testing.expectEqual(case.battery[1], core.gba.bus.save.data[1]);
                try testing.expectEqual(case.rtc, core.gba.bus.rtc.clock);
                try testing.expectEqual(@as(u8, 0x33), core.gba.bus.ewram[0]);
            }
        }
    };
    var runner: Runner = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, Runner.run, .{&runner});
    thread.join();
    if (runner.failure) |err| return err;
}

test "Lua state flags preserve GB battery and MBC3 RTC independently" {
    // See the GBA test above: state.decode needs a large Debug stack.
    const Runner = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.body() catch |err| {
                self.failure = err;
            };
        }
        fn body(self: *@This()) !void {
            _ = self;
            const allocator = std.testing.allocator;
            var rom: [0x8000]u8 = @splat(0);
            rom[0x147] = 0x10; // MBC3 + timer + RAM + battery
            rom[0x149] = 2; // 8 KiB RAM
            const core = try allocator.create(Core);
            defer allocator.destroy(core);
            try core.initInto(.gbc, &rom, null);
            core.gb.bus.sram[0] = 0x11;
            core.gb.bus.sram[1] = 0x22;
            core.gb.bus.wram[0] = 0x33;
            core.gb.bus.rtc.regs = .{ 10, 20, 30, 40, 0 };
            var script = try Script.init(core);
            defer script.deinit();
            try expectLua(
                &script,
                "snap = emu:saveStateBuffer()\n" ++
                    "assert(type(snap) == 'string' and #snap > 0)\n",
                "gb_state_save",
            );
            const snap_rtc = [5]u8{ 10, 20, 30, 40, 0 };
            const now_rtc = [5]u8{ 11, 21, 31, 41, 0 };
            const Case = struct { flags: ?u32, battery: [2]u8, rtc: [5]u8 };
            const cases = [_]Case{
                .{ .flags = null, .battery = .{ 0xAA, 0xBB }, .rtc = snap_rtc },
                .{ .flags = 0, .battery = .{ 0xAA, 0xBB }, .rtc = now_rtc },
                .{ .flags = 2, .battery = .{ 0x11, 0x22 }, .rtc = now_rtc },
                .{ .flags = 8, .battery = .{ 0xAA, 0xBB }, .rtc = snap_rtc },
                .{ .flags = 31, .battery = .{ 0x11, 0x22 }, .rtc = snap_rtc },
            };
            var call_buffer: [128]u8 = undefined;
            for (cases) |case| {
                core.gb.bus.sram[0] = 0xAA;
                core.gb.bus.sram[1] = 0xBB;
                core.gb.bus.wram[0] = 0x99;
                core.gb.bus.rtc.regs = now_rtc;
                const call = if (case.flags) |flags|
                    try std.fmt.bufPrint(&call_buffer, "assert(emu:loadStateBuffer(snap, {d}, 1700000000) == true)\n", .{flags})
                else
                    "assert(emu:loadStateBuffer(snap) == true)\n";
                try expectLua(&script, call, "gb_state_load");
                try testing.expectEqual(case.battery[0], core.gb.bus.sram[0]);
                try testing.expectEqual(case.battery[1], core.gb.bus.sram[1]);
                try testing.expectEqual(case.rtc, core.gb.bus.rtc.regs);
                try testing.expectEqual(@as(u8, 0x33), core.gb.bus.wram[0]);
            }
        }
    };
    var runner: Runner = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, Runner.run, .{&runner});
    thread.join();
    if (runner.failure) |err| return err;
}

test "Lua loadStateBuffer on an MBC6 core without a flash buffer fails safely" {
    // MBC6 allows the caller-owned flash buffer to be absent (Core.writeSave and
    // snapshot load report MissingFlashBuffer). The default load flags keep the
    // current battery, which must surface that error as `false` instead of
    // dereferencing the missing buffer.
    const Runner = struct {
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.body() catch |err| {
                self.failure = err;
            };
        }
        fn body(self: *@This()) !void {
            _ = self;
            const allocator = std.testing.allocator;
            var rom: [0x8000]u8 = @splat(0);
            rom[0x147] = 0x20; // MBC6 with 1 MiB external flash
            rom[0x149] = 0x03; // 32 KiB cart RAM
            const core = try allocator.create(Core);
            defer allocator.destroy(core);
            try core.initInto(.gb, &rom, null);
            try testing.expect(core.gb.bus.flash == null and core.gb.bus.flashSize() != 0);
            core.gb.bus.sram[0] = 0x11;
            core.gb.bus.sram[1] = 0x22;
            core.gb.bus.wram[0] = 0x33;
            var script = try Script.init(core);
            defer script.deinit();
            // The failed battery read (no attached flash) must leave the
            // latched images zeroed, not copied from uninitialised memory.
            try testing.expect(script.last_battery != null and script.battery_now != null);
            try testing.expect(std.mem.allEqual(u8, script.last_battery.?, 0));
            try testing.expect(std.mem.allEqual(u8, script.battery_now.?, 0));
            try expectLua(
                &script,
                "snap = emu:saveStateBuffer()\n" ++
                    "assert(type(snap) == 'string' and #snap > 0)\n" ++
                    "assert(emu:loadStateBuffer(snap) == false)\n" ++
                    "assert(emu:getSaveData() == nil)\n",
                "mbc6_no_flash_state",
            );
            // A failed default load leaves the live machine untouched.
            try testing.expectEqual(@as(u8, 0x11), core.gb.bus.sram[0]);
            try testing.expectEqual(@as(u8, 0x22), core.gb.bus.sram[1]);
            try testing.expectEqual(@as(u8, 0x33), core.gb.bus.wram[0]);
            // SAVEDATA tells the loader to take battery bytes from the snapshot,
            // so no live flash buffer is captured and the load can succeed.
            core.gb.bus.wram[0] = 0x44;
            try expectLua(
                &script,
                "assert(emu:loadStateBuffer(snap, C.SAVESTATE.SAVEDATA) == true)\n",
                "mbc6_no_flash_state_savedata",
            );
            try testing.expectEqual(@as(u8, 0x33), core.gb.bus.wram[0]);
        }
    };
    var runner: Runner = .{};
    const thread = try std.Thread.spawn(.{ .stack_size = 32 * 1024 * 1024 }, Runner.run, .{&runner});
    thread.join();
    if (runner.failure) |err| return err;
}

test "Lua dispatchArgs forwards boolean integer and text callback payloads" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "received = nil\n" ++
            "callbacks:add('custom', function(...) received = { n = select('#', ...), ... } end)\n",
        "dispatch_setup",
    );
    try script.dispatchArgs("custom", &.{
        .{ .boolean = true },
        .{ .integer = -42 },
        .{ .text = "hello" },
    });
    try expectLua(
        &script,
        "assert(received.n == 3)\n" ++
            "assert(received[1] == true and type(received[1]) == 'boolean')\n" ++
            "assert(received[2] == -42 and math.type(received[2]) == 'integer')\n" ++
            "assert(received[3] == 'hello' and type(received[3]) == 'string')\n",
        "dispatch_verify",
    );
    // A false boolean is still passed as a real argument.
    try script.dispatchArgs("custom", &.{.{ .boolean = false }});
    try expectLua(
        &script,
        "assert(received.n == 1 and received[1] == false and type(received[1]) == 'boolean')\n",
        "dispatch_false",
    );
    // dispatch() and an empty argument list forward zero payload values.
    try script.dispatch("custom");
    try expectLua(&script, "assert(received.n == 0)\n", "dispatch_empty");
    try script.dispatchArgs("custom", &.{});
    try expectLua(&script, "assert(received.n == 0)\n", "dispatch_args_empty");
    // Unknown events are harmless no-ops.
    try script.dispatchArgs("no_such_event", &.{.{ .integer = 1 }});
}

test "Lua frame dispatches start, keysRead, rumble, savedataUpdated and frame in order" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    core.gba.bus.save.kind = .sram;
    core.gba.bus.gpio.rumble_motor = false;
    var script = try Script.init(&core);
    defer script.deinit();
    try expectLua(
        &script,
        "log = {}\n" ++
            "local function rec(name)\n" ++
            "  return function(...)\n" ++
            "    local entry = { name = name, argc = select('#', ...) }\n" ++
            "    if entry.argc > 0 then entry.arg1 = ...; entry.argtype = type(...) end\n" ++
            "    log[#log + 1] = entry\n" ++
            "  end\n" ++
            "end\n" ++
            "for _, name in ipairs({'start', 'keysRead', 'rumble', 'savedataUpdated', 'frame', 'reset'}) do\n" ++
            "  callbacks:add(name, rec(name))\n" ++
            "end\n" ++
            "callbacks:add('frame', function() frame_calls = (frame_calls or 0) + 1 end)\n",
        "event_setup",
    );
    // First frame: initial rumble/battery are latched at init, so no spurious
    // rumble or savedataUpdated events.
    try script.frame();
    try expectLua(
        &script,
        "assert(#log == 3, 'first frame event count: ' .. #log)\n" ++
            "assert(log[1].name == 'start' and log[1].argc == 0)\n" ++
            "assert(log[2].name == 'keysRead' and log[2].argc == 0)\n" ++
            "assert(log[3].name == 'frame' and log[3].argc == 0)\n" ++
            "assert(frame_calls == 1)\n",
        "frame1",
    );
    // Second frame with no state change: only keysRead and frame.
    try script.frame();
    try expectLua(
        &script,
        "assert(#log == 5 and log[4].name == 'keysRead' and log[5].name == 'frame')\n" ++
            "assert(frame_calls == 2)\n",
        "frame2",
    );
    core.gba.bus.gpio.rumble_motor = true;
    core.gba.bus.save.data[0] = 0x77;
    try script.frame();
    try expectLua(
        &script,
        "assert(#log == 9, 'changed frame event count: ' .. #log)\n" ++
            "assert(log[6].name == 'keysRead' and log[6].argc == 0)\n" ++
            "assert(log[7].name == 'rumble' and log[7].argc == 1 and log[7].arg1 == 1)\n" ++
            "assert(log[7].argtype == 'number' and math.type(log[7].arg1) == 'integer')\n" ++
            "assert(log[8].name == 'savedataUpdated' and log[8].argc == 0)\n" ++
            "assert(log[9].name == 'frame' and log[9].argc == 0)\n",
        "frame3",
    );
    // Unchanged state again: no repeat events.
    try script.frame();
    try expectLua(
        &script,
        "assert(#log == 11 and log[10].name == 'keysRead' and log[11].name == 'frame')\n",
        "frame4",
    );
    // Reset dispatches reset; the following frame must not fire start again.
    core.gba.bus.gpio.rumble_motor = false;
    try script.reset(1_700_000_000);
    try expectLua(
        &script,
        "assert(log[#log].name == 'reset' and log[#log].argc == 0)\n" ++
            "reset_mark = #log\n",
        "after_reset",
    );
    try script.frame();
    try expectLua(
        &script,
        "assert(log[reset_mark + 1].name == 'keysRead')\n" ++
            "assert(log[reset_mark + 2].name == 'rumble' and log[reset_mark + 2].arg1 == 0)\n" ++
            "assert(log[reset_mark + 3].name == 'frame')\n" ++
            "assert(#log == reset_mark + 3)\n" ++
            "local starts = 0\n" ++
            "for i = 1, #log do\n" ++
            "  if log[i].name == 'start' then starts = starts + 1 end\n" ++
            "end\n" ++
            "assert(starts == 1)\n",
        "after_reset_frame",
    );
    // Callback errors are contained; later callbacks and frame still run.
    try expectLua(
        &script,
        "local saved_print, saved_stderr = print, io.stderr\n" ++
            "local errors = {}\n" ++
            "reached = false\n" ++
            "print = function(msg) errors[#errors + 1] = tostring(msg) end\n" ++
            "io.stderr = { write = function(self, s) errors[#errors + 1] = tostring(s) end, flush = function() end }\n" ++
            "callbacks:add('keysRead', function() error('keys boom') end)\n" ++
            "callbacks:add('keysRead', function() reached = true end)\n" ++
            "error_mark = #log\n" ++
            "function verify_frame_error()\n" ++
            "  print, io.stderr = saved_print, saved_stderr\n" ++
            "  assert(reached == true)\n" ++
            "  assert(#errors == 1 and string.find(errors[1], 'keys boom', 1, true) ~= nil)\n" ++
            "  assert(#log == error_mark + 2)\n" ++
            "  assert(log[error_mark + 1].name == 'keysRead' and log[error_mark + 2].name == 'frame')\n" ++
            "end\n",
        "frame_error_setup",
    );
    try script.frame();
    try expectLua(&script, "verify_frame_error()\n", "frame_error_verify");
}

test "Lua storage persists JSON buckets and require loads sibling modules" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "helper.lua",
        .data = "local M = {}\nfunction M.add(a, b) return a + b end\nfunction M.tag() return 'from-helper' end\nreturn M\n",
    });
    const main_path = try std.fs.path.join(allocator, &.{ dir, "main.lua" });
    defer allocator.free(main_path);
    const store_dir = try std.fs.path.join(allocator, &.{ dir, "miyu-storage" });
    defer allocator.free(store_dir);
    const main_file = try std.fs.path.join(allocator, &.{ store_dir, "main.json" });
    defer allocator.free(main_file);

    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    {
        // initWithScriptPath accepts the script file path (as passed by --script).
        var script = try Script.initWithScriptPath(&core, main_path);
        defer script.deinit();
        try testing.expectEqualStrings(dir, script.scriptDir().?);
        try expectLua(
            &script,
            "local helper = require('helper')\n" ++
                "assert(helper.add(2, 3) == 5 and helper.tag() == 'from-helper')\n" ++
                "assert(type(storage) == 'table' and storage.getBucket and storage.flushAll)\n" ++
                "b = assert(storage:getBucket('main'))\n" ++
                "b.count = 1\n" ++
                "b.name = 'miyu'\n" ++
                "b.enabled = true\n" ++
                "b.ratio = 1.5\n" ++
                "b.list = { 1, 'two', false, { nested = true } }\n" ++
                "b.table = { a = 1, inner = { text = 'x' } }\n" ++
                "b.empty = {}\n" ++
                "assert(b.count == 1 and b:get('count') == 1)\n" ++
                "b.temp = 5\n" ++
                "b.temp = nil\n" ++
                "assert(b.temp == nil)\n" ++
                "b:setSInt('sint', -7)\n" ++
                "b:setSInt('sint_str', '12')\n" ++
                "b:setUInt('uint', 7)\n" ++
                "b:setFloat('float', 2.5)\n" ++
                "b:setBool('bool', true)\n" ++
                "b:setStr('str', 'hello')\n" ++
                "b:setList('list2', { 'a', 'b' })\n" ++
                "b:setTable('tbl', { k = 'v' })\n" ++
                "b:setVoid('gone')\n" ++
                "assert(b:get('sint') == -7 and b.sint_str == 12 and b.uint == 7 and b.float == 2.5)\n" ++
                "assert(b.bool == true and b.str == 'hello' and b.list2[2] == 'b' and b.tbl.k == 'v')\n" ++
                "assert(b:get('gone') == nil)\n" ++
                "assert(#b.list == 4 and b.list[2] == 'two' and b.list[4].nested == true)\n" ++
                "b:enableAutoFlush(false)\n" ++
                "b.pending = 'later'\n" ++
                "storage:flushAll()\n" ++
                "b.pending = 'unsaved'\n" ++
                "b:reload()\n" ++
                "assert(b.pending == 'later')\n" ++
                "b:enableAutoFlush(true)\n" ++
                "b:flush()\n",
            "storage_setup",
        );
        // Bucket names that could escape miyu-storage are rejected.
        try expectLua(
            &script,
            "assert(storage:getBucket('../evil') == nil)\n" ++
                "assert(storage:getBucket('..') == nil)\n" ++
                "assert(storage:getBucket('.') == nil)\n" ++
                "assert(storage:getBucket('a/b') == nil)\n" ++
                "assert(storage:getBucket('a' .. string.char(92) .. 'b') == nil)\n" ++
                "assert(storage:getBucket('') == nil)\n" ++
                "assert(storage:getBucket(42) == nil)\n" ++
                "assert(storage:getBucket(string.rep('x', 65)) == nil)\n" ++
                "assert(storage:getBucket('deep..name') == nil)\n" ++
                "local ok = assert(storage:getBucket('good-name_1'))\n" ++
                "ok.marker = 'ok'\n",
            "storage_traversal",
        );
        // disable auto-flush on the main bucket: deinit must still persist it.
        try expectLua(
            &script,
            "local b = assert(storage:getBucket('main'))\n" ++
                "b:enableAutoFlush(false)\n" ++
                "b.deinit_written = 'kept'\n",
            "storage_deinit_setup",
        );
    }
    // Files live under <script dir>/miyu-storage/<bucket>.json.
    const json = try std.Io.Dir.cwd().readFileAlloc(io, main_file, allocator, .limited(1024 * 1024));
    defer allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"count\":1") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"sint\":-7") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"pending\":\"later\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"deinit_written\":\"kept\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"ratio\":1.5") != null);
    const marker_file = try std.fs.path.join(allocator, &.{ store_dir, "good-name_1.json" });
    defer allocator.free(marker_file);
    const marker_json = try std.Io.Dir.cwd().readFileAlloc(io, marker_file, allocator, .limited(1024 * 1024));
    defer allocator.free(marker_json);
    try testing.expect(std.mem.indexOf(u8, marker_json, "\"marker\":\"ok\"") != null);
    // Traversal attempts did not create anything outside the storage directory.
    const evil_file = try std.fs.path.join(allocator, &.{ dir, "evil.json" });
    defer allocator.free(evil_file);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, evil_file, .{}));

    // A fresh Script with the same directory (passed as a directory this time)
    // reloads the persisted values and can still require the sibling module.
    {
        var script = try Script.initWithScriptPath(&core, dir);
        defer script.deinit();
        try expectLua(
            &script,
            "local b = assert(storage:getBucket('main'))\n" ++
                "assert(b.count == 1 and b.name == 'miyu' and b.enabled == true)\n" ++
                "assert(math.type(b.count) == 'integer')\n" ++
                "assert(b.ratio == 1.5 and math.type(b.ratio) == 'float')\n" ++
                "assert(b.list[1] == 1 and b.list[2] == 'two' and b.list[3] == false and b.list[4].nested == true)\n" ++
                "assert(b.table.a == 1 and b.table.inner.text == 'x')\n" ++
                "assert(type(b.empty) == 'table' and next(b.empty) == nil)\n" ++
                "assert(b:get('sint') == -7 and b.sint_str == 12 and b.uint == 7)\n" ++
                "assert(b:get('float') == 2.5 and b.bool == true and b.str == 'hello')\n" ++
                "assert(b.list2[1] == 'a' and b.tbl.k == 'v')\n" ++
                "assert(b.temp == nil and b:get('gone') == nil)\n" ++
                "assert(b.pending == 'later' and b.deinit_written == 'kept')\n" ++
                "assert(b:get('missing') == nil)\n" ++
                "assert(storage:getBucket('../evil') == nil)\n" ++
                "local same = assert(storage:getBucket('main'))\n" ++
                "assert(same == b)\n" ++
                "b.count = b.count + 1\n" ++
                "local helper = require('helper')\n" ++
                "assert(helper.add(40, 2) == 42)\n",
            "storage_reload",
        );
    }
    // And the increment from the second script survived into a third.
    {
        var script = try Script.initWithScriptPath(&core, main_path);
        defer script.deinit();
        try expectLua(
            &script,
            "local b = assert(storage:getBucket('main'))\n" ++
                "assert(b.count == 2 and math.type(b.count) == 'integer')\n" ++
                "assert(b.ratio == 1.5 and b.deinit_written == 'kept')\n",
            "storage_second_restart",
        );
    }
}

test "Lua storage corrupt bucket reloads fail again instead of caching an empty bucket" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    try tmp.dir.createDirPath(io, "miyu-storage");
    const corrupt = "{\"count\":1,";
    try tmp.dir.writeFile(io, .{ .sub_path = "miyu-storage/broken.json", .data = corrupt });

    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    {
        var script = try Script.initWithScriptPath(&core, dir);
        defer script.deinit();
        try expectLua(
            &script,
            "local ok, err = pcall(function() return storage:getBucket('broken') end)\n" ++
                "assert(not ok and tostring(err):find('invalid JSON', 1, true))\n" ++
                "-- The failed load must not be cached as an empty bucket: the next\n" ++
                "-- call has to report the same corrupt file again.\n" ++
                "local ok2, err2 = pcall(function() return storage:getBucket('broken') end)\n" ++
                "assert(not ok2 and tostring(err2):find('invalid JSON', 1, true))\n" ++
                "local good = assert(storage:getBucket('healthy'))\n" ++
                "good.value = 7\n",
            "storage_corrupt_retry",
        );
    }
    // The corrupt file still holds its original bytes: no empty bucket was
    // flushed over it on shutdown, and the healthy bucket was written.
    const broken_path = try std.fs.path.join(allocator, &.{ dir, "miyu-storage", "broken.json" });
    defer allocator.free(broken_path);
    const remaining = try std.Io.Dir.cwd().readFileAlloc(io, broken_path, allocator, .limited(1024 * 1024));
    defer allocator.free(remaining);
    try testing.expectEqualStrings(corrupt, remaining);
    const healthy_path = try std.fs.path.join(allocator, &.{ dir, "miyu-storage", "healthy.json" });
    defer allocator.free(healthy_path);
    const healthy = try std.Io.Dir.cwd().readFileAlloc(io, healthy_path, allocator, .limited(1024 * 1024));
    defer allocator.free(healthy);
    try testing.expect(std.mem.indexOf(u8, healthy, "\"value\":7") != null);
}

test "Lua storage unreadable bucket reports an error and is not overwritten" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    // A directory at the bucket path cannot be read as a file; it used to be
    // treated as a missing bucket and replaced by an auto-flush.
    try tmp.dir.createDirPath(io, "miyu-storage/broken.json");
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    {
        var script = try Script.initWithScriptPath(&core, dir);
        defer script.deinit();
        try expectLua(
            &script,
            "local ok, err = pcall(function() return storage:getBucket('broken') end)\n" ++
                "assert(not ok and tostring(err):find('failed to read', 1, true))\n" ++
                "assert(not pcall(function() return storage:getBucket('broken') end))\n" ++
                "local good = assert(storage:getBucket('healthy'))\n" ++
                "good.value = 7\n",
            "storage_unreadable",
        );
    }
    const broken_path = try std.fs.path.join(allocator, &.{ dir, "miyu-storage", "broken.json" });
    defer allocator.free(broken_path);
    const stat = try std.Io.Dir.cwd().statFile(io, broken_path, .{});
    try testing.expect(stat.kind == .directory);
    const healthy_path = try std.fs.path.join(allocator, &.{ dir, "miyu-storage", "healthy.json" });
    defer allocator.free(healthy_path);
    const healthy = try std.Io.Dir.cwd().readFileAlloc(io, healthy_path, allocator, .limited(1024 * 1024));
    defer allocator.free(healthy);
    try testing.expect(std.mem.indexOf(u8, healthy, "\"value\":7") != null);
}

test "Lua storage works in memory without a script directory and writes no files" {
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    try testing.expectError(error.FileNotFound, cwd.statFile(io, "miyu-storage", .{}));
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    {
        var script = try Script.init(&core);
        defer script.deinit();
        try testing.expect(script.scriptDir() == null);
        try expectLua(
            &script,
            "local b = assert(storage:getBucket('memory'))\n" ++
                "b.value = 41\n" ++
                "b:setStr('str', 'ok')\n" ++
                "assert(b:flush() == true)\n" ++
                "assert(storage:flushAll() == true)\n" ++
                "local again = assert(storage:getBucket('memory'))\n" ++
                "assert(again == b and again.value == 41 and again.str == 'ok')\n" ++
                "assert(storage:getBucket('../escape') == nil)\n" ++
                "assert(b:get('missing') == nil)\n",
            "memory_storage",
        );
    }
    // No script directory: nothing reached the working directory.
    try testing.expectError(error.FileNotFound, cwd.statFile(io, "miyu-storage", .{}));
    // In-memory values do not survive into a new Script.
    {
        var script = try Script.init(&core);
        defer script.deinit();
        try expectLua(
            &script,
            "local b = assert(storage:getBucket('memory'))\n" ++
                "assert(b.value == nil and b.str == nil)\n",
            "memory_storage_fresh",
        );
    }
}

test "Lua setScriptPath does not duplicate package.path entries" {
    var rom: [0x200]u8 = @splat(0);
    var core = try Core.init(.gba, &rom);
    var script = try Script.init(&core);
    defer script.deinit();
    try script.setScriptPath("scripts");
    try script.setScriptPath("scripts");
    try expectLua(
        &script,
        "local entry = 'scripts/?.lua'\n" ++
            "local count = 0\n" ++
            "for part in string.gmatch(package.path, '[^;]+') do\n" ++
            "    if part == entry then count = count + 1 end\n" ++
            "end\n" ++
            "assert(count == 1, 'duplicate package.path entry: ' .. package.path)\n",
        "script_path_dedupe",
    );
}
