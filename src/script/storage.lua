-- SPDX-License-Identifier: MPL-2.0
-- Persistent script storage shim installed by src/script/host.zig.
--
-- `storage:getBucket(name)` returns a bucket object whose properties map to
-- persistent values. Stored values are booleans, numbers, strings and nested
-- tables/lists (assigning nil removes a key), persisted as JSON under
-- `<script dir>/miyu-storage/<name>.json`.
-- Bucket names are restricted to [A-Za-z0-9_-] so a script cannot escape the
-- storage directory. When the Script has no script directory (plain
-- `Script.init`), buckets work in memory only and no files are written.
-- Auto-flush is on by default; `Script.deinit` also flushes every open bucket.

storage = { _buckets = {} }

local function valid_bucket_name(name)
    if type(name) ~= "string" then
        return false
    end
    if #name == 0 or #name > 64 then
        return false
    end
    return name:match("^[A-Za-z0-9_%-]+$") ~= nil
end

-- JSON encoding/decoding -----------------------------------------------------

local function encode_string(s)
    local out = { string.char(34) }
    for i = 1, #s do
        local byte = string.byte(s, i)
        if byte == 34 then
            out[#out + 1] = string.char(92, 34)
        elseif byte == 92 then
            out[#out + 1] = string.char(92, 92)
        elseif byte == 10 then
            out[#out + 1] = string.char(92, 110)
        elseif byte == 13 then
            out[#out + 1] = string.char(92, 114)
        elseif byte == 9 then
            out[#out + 1] = string.char(92, 116)
        elseif byte == 8 then
            out[#out + 1] = string.char(92, 98)
        elseif byte == 12 then
            out[#out + 1] = string.char(92, 102)
        elseif byte < 32 then
            out[#out + 1] = string.char(92) .. "u" .. string.format("%04x", byte)
        else
            out[#out + 1] = string.char(byte)
        end
    end
    out[#out + 1] = string.char(34)
    return table.concat(out)
end

local function is_array(t)
    local count = 0
    for k in pairs(t) do
        if math.type(k) ~= "integer" or k < 1 then
            return false
        end
        count = count + 1
    end
    if count == 0 then
        return false
    end
    for i = 1, count do
        if t[i] == nil then
            return false
        end
    end
    return true
end

local function check_value(value, seen, depth)
    local kind = type(value)
    if kind == "boolean" or kind == "string" then
        return
    elseif kind == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            error("storage: cannot store a non-finite number", 3)
        end
        return
    elseif kind == "table" then
        if seen[value] then
            error("storage: cannot store a cyclic table", 3)
        end
        if depth >= 64 then
            error("storage: table is nested too deeply", 3)
        end
        seen[value] = true
        for k, v in pairs(value) do
            local kt = type(k)
            if kt ~= "string" and kt ~= "number" then
                error("storage: table keys must be strings or integers", 3)
            end
            if kt == "number" and (k ~= k or k == math.huge or k == -math.huge) then
                error("storage: cannot store a non-finite number", 3)
            end
            check_value(v, seen, depth + 1)
        end
        seen[value] = nil
        return
    end
    error("storage: cannot store a value of type '" .. kind .. "'", 3)
end

local function encode_value(value, seen, depth)
    local kind = type(value)
    if kind == "boolean" then
        return value and "true" or "false"
    elseif kind == "number" then
        if math.type(value) == "integer" then
            return string.format("%d", value)
        end
        local text = string.format("%.17g", value)
        if not text:find("[%.eE]") then
            text = text .. ".0"
        end
        return text
    elseif kind == "string" then
        return encode_string(value)
    elseif kind == "table" then
        if seen[value] then
            error("storage: cannot store a cyclic table", 3)
        end
        seen[value] = true
        local parts = {}
        if is_array(value) then
            for i = 1, #value do
                parts[#parts + 1] = encode_value(value[i], seen, depth + 1)
            end
            seen[value] = nil
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local keys = {}
        for k in pairs(value) do
            keys[#keys + 1] = k
        end
        table.sort(keys, function(a, b)
            local sa, sb = tostring(a), tostring(b)
            if sa == sb then
                return type(a) == "number" and type(b) ~= "number"
            end
            return sa < sb
        end)
        for _, k in ipairs(keys) do
            if value[k] ~= nil then
                parts[#parts + 1] = encode_string(tostring(k)) .. ":" .. encode_value(value[k], seen, depth + 1)
            end
        end
        seen[value] = nil
        return "{" .. table.concat(parts, ",") .. "}"
    elseif kind == "nil" then
        return "null"
    end
    error("storage: cannot store a value of type '" .. kind .. "'", 3)
end

local function decode_json(text)
    local length = #text
    local pos = 1
    local function fail(message)
        error("storage: invalid JSON at byte " .. tostring(pos) .. ": " .. message, 0)
    end
    local function skip_space()
        while pos <= length do
            local c = text:sub(pos, pos)
            if c == " " or c == "\t" or c == "\n" or c == "\r" then
                pos = pos + 1
            else
                break
            end
        end
    end
    local parse_value
    local function parse_string()
        pos = pos + 1
        local out = {}
        while true do
            if pos > length then
                fail("unterminated string")
            end
            local c = text:sub(pos, pos)
            if c == '"' then
                pos = pos + 1
                break
            elseif c == "\\" then
                pos = pos + 1
                local e = text:sub(pos, pos)
                if e == '"' or e == "/" or e == "\\" then
                    out[#out + 1] = e
                    pos = pos + 1
                elseif e == "b" then
                    out[#out + 1] = string.char(8)
                    pos = pos + 1
                elseif e == "f" then
                    out[#out + 1] = string.char(12)
                    pos = pos + 1
                elseif e == "n" then
                    out[#out + 1] = string.char(10)
                    pos = pos + 1
                elseif e == "r" then
                    out[#out + 1] = string.char(13)
                    pos = pos + 1
                elseif e == "t" then
                    out[#out + 1] = string.char(9)
                    pos = pos + 1
                elseif e == "u" then
                    local hex = text:sub(pos + 1, pos + 4)
                    if not hex:match("^%x%x%x%x$") then
                        fail("bad unicode escape")
                    end
                    local code = tonumber(hex, 16)
                    pos = pos + 5
                    if code >= 0xD800 and code <= 0xDBFF and text:sub(pos, pos + 1) == "\\u" then
                        local low = tonumber(text:sub(pos + 2, pos + 5), 16)
                        if low and low >= 0xDC00 and low <= 0xDFFF then
                            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                            pos = pos + 6
                        end
                    end
                    out[#out + 1] = utf8.char(code)
                else
                    fail("bad escape sequence")
                end
            else
                out[#out + 1] = c
                pos = pos + 1
            end
        end
        return table.concat(out)
    end
    local function parse_number()
        local _, finish = text:find("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
        if not finish then
            fail("bad number")
        end
        local literal = text:sub(pos, finish)
        local number = tonumber(literal)
        if number == nil then
            fail("bad number")
        end
        pos = finish + 1
        return number
    end
    local function parse_array()
        pos = pos + 1
        local out = {}
        skip_space()
        if text:sub(pos, pos) == "]" then
            pos = pos + 1
            return out
        end
        while true do
            skip_space()
            local value = parse_value()
            if value ~= nil then
                out[#out + 1] = value
            end
            skip_space()
            local c = text:sub(pos, pos)
            if c == "," then
                pos = pos + 1
            elseif c == "]" then
                pos = pos + 1
                break
            else
                fail("expected ',' or ']'")
            end
        end
        return out
    end
    local function parse_object()
        pos = pos + 1
        local out = {}
        skip_space()
        if text:sub(pos, pos) == "}" then
            pos = pos + 1
            return out
        end
        while true do
            skip_space()
            if text:sub(pos, pos) ~= '"' then
                fail("expected object key")
            end
            local key = parse_string()
            skip_space()
            if text:sub(pos, pos) ~= ":" then
                fail("expected ':'")
            end
            pos = pos + 1
            skip_space()
            local value = parse_value()
            if value ~= nil then
                out[key] = value
            end
            skip_space()
            local c = text:sub(pos, pos)
            if c == "," then
                pos = pos + 1
            elseif c == "}" then
                pos = pos + 1
                break
            else
                fail("expected ',' or '}'")
            end
        end
        return out
    end
    parse_value = function()
        skip_space()
        if pos > length then
            fail("unexpected end of input")
        end
        local c = text:sub(pos, pos)
        if c == "{" then
            return parse_object()
        elseif c == "[" then
            return parse_array()
        elseif c == '"' then
            return parse_string()
        elseif c == "t" then
            if text:sub(pos, pos + 3) ~= "true" then
                fail("bad literal")
            end
            pos = pos + 4
            return true
        elseif c == "f" then
            if text:sub(pos, pos + 4) ~= "false" then
                fail("bad literal")
            end
            pos = pos + 5
            return false
        elseif c == "n" then
            if text:sub(pos, pos + 3) ~= "null" then
                fail("bad literal")
            end
            pos = pos + 4
            return nil
        end
        return parse_number()
    end
    local result = parse_value()
    skip_space()
    if pos <= length then
        fail("trailing data")
    end
    return result
end

-- Buckets --------------------------------------------------------------------
-- Method names on a bucket (`get`, `set`, `flush`, `reload`, ...) take
-- precedence over stored keys with the same name, so those names are reserved
-- for methods and cannot be read back through property syntax; use
-- `bucket:get(name)` / `bucket:set(name, value)` for them.

local function new_bucket(name)
    local data = {}
    local auto_flush = true
    local bucket = {}
    local methods = {}

    local function flush()
        local ok, err = __miyu_storage_write(name, encode_value(data, {}, 0))
        if ok == nil then
            return true -- no script directory: memory-only, nothing to persist
        end
        if not ok then
            error("storage: failed to flush bucket '" .. name .. "': " .. tostring(err), 0)
        end
        return true
    end

    local function reload()
        local text, read_error = __miyu_storage_read(name)
        if text == nil then
            if read_error ~= nil then
                error("storage: failed to read bucket '" .. name .. "': " .. tostring(read_error), 0)
            end
            data = {}
            return true
        end
        local parsed = decode_json(text)
        if type(parsed) ~= "table" then
            error("storage: bucket file for '" .. name .. "' is not a JSON object", 0)
        end
        data = parsed
        return true
    end

    local function check_key(key)
        local kt = type(key)
        if kt ~= "string" and kt ~= "number" then
            error("storage: bucket keys must be strings or integers", 3)
        end
    end

    local function as_integer(value, what)
        local number = value
        if type(number) == "string" then
            number = tonumber(number)
        end
        local integer = type(number) == "number" and math.tointeger(number) or nil
        if integer == nil then
            error("storage: " .. what .. " expects an integer", 3)
        end
        return integer
    end

    function methods:get(key)
        check_key(key)
        return data[key]
    end

    function methods:set(key, value)
        check_key(key)
        if value == nil then
            data[key] = nil
        else
            check_value(value, {}, 0)
            data[key] = value
        end
        if auto_flush then
            flush()
        end
        return value
    end

    function methods:setSInt(key, value)
        return methods.set(self, key, as_integer(value, "setSInt"))
    end

    function methods:setUInt(key, value)
        local integer = as_integer(value, "setUInt")
        if integer < 0 then
            error("storage: setUInt expects a non-negative integer", 3)
        end
        return methods.set(self, key, integer)
    end

    function methods:setFloat(key, value)
        local number = type(value) == "number" and value or tonumber(value)
        if type(number) ~= "number" or number ~= number or number == math.huge or number == -math.huge then
            error("storage: setFloat expects a finite number", 3)
        end
        return methods.set(self, key, number + 0.0)
    end

    function methods:setBool(key, value)
        if type(value) ~= "boolean" then
            error("storage: setBool expects a boolean", 3)
        end
        return methods.set(self, key, value)
    end

    function methods:setStr(key, value)
        if type(value) ~= "string" then
            error("storage: setStr expects a string", 3)
        end
        return methods.set(self, key, value)
    end

    function methods:setList(key, value)
        if type(value) ~= "table" then
            error("storage: setList expects a table", 3)
        end
        return methods.set(self, key, value)
    end

    function methods:setTable(key, value)
        if type(value) ~= "table" then
            error("storage: setTable expects a table", 3)
        end
        return methods.set(self, key, value)
    end

    function methods:setVoid(key)
        return methods.set(self, key, nil)
    end

    function methods.flush()
        return flush()
    end

    function methods.reload()
        return reload()
    end

    function methods:enableAutoFlush(enabled)
        auto_flush = enabled and true or false
        return auto_flush
    end

    local mt = {
        __index = function(_, key)
            local method = methods[key]
            if method ~= nil then
                return method
            end
            return data[key]
        end,
        __newindex = function(_, key, value)
            check_key(key)
            if value == nil then
                data[key] = nil
            else
                check_value(value, {}, 0)
                data[key] = value
            end
            if auto_flush then
                flush()
            end
        end,
        __pairs = function()
            return pairs(data)
        end,
        __len = function()
            local count = 0
            for _ in pairs(data) do
                count = count + 1
            end
            return count
        end,
        __tostring = function()
            return "storage bucket '" .. name .. "'"
        end,
    }
    setmetatable(bucket, mt)
    return bucket
end

function storage:getBucket(name)
    if not valid_bucket_name(name) then
        return nil
    end
    local existing = self._buckets[name]
    if existing then
        return existing
    end
    local bucket = new_bucket(name)
    -- Reload before caching: a corrupt or unreadable bucket file raises here
    -- and must not leave an empty bucket cached, which would hide the error on
    -- the next getBucket call and let auto-flush overwrite the file.
    bucket:reload()
    self._buckets[name] = bucket
    return bucket
end

function storage:flushAll()
    for _, bucket in pairs(self._buckets) do
        bucket:flush()
    end
    return true
end

-- Called by Script.deinit before the Lua state is closed so buckets written
-- with auto-flush disabled still reach disk.
function __miyu_storage_flush_all()
    local ok, err = pcall(function()
        storage:flushAll()
    end)
    if not ok then
        if io and io.stderr then
            io.stderr:write("Lua storage flush error: " .. tostring(err) .. "\n")
            io.stderr:flush()
        end
    end
end
