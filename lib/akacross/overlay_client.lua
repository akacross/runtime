-- Only numbers and strings cross MoonLoader's Lua states. SHIPS: the host
-- this module import()s, read from the source by the manifest generator.
local SHIPS = { 'akacross/overlay_host.lua' } -- luacheck: ignore
local M = {_VERSION = '0.2.9'}
-- lib or lib64 (akacross.platform; an install without it is 32-bit)
local LIB do
    local ok, p = pcall(require, 'akacross.platform')
    LIB = ok and type(p) == 'table' and p.LIB or 'lib'
end
local okProtocol, protocol = pcall(require, 'akacross.host_protocol')
-- the host protocol these calls belong to (akacross.host_protocol)
M.PROTOCOL = 1
-- The default `log`: the script's logger (akacross.log), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('overlays').line or print
end
M.HOST = 'akacross.overlay_host'
-- With a terminate watch, a connected host is looked up again only this often
-- (seconds): script.find makes a new object a call.
M.VERIFY = 1

-- Every client in this state, told when a script terminates (weak: a dropped
-- client is not kept alive). The default watch, for clients without env.watch.
local watchers = setmetatable({}, {__mode = 'k'})
local watching = type(addEventHandler) == 'function'
    and pcall(addEventHandler, 'onScriptTerminate', function(scr)
        local id = scr and scr.id
        for fn in pairs(watchers) do fn(id) end
    end)
local function defaultWatch(fn)
    if not watching then return false end
    watchers[fn] = true
    return true
end

-- The host each script's last window frame is stuck on (script id -> host id):
-- the host keeps one frame per script, whichever client presented it.
local frameStuck = {}
-- The host that took each script's last present (script id -> host id).
local presentedOn = {}
-- An unchanged window is declared again this often (seconds) all the same.
M.REDECLARE = 1

-- The flat wire format overlay_queue parses (its comment has the grammar):
-- cheaper than JSON on both sides. Only a host with `patch` reads it.
local parts, concat, tostring = {}, table.concat, tostring
local function put(n, c)
    local a = c.args
    parts[n + 1], parts[n + 2], parts[n + 5] = c.op, c.layer or 0, #a
    parts[n + 3] = c.align == nil and '' or c.align
    parts[n + 4] = c.tag == nil and '' or c.tag
    n = n + 5
    for j = 1, #a do
        local v = a[j]
        local t = type(v)
        n = n + 1
        if t == 'string' then parts[n] = '#' .. #v .. '#' .. v
        elseif t == 'table' then
            parts[n] = '@' .. #v[1] .. '@' .. v[1]
            parts[n + 1], parts[n + 2] = v[2], v[3]
            n = n + 2
        else parts[n] = v end
    end
    return n
end
local function flat(n)
    for k = #parts, n + 1, -1 do parts[k] = nil end
    return concat(parts, ',')
end
--- encodeFlat(commands) -> the list; encodeFlat(commands, indices, n) -> a
--- patch of the `n` commands at `indices`.
function M.encodeFlat(commands, indices, count)
    local n = 0
    if indices then
        for k = 1, count do
            local i = indices[k]
            n = n + 1
            parts[n] = i
            n = put(n, commands[i])
        end
    else
        for i = 1, #commands do n = put(n, commands[i]) end
    end
    return flat(n)
end

