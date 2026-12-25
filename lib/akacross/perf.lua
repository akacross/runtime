-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.perf - where this script's share of the frame goes. One per Lua
    state, loaded FIRST by the entry:

        do local ok, perf = pcall(require, 'akacross.perf')
           if ok then perf.setup{env = getfenv(1)} end end

    /perf (akacross.perf_host) switches every instrumented script at once;
    off, it costs a flag check per wait() and per handler call.

      thread  the slice from a wait() returning to the next wait() call in
              the same coroutine, keyed by the source line of that next
              wait() - which names the loop it belongs to.
      event   every handler registered through addEventHandler and every
              global handler (function onWindowMessage...), keyed by event
              and registering file; RPCs and packets also by id.
      ui      each akacross.window draw (inside onD3DPresent, so NESTED:
              shown under it and not added to the total).

    Time is QueryPerformanceCounter; allocation is the Lua heap delta across
    the section (net of GC inside it, so a floor). setup() replaces the env's
    wait and addEventHandler, so it must run before any library registers or
    caches them. Reports go to the host once a second as JSON.
]]

-- The host this module import()s, shipped with every mod requiring this file;
-- the manifest generator reads SHIPS from the source, so the path is a literal.
local SHIPS = { 'akacross/perf_host.lua' } -- luacheck: ignore

local M = {_VERSION = '0.2.7'}
-- lib or lib64 (akacross.platform; an install without it is 32-bit)
local LIB do
    local ok, p = pcall(require, 'akacross.platform')
    LIB = ok and type(p) == 'table' and p.LIB or 'lib'
end
local okProtocol, protocol = pcall(require, 'akacross.host_protocol')
-- the host protocol these calls belong to (akacross.host_protocol)
M.PROTOCOL = 1
M.HOST = 'akacross.perf_host'
M.FLAG = 'akacross_perf'          -- SAMPFUNCS global: 0 off, N > 0 = run N

local ffi = require('ffi')

-- ---------------------------------------------------------------- the clock
-- Private names (__asm__): autofps declares QueryPerformanceCounter with its
-- own types, and a clashing cdef would cost it the frame limiter.
local now do
    local ok = pcall(ffi.cdef, [[
        int __stdcall akacross_perf_qpc(int64_t *count) __asm__("QueryPerformanceCounter");
        int __stdcall akacross_perf_qpf(int64_t *freq) __asm__("QueryPerformanceFrequency");
    ]])
    local box = ok and ffi.new('int64_t[1]')
    local okFreq, perMs = false, nil
    if box then
        okFreq = pcall(function()
            ffi.C.akacross_perf_qpf(box)
            local f = tonumber(box[0])
            if f and f > 0 then perMs = 1000 / f end
        end)
    end
    if okFreq and perMs then
        local qpc = ffi.C.akacross_perf_qpc
        -- The count read as two 32-bit halves: tonumber(box[0]) boxed an
        -- int64 cdata on every read, and every /perf row reads the clock
        -- twice, so each row (and each parent of a nested one) was charged
        -- for its own probe. Same value: exact below 2^53 like tonumber.
        local half = ffi.abi('le') and ffi.cast('uint32_t*', box) or nil
        if half then
            now = function() qpc(box); return (half[0] + half[1] * 4294967296) * perMs end
        else
            now = function() qpc(box); return tonumber(box[0]) * perMs end
        end
    else
        now = function() return os.clock() * 1000 end
    end
end
M.now = now
local gcount = collectgarbage

