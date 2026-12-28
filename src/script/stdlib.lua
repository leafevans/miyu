-- SPDX-License-Identifier: MPL-2.0
-- Miyu Lua standard library shim installed by src/script/host.zig.
-- Provides the exported C constants, system metadata, util helpers and a
-- lightweight console shim; `storage` lives in storage.lua. Canvas/image/
-- input/socket/debugger objects are intentionally not implemented here.

C = {
    PLATFORM = { NONE = -1, GBA = 0, GB = 1 },
    CHECKSUM = { CRC32 = 0, MD5 = 1, SHA1 = 2 },
    SAVESTATE = { SCREENSHOT = 1, SAVEDATA = 2, CHEATS = 4, RTC = 8, METADATA = 16, ALL = 31 },
    GBA_KEY = {
        A = 0,
        B = 1,
        SELECT = 2,
        START = 3,
        RIGHT = 4,
        LEFT = 5,
        UP = 6,
        DOWN = 7,
        R = 8,
        L = 9,
    },
    GB_KEY = {
        A = 0,
        B = 1,
        SELECT = 2,
        START = 3,
        RIGHT = 4,
        LEFT = 5,
        UP = 6,
        DOWN = 7,
    },
}

system = {
    version = "0.0.0",
    program = "Miyu",
    branch = "",
    commit = "",
    revision = -1,
}

