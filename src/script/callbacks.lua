-- Miyu Lua callback manager installed by src/script/host.zig.
-- The Zig host dispatches named events (`frame`, `reset`, `start`,
-- `keysRead`, `rumble`, `savedataUpdated`, ...) and forwards callback
-- arguments. Callbacks are kept in registration-order buckets and removed
-- by id.
callbacks = { _groups = {}, _next = 1 }
function callbacks:add(name, fn)
    assert(type(name) == "string", "callback name must be a string")
    assert(type(fn) == "function", "callback must be a function")
    local id = self._next
    self._next = id + 1
    local group = self._groups[name]
    if not group then
        group = {}; self._groups[name] = group
    end
    group[id] = fn
    return id
end

function callbacks:oneshot(name, fn)
    local id
    id = self:add(name, function(...)
        self:remove(id)
        return fn(...)
    end)
    return id
end

function callbacks:remove(id)
    for _, group in pairs(self._groups) do group[id] = nil end
end

function callbacks:dispatch(name, ...)
    local group = self._groups[name]
    if not group then return end
    local ids = {}
    for id in pairs(group) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do
        local fn = group[id]
        if fn then
            local ok, err = pcall(fn, ...)
            if not ok then
                local message = "Lua callback error: " .. tostring(err) .. "\n"
                -- Errors belong on stderr; stdout is reserved for host output (and
                -- for the structured test runner protocol).
                if io and io.stderr then
                    io.stderr:write(message)
                    io.stderr:flush()
                else
                    print(message)
                end
            end
        end
    end
end

function __miyu_dispatch_event(name, ...)
    callbacks:dispatch(name, ...)
end

function __miyu_frame_hook()
    callbacks:dispatch("frame")
    local f = on_frame
    if type(f) == "function" then f() end
end