function M.new(name, priority, env)
    env = env or {}
    local owner = env.owner
    local find = env.find or function() return script.find(M.HOST) end
    local clock = env.clock or os.clock
    -- the game's frame counter (CTimer::m_FrameCounter): 32-bit gta_sa.exe only;
    -- no 64-bit script reaches the host anyway (no import across states there)
    local frame = env.frame or function()
        if LIB ~= 'lib' then return 0 end
        return require('memory').getuint32(0xB7CB4C)
    end
    local encode = env.encode or encodeJson
    local connect = env.connect or function()
        if LIB ~= 'lib' then error('no shared renderer on 64-bit', 0) end
        return import(getWorkingDirectory() .. '\\' .. LIB .. '\\akacross\\overlay_host.lua')
    end
    local log = env.log or DEFAULT_LOG
    -- watch(fn) -> true when fn(id) will be called as any script terminates.
    -- A client given its own find and no watch looks the host up every call.
    local watch = env.watch or (env.find == nil and defaultWatch or nil)
    local reported = false
    local function failed(reason)
        if not reported then
            log('[overlays] ' .. name .. ': drawing locally; central renderer unavailable: ' .. tostring(reason))
            reported = true
        end
    end
    local api, hostId, retry, verifyAt = nil, nil, 0, -math.huge
    -- stuckOn: the host this stream is stuck on. Asking again changes nothing
    -- there (frameStuck is the same for the script's window frame).
    local sticky, stuckOn = false, nil
    local client = {}

    -- The host terminating drops its proxy before anything can call through it.
    local function onTerminate(id)
        if hostId ~= nil and id == hostId then api, hostId = nil, nil end
    end
    local watched = watch ~= nil and watch(onTerminate) == true
    client._onTerminate = onTerminate   -- held: the default watch is weak

    function client:ready()
        if not owner then
            if type(thisScript) ~= 'function' then return false end
            owner = thisScript()
        end
        if api and watched and clock() < verifyAt then return true end
        local host = find()
        if api and host and host.id == hostId then
            verifyAt = clock() + M.VERIFY
            return true
        end
        api, hostId = nil, nil
        if clock() < retry then return false end
        retry = clock() + 2
        local ok, found, reason = pcall(connect)
        host = find()
        if ok and found and host then
            local fits, why = true, nil
            if okProtocol then fits, why = protocol.check(found, M.PROTOCOL) end
            if fits then
                api, hostId = found, host.id
                verifyAt = clock() + M.VERIFY
                return true
            end
            reason = why
        end
        failed(ok and (reason or 'owner script not running') or found)
        return false
    end

    --- keep([checked]) -> true when the host holds this stream's last submission
    --- for this frame too. False (no host, an old host, nothing to keep): submit.
    --- `checked`: ready() was true just before, with nothing run in between, so
    --- the host is not looked up again (script.find makes a new object a call).
    function client:keep(checked)
        if not (checked and api) and not self:ready() then return false end
        local fn = api.keep
        if type(fn) ~= 'function' then return false end
        local ok, result = pcall(fn, owner.id, owner.path, name, frame())
        return ok and result == true
    end

    --- hold() -> true when the host paints this script's last window frame again
    --- (mimgui HOLD). False: render.
    function client:hold()
        if not self:ready() then return false end
        if frameStuck[owner.id] == hostId then return true end
        local fn = api.hold
        if type(fn) ~= 'function' then return false end
        local ok, result = pcall(fn, owner.id, owner.path)
        return ok and result == true
    end

    --- stick() -> true when the host paints this script's last window frame on
    --- every frame until the next present or release() (mimgui SLEEP). False:
    --- no host, or one too old: hold() on every frame instead.
    function client:stick()
        if not self:ready() then return false end
        if frameStuck[owner.id] == hostId then return true end
        local fn = api.stick
        if type(fn) ~= 'function' then return false end
        local ok, result = pcall(fn, owner.id, owner.path)
        frameStuck[owner.id] = ok and result == true and hostId or nil
        return frameStuck[owner.id] ~= nil
    end

    --- stickStream() -> true when the host paints this stream's last packet
    --- until releaseStream(), newer ones replacing it. False: keep() per frame.
    function client:stickStream()
        if not self:ready() then return false end
        if stuckOn == hostId then return true end
        local fn = api.stickStream
        if type(fn) ~= 'function' then return false end
        local ok, result = pcall(fn, owner.id, owner.path, name)
        stuckOn = ok and result == true and hostId or nil
        return stuckOn ~= nil
    end

    --- releaseStream(): nothing to draw; the host drops this stream now.
    function client:releaseStream()
        stuckOn = nil
        if not self:ready() then return false end
        local fn = api.releaseStream
        if type(fn) ~= 'function' then return false end
        local ok, result = pcall(fn, owner.id, owner.path, name)
        return ok and result == true
    end

    --- release(): nothing to show; the host stops painting the last frame.
    function client:release()
        if owner then frameStuck[owner.id] = nil end
        if not self:ready() then return false end
        local fn = api.release
        if type(fn) ~= 'function' then return false end
        local ok, result = pcall(fn, owner.id, owner.path)
        return ok and result == true
    end

    -- send(backend, commands) -> accepted, every frame: commands equal to the
    -- last accepted ones (every argument compared) become keep(), a list with
    -- some commands changed a patch(), anything else a full submit. /perf rows
    -- per stream: ui:<name>/kept, /sent, and /changed <command> naming what
    -- made a frame different.
    local lastSent, lastBackend
    local perfModule, perfKeys

    --- The list send() compares the next one against: a caller reusing command
    --- tables must not write into it.
    function client:last() return lastSent end

    --- sticky(on): a producer that calls releaseStream() whenever it stops
    --- sending lets send() stick an unchanged stream once instead of keeping it
    --- on every frame (/perf row ui:<name>/stuck).
    function client:sticky(on)
        sticky = on == true
        if not sticky and stuckOn then self:releaseStream() end
    end

    local function sameArg(a, b)
        if a == b then return true end
        if type(a) ~= 'table' or type(b) ~= 'table' or #a ~= #b then return false end
        for i = 1, #a do
            if a[i] ~= b[i] then return false end
        end
        return true
    end

    local function differs(x, y)
        if x.op ~= y.op or x.layer ~= y.layer or x.align ~= y.align or x.tag ~= y.tag then
            return 'op/layer'
        end
        local ax, ay = x.args, y.args
        if #ax ~= #ay then return 'args' end
        for j = 1, #ay do
            if not sameArg(ax[j], ay[j]) then return j end
        end
        return nil
    end

    local function firstChange(a, b)
        if not a then return 'first frame' end
        if #a ~= #b then return ('count %d -> %d'):format(#a, #b) end
        for i = 1, #b do
            local why = differs(a[i], b[i])
            if why then return ('%s#%d %s'):format(tostring(b[i].op), i, type(why) == 'number' and ('arg ' .. why) or why) end
        end
        return 'unchanged'
    end

    -- changes(a, b) -> how many commands differ, their indices in `changed`;
    -- nil when the counts differ.
    local changed = {}
    local function changes(a, b)
        if #a ~= #b then return nil end
        local n = 0
        for i = 1, #b do
            if differs(a[i], b[i]) then n = n + 1; changed[n] = i end
        end
        return n
    end

    local function row(suffix, t0, m0)
        local key = perfKeys[suffix]
        if not key then key = ('ui:%s/%s'):format(name, suffix); perfKeys[suffix] = key end
        perfModule.finish(key, t0, m0, true)
    end

    function client:send(backend, commands)
        if perfModule == nil then
            local ok, p = pcall(require, 'akacross.perf')
            perfModule, perfKeys = ok and type(p) == 'table' and p or false, {}
        end
        local t0, m0
        if perfModule and perfModule.on then t0, m0 = perfModule.begin() end
        local n = lastSent and lastBackend == backend and changes(lastSent, commands) or nil
        if n == 0 then
            if stuckOn and self:ready() and hostId == stuckOn then
                if t0 then row('stuck', t0, m0) end
                return true
            end
            stuckOn = nil
            local stuck = sticky and self:stickStream()
            if stuck or self:keep() then
                if stuck then stuckOn = hostId end
                if t0 then row('kept', t0, m0) end
                return true
            end
        end
        if t0 then
            local t1, m1 = perfModule.begin()
            row('changed ' .. firstChange(lastBackend == backend and lastSent or nil, commands), t1, m1)
        end
        if (n and n > 0 and n < #commands and self:patch(backend, commands, n))
           or self:submit(backend, commands) then
            lastSent, lastBackend = commands, backend
            if t0 then row('sent', t0, m0) end
            return true
        end
        lastSent, stuckOn = nil, nil
        return false
    end

    -- Each accepted packet is numbered, so the host can tell whether a patch's
    -- base is the packet it holds.
    local seq = 0

    function client:submit(backend, commands)
        if not self:ready() then return false end
        local ok, result = pcall(function()
            local data = type(api.patch) == 'function' and M.encodeFlat(commands) or encode(commands)
            return api.submit(owner.id, owner.path, name, frame(), priority or 0,
                backend, data, seq + 1)
        end)
        if not ok or result ~= true then
            api, hostId = nil, nil
            retry = clock() + 2
            failed(ok and 'submission rejected' or result)
            return false
        end
        seq = seq + 1
        reported = false
        return true
    end

    -- patch(backend, commands, n) -> true when the host took the `n` commands
    -- listed in `changed` as changes to the last packet. False (an older host,
    -- a base it no longer holds): submit in full.
    function client:patch(backend, commands, n)
        if not self:ready() or type(api.patch) ~= 'function' then return false end
        local ok, data = pcall(M.encodeFlat, commands, changed, n)
        if not ok then return false end
        local result
        ok, result = pcall(api.patch, owner.id, owner.path, name, frame(), priority or 0,
            backend, seq, seq + 1, data)
        if not ok or result ~= true then return false end
        seq = seq + 1
        return true
    end
    -- Window layering: windows draw themselves; the host only arbitrates (see
    -- akacross.overlay_windows). declare(stream, layer, rect, visible), rect
    -- {x, y, w, h}; visible = false the frame it closes retires it at once.
    local NO_RECT = {x = 0, y = 0, w = 0, h = 0}
    -- What the host was last told per stream. A host whose presents renew the
    -- declarations (presentRenews) is told again only what changed, while it
    -- takes this script's frames.
    local declared = {}
    function client:declare(stream, layer, rect, visible)
        if not self:ready() then return false end
        local r = rect or NO_RECT
        local v = visible and 1 or 0
        local d, now = declared[stream], clock()
        if d and d.host == hostId and d.layer == layer and d.v == v
           and d.x == r.x and d.y == r.y and d.w == r.w and d.h == r.h
           and now >= d.at and now - d.at < M.REDECLARE
           and presentedOn[owner.id] == hostId and type(api.presentRenews) == 'function' then
            return true
        end
        local ok, result = pcall(api.declare, owner.id, owner.path, stream, frame(), layer,
            r.x, r.y, r.w, r.h, v)
        if not ok or result ~= true then
            declared[stream] = nil
            api, hostId = nil, nil
            retry = clock() + 2
            failed(ok and 'declaration rejected' or result)
            return false
        end
        if not d then d = {}; declared[stream] = d end
        d.host, d.layer, d.v, d.at = hostId, layer, v, now
        d.x, d.y, d.w, d.h = r.x, r.y, r.w, r.h
        return true
    end

    --- The stream on top of this window, or nil when clear. No host: nil
    --- (drawing is the safe failure).
    function client:occluder(stream)
        if not self:ready() then return nil end
        local ok, result = pcall(function()
            return api.occluder(owner.id, stream, frame())
        end)
        if not ok or type(result) ~= 'string' or result == '' then return nil end
        return result
    end

    --- Hand this script's finished frame to the host. `ptr` is an ImDrawData*
    --- as an integer, valid for this present only.
    function client:present(layer, ptr, imguiVersion)
        if owner then frameStuck[owner.id] = nil end   -- a new frame replaces the stuck one
        if not api then
            if owner then presentedOn[owner.id] = nil end
            return false
        end
        local ok, result = pcall(api.present, owner.id, owner.path, layer, ptr, imguiVersion)
        presentedOn[owner.id] = ok and result == true and hostId or nil
        return ok and result == true
    end

    --- Was this stream the window clicked at (x, y)? Only the host knows. ->
    --- the raise number it assigned, or nil if another script won.
    function client:focusAt(stream, x, y)
        if not api then return nil end
        local ok, result = pcall(function()
            return api.focusAt(owner.id, owner.path, stream, x, y)
        end)
        if not ok or type(result) ~= 'number' or result <= 0 then return nil end
        return result
    end

    --- Bring this stream's script forward (opened or focused by code). -> the
    --- raise number, or nil with an older host.
    function client:raise(stream)
        if not api or type(api.raise) ~= 'function' then return nil end
        local ok, result = pcall(api.raise, owner.id, owner.path, stream)
        if not ok or type(result) ~= 'number' or result <= 0 then return nil end
        return result
    end

    --- Is another script's window on top at client point (x, y)? False without
    --- a host (delivering input is the safe failure).
    -- (Asked by the mouse gate on every frame a pointer is up: the export is
    -- called through pcall directly, with no closure per call.)
    function client:coveredAt(x, y)
        if not api or type(api.coveredAt) ~= 'function' then return false end
        local ok, result = pcall(api.coveredAt, owner.id, owner.path, x, y)
        return ok and result == true
    end

    -- The shared toast stack: report "id:room,..." and get "id:offset,..." back;
    -- nil without a host that has it (stack locally). An empty report retires
    -- this script.
    function client:toasts(corner, report)
        if not self:ready() or type(api.toasts) ~= 'function' then return nil end
        local ok, result = pcall(api.toasts, owner.id, owner.path, corner, report)
        if not ok then
            api, hostId = nil, nil
            retry = clock() + 2
            failed(result)
            return nil
        end
        return type(result) == 'string' and result or nil
    end

    --- Whether the connected host has this export: the host is a separate
    --- script and can be older than this file until the game restarts.
    function client:supports(export)
        return api ~= nil and type(api[export]) == 'function'
    end

    --- The widths the host drew this stream's tagged text at ({tag = px}), or
    --- nil (overlay_painter).
    function client:widths(stream)
        if not api or type(api.widths) ~= 'function' then return nil end
        local ok, result = pcall(api.widths, owner.id, owner.path, stream)
        if not ok or type(result) ~= 'string' then return nil end
        local out = {}
        for tag, width in result:gmatch('([^:,]+):([^,]+)') do
            out[tonumber(tag) or tag] = tonumber(width)
        end
        return out
    end

    --- True once the host is reachable, without forcing a connect attempt.
    function client:connected() return api ~= nil end

    return client
end
return M