-- Configures the directory of the running script: it is prepended to
-- `package.path` so `require('helper')` finds sibling modules, and the
-- storage shim places bucket files under `<dir>/miyu-storage/`.
-- Called by Script.setScriptPath / Script.initWithScriptPath.
__miyu_script_dir = nil
function __miyu_set_script_dir(dir)
    if type(dir) ~= "string" or dir == "" then
        return
    end
    dir = dir:gsub("\\", "/"):gsub("/+$", "")
    if dir == "" then
        dir = "/"
    end
    __miyu_script_dir = dir
    local entries = { dir .. "/?.lua", dir .. "/?/init.lua" }
    local previous = package.path or ""
    if previous ~= "" then
        -- Keep the existing search path but drop our own previous entries, so
        -- calling setScriptPath again never grows package.path.
        local start = 1
        while true do
            local semi = string.find(previous, ";", start, true)
            local part
            if semi then
                part = string.sub(previous, start, semi - 1)
            else
                part = string.sub(previous, start)
            end
            if part ~= entries[1] and part ~= entries[2] then
                entries[#entries + 1] = part
            end
            if not semi then
                break
            end
            start = semi + 1
        end
    end
    package.path = table.concat(entries, ";")
end

util = {}

-- Compile a list of bit indices into a bitmask, ignoring values that are not
-- integers in 0..63.
function util.makeBitmask(bits)
    local mask = 0
    if type(bits) ~= "table" then
        return mask
    end
    for _, raw in ipairs(bits) do
        local bit = raw
        if type(bit) ~= "number" then
            bit = tonumber(bit)
        end
        if bit ~= nil then
            bit = math.tointeger(bit)
        end
        if bit and bit >= 0 and bit < 64 then
            mask = mask | (1 << bit)
        end
    end
    return mask
end

-- Expand a 64-bit bitmask into the ascending list of set bit indices.
function util.expandBitmask(mask)
    local value = mask
    if type(value) ~= "number" then
        value = tonumber(value)
    end
    if value ~= nil then
        value = math.tointeger(value)
    end
    local out = {}
    if not value then
        return out
    end
    for bit = 0, 63 do
        if value & (1 << bit) ~= 0 then
            out[#out + 1] = bit
        end
    end
    return out
end

-- C-style division/remainder (truncate toward zero), used by the integer
-- geometry math in the negative cases.
local function cdiv(a, b)
    local q = a // b
    if a % b ~= 0 and ((a < 0) ~= (b < 0)) then
        q = q + 1
    end
    return q
end

local function cmod(a, b)
    return a - cdiv(a, b) * b
end

local Rectangle = {}
Rectangle.__index = Rectangle

local Size = {}
Size.__index = Size

function Rectangle:copy()
    return setmetatable({ x = self.x, y = self.y, width = self.width, height = self.height }, Rectangle)
end

function Rectangle:union(other)
    local x0 = math.min(self.x, other.x)
    local y0 = math.min(self.y, other.y)
    local x1 = math.max(self.x + self.width, other.x + other.width)
    local y1 = math.max(self.y + self.height, other.y + other.height)
    self.x = x0
    self.y = y0
    self.width = x1 - x0
    self.height = y1 - y0
end

function Rectangle:intersection(other)
    if self == other then
        return true
    end
    local x0 = math.max(self.x, other.x)
    local y0 = math.max(self.y, other.y)
    local x1 = math.min(self.x + self.width, other.x + other.width)
    local y1 = math.min(self.y + self.height, other.y + other.height)
    if x0 >= x1 or y0 >= y1 then
        return false
    end
    self.x = x0
    self.y = y0
    self.width = x1 - x0
    self.height = y1 - y0
    return true
end

function Rectangle:center(other)
    other.x = self.x + cdiv(self.width - other.width, 2)
    other.y = self.y + cdiv(self.height - other.height, 2)
end

function Rectangle:size()
    return setmetatable({ width = self.width, height = self.height }, Size)
end

function Size:copy()
    return setmetatable({ width = self.width, height = self.height }, Size)
end

function util.newRectangle(x, y, width, height)
    return setmetatable({ x = x or 0, y = y or 0, width = width or 0, height = height or 0 }, Rectangle)
end

function util.newSize(width, height)
    return setmetatable({ width = width or 0, height = height or 0 }, Size)
end

-- Lightweight console: log goes to stdout, warn/error go to stderr. Both
-- colon (`console:log(msg)`) and dot (`console.log(msg)`) calls work.
console = {}

local function console_message(self, ...)
    local parts = {}
    if self ~= console then
        parts[#parts + 1] = tostring(self)
    end
    local n = select("#", ...)
    for i = 1, n do
        parts[#parts + 1] = tostring((select(i, ...)))
    end
    return table.concat(parts, "\t")
end

function console:log(...)
    print(console_message(self, ...))
end

local function stderr_print(text)
    local stream = io.stderr
    if stream and stream.write then
        stream:write(text .. "\n")
        if stream.flush then
            stream:flush()
        end
    end
end

function console:warn(...)
    stderr_print(console_message(self, ...))
end

function console:error(...)
    stderr_print(console_message(self, ...))
end

-- Minimal in-memory TextBuffer: 80x24 by default, lines are arrays of
-- UTF-8 characters, and the cursor uses 0-based columns/rows. Rows scroll off
-- the top when the cursor moves past the configured height.
local TextBuffer = {}
TextBuffer.__index = TextBuffer

local function tb_ensure(self, y)
    local lines = self._lines
    while #lines <= y do
        lines[#lines + 1] = {}
    end
end

local function tb_trim(self)
    local lines = self._lines
    local limit = self._rows
    if limit > 0 then
        while #lines > limit do
            table.remove(lines, 1)
            if self._y > 0 then
                self._y = self._y - 1
            end
        end
    end
end

function TextBuffer:getX()
    return self._x
end

function TextBuffer:getY()
    return self._y
end

function TextBuffer:cols()
    return self._cols
end

function TextBuffer:rows()
    return self._rows
end

function TextBuffer:clear()
    self._lines = {}
    self._x = 0
    self._y = 0
end

function TextBuffer:setName(name)
    self._name = tostring(name or "")
end

function TextBuffer:setSize(cols, rows)
    cols = math.max(0, math.floor(tonumber(cols) or 0))
    rows = math.max(0, math.floor(tonumber(rows) or 0))
    if cols > 500 then
        cols = 500
    end
    if rows > 10000 then
        rows = 10000
    end
    self._cols = cols
    self._rows = rows
    local lines = self._lines
    if rows > 0 and #lines > rows then
        local drop = #lines - rows
        for _ = 1, drop do
            table.remove(lines, 1)
        end
        self._y = math.max(self._y - drop, 0)
    end
    if cols > 0 then
        for i, line in ipairs(lines) do
            while #line > cols do
                table.remove(line)
            end
            lines[i] = line
        end
    end
    if rows > 0 and self._y >= rows then
        self._y = rows - 1
    end
    if cols > 0 and self._x >= cols then
        self._x = cols - 1
    end
end

function TextBuffer:moveCursor(x, y)
    x = math.floor(tonumber(x) or 0)
    y = math.floor(tonumber(y) or 0)
    if x < 0 then x = 0 end
    if y < 0 then y = 0 end
    if self._cols > 0 and x >= self._cols then
        x = self._cols - 1
    end
    if self._rows > 0 and y >= self._rows then
        y = self._rows - 1
    end
    tb_ensure(self, y)
    local line = self._lines[y + 1]
    while #line < x do
        line[#line + 1] = " "
    end
    self._x = x
    self._y = y
end

function TextBuffer:advance(adv)
    adv = math.floor(tonumber(adv) or 0)
    local cols = self._cols
    local x = self._x + adv
    local y = self._y
    if cols > 0 then
        if x > 0 then
            y = y + x // cols
            x = x % cols
        elseif x < 0 then
            y = y + cdiv(x - cols + 1, cols)
            x = cmod(x, cols)
            if x ~= 0 then
                x = x + cols
            end
        end
    else
        x = 0
    end
    self:moveCursor(x, y)
end

function TextBuffer:_newline()
    local y = self._y + 1
    tb_ensure(self, y)
    self._y = y
    self._x = 0
    tb_trim(self)
end

function TextBuffer:_put(ch)
    local y = self._y
    tb_ensure(self, y)
    local line = self._lines[y + 1]
    local x = self._x
    while #line < x do
        line[#line + 1] = " "
    end
    line[x + 1] = ch
end

function TextBuffer:print(text)
    if text == nil then
        return
    end
    text = tostring(text)
    local cols = self._cols
    for _, code in utf8.codes(text) do
        local ch = utf8.char(code)
        if ch == "\n" then
            self:_newline()
        elseif ch == "\r" then
            self._x = 0
        elseif ch == "\t" then
            local next_stop = self._x + (4 - self._x % 4)
            if cols > 0 and next_stop >= cols then
                self:_newline()
            else
                self._x = next_stop
            end
        else
            if cols > 0 and self._x >= cols then
                self:_newline()
            end
            self:_put(ch)
            self._x = self._x + 1
        end
    end
end

function console.createBuffer(self, name)
    if self ~= console then
        name = self
    end
    return setmetatable({
        _name = tostring(name or "Untitled buffer"),
        _cols = 80,
        _rows = 24,
        _x = 0,
        _y = 0,
        _lines = {},
    }, TextBuffer)
end