-- ------------------------------------------------------- the thread probe
-- MoonLoader runs a script's coroutines and handlers on the game's thread.
-- A wait() returning, or a handler called, on any other thread is logged once
-- per thread with the module that started it: the suspect behind "cannot
-- resume non-suspended coroutine" deaths.
local checkThread do
    local ok = pcall(ffi.cdef, [[
        uint32_t __stdcall akacross_perf_tid(void) __asm__("GetCurrentThreadId");
        void* __stdcall akacross_perf_thread(void) __asm__("GetCurrentThread");
        int __stdcall akacross_perf_modat(uint32_t flags, const void* addr, void** mod) __asm__("GetModuleHandleExA");
        uint32_t __stdcall akacross_perf_modname(void* mod, char* name, uint32_t size) __asm__("GetModuleFileNameA");
        int32_t __stdcall akacross_perf_ntqit(void* thread, int cls, void* info, uint32_t len, uint32_t* got) __asm__("NtQueryInformationThread");
    ]])
    local tid = ok and pcall(function() return ffi.C.akacross_perf_tid end) and ffi.C.akacross_perf_tid
    local ntdll = tid and select(2, pcall(ffi.load, 'ntdll'))
    local gameTid
    local told = {}

    -- where a thread starts, as module+offset (ThreadQuerySetWin32StartAddress)
    local function startOf()
        local okStart, where = pcall(function()
            if type(ntdll) ~= 'userdata' then return '?' end
            local start = ffi.new('void*[1]')
            if ntdll.akacross_perf_ntqit(ffi.C.akacross_perf_thread(), 9, start, ffi.sizeof('void*'), nil) ~= 0 then
                return '?'
            end
            local va = tonumber(ffi.cast('uintptr_t', start[0]))
            local mod = ffi.new('void*[1]')
            -- GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | _UNCHANGED_REFCOUNT
            if ffi.C.akacross_perf_modat(6, start[0], mod) == 0 then return ('0x%X'):format(va) end
            local buf = ffi.new('char[260]')
            local n = ffi.C.akacross_perf_modname(mod[0], buf, 260)
            local name = n > 0 and ffi.string(buf, n):match('[^\\/]+$') or '?'
            return ('%s+0x%X'):format(name, va - tonumber(ffi.cast('uintptr_t', mod[0])))
        end)
        return okStart and where or '?'
    end

    checkThread = function(what)
        if not tid then return end
        local id = tid()
        if gameTid == nil then gameTid = id; return end
        if id == gameTid or told[id] then return end
        told[id] = true
        local line = ('thread probe: %s ran on thread %d, not the game thread %d; that thread starts at %s\n%s')
            :format(what, id, gameTid, startOf(), debug.traceback('', 3))
        pcall(print, '[perf] ' .. line)
        pcall(function() require('akacross.log').scope('perf').warn('%s', line) end)
        return line
    end
    -- for the probe test: pretend the game thread is `id`
    M._probeAsGame = function(id) gameTid, told = id, {} end
end
M.checkThread = checkThread

-- ------------------------------------------------------------------ state
local cfg = {name = '?', env = nil}
local on = false
M.on = false
local run = 0                         -- the FLAG value we are collecting for
local sections = {}                   -- key -> {ms, calls, max, kb, nested}
local windowStart = 0                 -- when this report window opened
local nextPoll, nextReport = 0, 0
local POLL_MS, REPORT_MS = 500, 1000

local function record(key, ms, kb, nested)
    local s = sections[key]
    if not s then
        s = {ms = 0, calls = 0, max = 0, kb = 0, nested = nested and true or false}
        sections[key] = s
    end
    s.ms = s.ms + ms
    s.calls = s.calls + 1
    if ms > s.max then s.max = ms end
    if kb > 0 then s.kb = s.kb + kb end
end

-- ui sections and anything else a library times by hand
function M.begin()
    if not on then return nil end
    return now(), gcount('count')
end
function M.finish(key, t0, m0, nested)
    if not t0 then return end
    record(key, now() - t0, gcount('count') - m0, nested)
end

--- timed(key, fn, ...) -> fn(...): one nested row for a step inside a loop or
--- handler, shown under its container and not added to the total. Off, a
--- flag check and a call.
local function finishTimed(key, t0, m0, ...)
    record(key, now() - t0, gcount('count') - m0, true)
    return ...
end
function M.timed(key, fn, ...)
    if not on then return fn(...) end
    return finishTimed(key, now(), gcount('count'), fn(...))
end

-- ------------------------------------------------------------- the host
local api, hostId, nextConnect = nil, nil, 0
local function connect()
    if type(script) ~= 'table' or type(import) ~= 'function' then return nil end
    local host = script.find(M.HOST)
    if api and host and host.id == hostId then return api end
    api, hostId = nil, nil
    local t = now()
    if t < nextConnect then return nil end
    nextConnect = t + 5000
    local ok, found = pcall(import, getWorkingDirectory() .. '\\' .. LIB .. '\\akacross\\perf_host.lua')
    host = script.find(M.HOST)
    if ok and found and host and (not okProtocol or protocol.check(found, M.PROTOCOL)) then
        api, hostId = found, host.id
    end
    return api
end

local function flag()
    if type(isSampfuncsGlobalVarDefined) ~= 'function' then return 0 end
    local ok, defined = pcall(isSampfuncsGlobalVarDefined, M.FLAG)
    if not (ok and defined) then return 0 end
    local okGet, okVar, value = pcall(getSampfuncsGlobalVar, M.FLAG)
    return (okGet and okVar and tonumber(value)) or 0
end

local wrapGlobals, unwrapGlobals   -- below

local function report()
    local a = connect()
    if not a then return end
    local t = now()
    local span = t - windowStart
    if span <= 0 then return end
    local rows = {}
    for key, s in pairs(sections) do
        rows[#rows + 1] = {key, s.ms, s.calls, s.max, s.kb, s.nested and 1 or 0}
    end
    local ok, json = pcall(encodeJson, {name = cfg.name, span = span,
        heap = gcount('count'), rows = rows})
    if ok and json then pcall(a.report, cfg.name, run, json) end
    sections, windowStart = {}, t
end

-- Run from the wait() wrapper, between this script's own slices.
local function poll(t)
    if t < nextPoll then return end
    nextPoll = t + POLL_MS
    connect()   -- loads the host (and its /perf) on the first poll
    local f = flag()
    if f > 0 and not on then
        on, M.on, run = true, true, f
        sections, windowStart, nextReport = {}, t, t + REPORT_MS
        wrapGlobals()
    elseif f > 0 and f ~= run then
        run = f                              -- /perf reset: a new run
        sections, windowStart, nextReport = {}, t, t + REPORT_MS
    elseif f <= 0 and on then
        on, M.on = false, false
        unwrapGlobals()
        sections = {}
    end
    if on and t >= nextReport then
        nextReport = t + REPORT_MS
        report()
    end
end

-- A source as a row names it: the path under lib/ without akacross/ or
-- /init.lua ("mimgui/v1_72", "samp/events/core.lua"), else the file name.
local function shortPath(src)
    src = tostring(src or '?')
    local rel = src:match('[\\/]lib[\\/](.+)$') or src:match('^lib[\\/](.+)$')
    if rel then
        rel = rel:gsub('\\', '/'):gsub('^akacross/', ''):gsub('/init%.lua$', '')
        if rel:find('^samp/events') then return 'samp.events' end
        if rel:find('^mimgui/') then return 'mimgui' end
        return rel
    end
    local file = src:match('[^\\/]+$') or src
    if file == 'init.lua' then return src:match('([^\\/]+[\\/]init%.lua)$') or file end
    return file
end
M._shortPath = shortPath

-- ------------------------------------------------------------ wait slices
-- Exclusive time per coroutine: a slice opens when a coroutine gets control
-- back and closes at its next wait() or yield(), keyed by that call's line.
-- It pauses while a child coroutine or a synchronous event handler runs, so
-- nothing is counted twice.
local weak = {__mode = 'k'}
local openAt = setmetatable({}, weak)    -- coroutine -> ms the running part began
local openMem = setmetatable({}, weak)   -- coroutine -> heap KB then
local accMs = setmetatable({}, weak)     -- coroutine -> ms so far this slice
local accKB = setmetatable({}, weak)     -- coroutine -> KB so far this slice
local seen = setmetatable({}, weak)      -- coroutine -> had a slice opened
local siteKeys = {}                      -- source -> line -> key
local running = coroutine.running

local function startSlice(co)
    seen[co] = true
    accMs[co], accKB[co] = 0, 0
    openAt[co], openMem[co] = now(), gcount('count')
end

--- Stop the clock on `co`'s slice; true when one was running.
local function pauseSlice(co)
    local t0 = openAt[co]
    if not t0 then return false end
    accMs[co] = accMs[co] + (now() - t0)
    accKB[co] = accKB[co] + (gcount('count') - openMem[co])
    openAt[co] = nil
    return true
end

local function unpauseSlice(co)
    openAt[co], openMem[co] = now(), gcount('count')
end

-- Record a slice already paused: naming it (debug.getinfo) must not be charged
-- to it.
local function closeSlice(co, key)
    record(key, accMs[co], accKB[co], false)
    accMs[co], accKB[co] = nil, nil
end

local function endSlice(co, key)
    if pauseSlice(co) then closeSlice(co, key) end
end

local function siteKey(level)
    local info = debug.getinfo(level, 'Sl')
    if not info then return 'thread:?' end
    local src = info.short_src or '?'
    local byLine = siteKeys[src]
    if not byLine then byLine = {}; siteKeys[src] = byLine end
    local key = byLine[info.currentline]
    if not key then
        key = ('thread:%s:%d'):format(shortPath(src), info.currentline or 0)
        byLine[info.currentline] = key
    end
    return key
end

local pollerThread = setmetatable({}, weak)   -- setup's own poller: never a row

local function makeWait(realWait)
    return function(...)
        if on then
            local co = running()
            if co and not pollerThread[co] and pauseSlice(co) then closeSlice(co, siteKey(3)) end
        end
        realWait(...)
        checkThread('a wait() return')
        poll(now())
        if on then
            local co = running()
            if co and not pollerThread[co] then startSlice(co) end
        end
    end
end

local function afterYield(...)
    if on then
        local co = running()
        if co then startSlice(co) end
    end
    return ...
end

local function afterResume(parent, paused, child, ...)
    if on then
        -- a child that finished takes its last slice with it
        if openAt[child] and coroutine.status(child) == 'dead' then endSlice(child, 'thread:(coroutine finished)') end
        if paused then unpauseSlice(parent) end
    end
    return ...
end

--- The script's coroutine table, with book-keeping resume and yield. A proxy:
--- MoonLoader resumes lua_threads from C, and moondev uses the real resume.
local function makeCoroutine(real)
    local realResume, realYield = real.resume, real.yield
    return setmetatable({
        resume = function(co, ...)
            if not on then return realResume(co, ...) end
            local parent = running()
            local paused = parent and pauseSlice(parent) or false
            if type(co) == 'thread' and not seen[co] then startSlice(co) end
            return afterResume(parent, paused, co, realResume(co, ...))
        end,
        yield = function(...)
            if on then
                local co = running()
                if co and pauseSlice(co) then closeSlice(co, siteKey(3)) end
            end
            return afterYield(realYield(...))
        end,
    }, {__index = real})
end

-- ------------------------------------------------------------------ events
-- The registering file: the first Lua frame from `level` up (a pcall'd
-- addEventHandler would otherwise name "[C]").
local function srcOf(level)
    for l = level, level + 6 do
        local info = debug.getinfo(l, 'S')
        if not info then break end
        if info.what ~= 'C' then return shortPath(info.short_src) end
    end
    return '?'
end

-- RPC and packet events carry their id first: key them by it as well.
local BY_ID = {onReceiveRpc = true, onSendRpc = true, onReceivePacket = true, onSendPacket = true}

local function finishEvent(key, co, paused, t0, m0, ...)
    record(key, now() - t0, gcount('count') - m0, false)
    if paused then unpauseSlice(co) end
    return ...
end

-- A handler inside a coroutine's slice (sampSendChat firing onSendRpc) pauses
-- that slice.
local function enterEvent()
    local co = running()
    local paused = co and pauseSlice(co) or false
    return co, paused
end

local function wrapHandler(event, origin, fn)
    local key = ('event:%s %s'):format(event, origin)
    if BY_ID[event] then
        local byId = {}
        return function(id, ...)
            checkThread(event)
            if not on then return fn(id, ...) end
            local k = byId[id]
            if not k then
                k = ('event:%s#%s %s'):format(event, tostring(id), origin)
                byId[id] = k
            end
            local co, paused = enterEvent()
            return finishEvent(k, co, paused, now(), gcount('count'), fn(id, ...))
        end
    end
    return function(...)
        checkThread(event)
        if not on then return fn(...) end
        local co, paused = enterEvent()
        return finishEvent(key, co, paused, now(), gcount('count'), fn(...))
    end
end

-- Global handlers MoonLoader calls by name, wrapped while the profiler is on.
-- A handler MoonLoader looked up once at load never shows.
local GLOBAL_EVENTS = {
    'onD3DPresent', 'onWindowMessage', 'onReceiveRpc', 'onSendRpc', 'onReceivePacket',
    'onSendPacket', 'onScriptLoad', 'onSystemMessage', 'onD3DDeviceLost', 'onD3DDeviceReset',
}
local wrappedGlobals = {}   -- name -> {orig, wrapper}

function wrapGlobals()
    local env = cfg.env
    if not env then return end
    for _, name in ipairs(GLOBAL_EVENTS) do
        local fn = rawget(env, name)
        local w = wrappedGlobals[name]
        if type(fn) == 'function' and not (w and w.wrapper == fn) then
            local wrapper = wrapHandler(name, 'global', fn)
            wrappedGlobals[name] = {orig = fn, wrapper = wrapper}
            rawset(env, name, wrapper)
        end
    end
end

function unwrapGlobals()
    local env = cfg.env
    if not env then return end
    for name, w in pairs(wrappedGlobals) do
        -- only if nobody replaced it since: theirs is the current one
        if rawget(env, name) == w.wrapper then rawset(env, name, w.orig) end
        wrappedGlobals[name] = nil
    end
end

-- --------------------------------------------------------------------- setup
local installed = false

--- setup{env, name}: install the wrappers in this script's globals. `env` is
--- the entry's getfenv(1); `name` defaults to thisScript().name.
function M.setup(opts)
    opts = opts or {}
    if installed then return M end
    installed = true
    cfg.env = opts.env or _G
    cfg.name = opts.name
    if not cfg.name and type(thisScript) == 'function' then
        local ok, n = pcall(function() return thisScript().name end)
        cfg.name = ok and n or nil
    end
    cfg.name = tostring(cfg.name or '?')

    local env = cfg.env
    local realWait = env.wait
    if type(realWait) == 'function' then rawset(env, 'wait', makeWait(realWait)) end

    local realCo = env.coroutine
    if type(realCo) == 'table' and type(realCo.resume) == 'function' then
        rawset(env, 'coroutine', makeCoroutine(realCo))
    end

    -- The switch is polled from wait(); a script that never waits gets a thread
    -- that waits twice a second (kept out of the rows).
    local lt = env.lua_thread
    if type(lt) == 'table' and type(lt.create) == 'function' and type(env.wait) == 'function' then
        local wrappedWait = env.wait
        pcall(lt.create, function()
            local co = running()
            if co then pollerThread[co] = true end
            while true do wrappedWait(POLL_MS) end
        end)
    end

    local realAdd = env.addEventHandler
    if type(realAdd) == 'function' then
        rawset(env, 'addEventHandler', function(event, fn, ...)
            if type(fn) ~= 'function' then return realAdd(event, fn, ...) end
            return realAdd(event, wrapHandler(event, srcOf(3), fn), ...)
        end)
    end
    return M
end

--- What is held right now (tests, and /perf report from inside a script).
function M.snapshot() return sections end
function M.name() return cfg.name end

-- Host tests drive the poll by hand.
M._poll = poll
M._makeWait = makeWait
M._makeCoroutine = makeCoroutine
M._wrapHandler = wrapHandler
function M._set(state)
    on, M.on = state and true or false, state and true or false
    if on then sections, windowStart = {}, now() end
end

return M
