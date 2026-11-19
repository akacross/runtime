--[[
    akacross.cursor - one owner for the mouse cursor, ImGui input capture and
    the player lock, shared by every akacross mimgui script.

    Each window registers once as a consumer; the cursor, input and lock are
    re-derived from the live consumers every frame, so nothing can leak or be
    stolen by another window's close edge. The three are counted apart:
      cursor  visible mouse pointer (mimgui -> MoonLoader showCursor)
      input   ImGui receives mouse + keyboard (mimgui.DisableInput)
      lock    player movement locked (mimgui -> MoonLoader lockPlayerControl)

    Guards suppress per capability: when chat input, a dialog, the scoreboard
    or the SAMPFUNCS console owns a pointer, only our cursor is dropped and
    the windows stay usable; pause, alt-tab or no world take input too.

    mimgui stays the only caller of showCursor/lockPlayerControl: this module
    writes HideCursor / LockPlayer on the attached subscriptions, and mimgui
    re-asserts every frame and only releases what its own state took, so two
    scripts never strand each other.

    attach() EVERY OnFrame subscription: mimgui ANDs HideCursor across
    rendering subscriptions, so an unattached one forces the cursor on.

        local cursorM = require('akacross.cursor')

        cursorM.setup({ guards = { spawned = false } })   -- optional

        local frame = imgui.OnFrame(cond, draw)
        cursorM.attach(frame)

        cursorM.register('mywindow', {
            condition = function() return window[0] end,
            cursor = true,          -- bool or function
            input  = true,
            lock   = false,
        })

    Nothing else may call showCursor / lockPlayerControl or write HideCursor /
    LockPlayer / mimgui.DisableInput. The pointer's position is never saved
    or restored.
]]

local M = { _VERSION = '0.2.13' }
-- The default `log`: the script's logger (akacross.log), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('cursor').line or print
end

local imgui = require 'akacross.mimgui'
local bit   = require 'bit'

-- tunables (safe to change from setup())
M.manageInput    = true  -- drive mimgui.DisableInput from the input count
M.softwareCursor = false -- see "who draws the pointer" below
M.debug          = false
M.log            = DEFAULT_LOG

local MAX_GUARD_FAILS = 10 -- a guard that throws this often is dropped for good

local function log(fmt, ...)
    if M.debug and type(M.log) == 'function' then
        M.log('[cursor] ' .. (select('#', ...) > 0 and fmt:format(...) or fmt))
    end
end

--=========================================================================
-- 1. Game-state guards
--=========================================================================
-- A guard returns TRUE when something must be suppressed; `scope` says what:
--
--   ALL         nothing of ours may be active (alt-tab, pause, no world).
--   CURSOR_ONLY something else owns a pointer: drop ours, keep the window
--               clickable (overlays such as VehicleStorage never ask for a
--               cursor; they are clicked with whatever pointer is up).
--
-- `samp` guards are skipped while SA-MP is not up (autologin works from the
-- main menu). Guards are enabled per script in M.guards; a consumer may only
-- relax one (opts.guards = { spawned = false }).

local ALL         = nil -- (absent scope == every capability)
local CURSOR_ONLY = { cursor = true }

local focused = true -- maintained by the onWindowMessage handler below

local guardDefs = {
    -- window focus: alt-tabbed away, nothing of ours may hold the mouse
    focus = { needs = {}, samp = false, scope = ALL,
        fn = function() return not focused end },

    -- game pause menu / ESC menu
    pause = { needs = { 'isPauseMenuActive' }, samp = false, scope = ALL,
        fn = function() return isPauseMenuActive() end },

    -- game not in play: loading, cutscene, no ped yet
    playing = { needs = { 'isPlayerPlaying' }, samp = false, scope = ALL,
        fn = function()
            if playerHandle == nil then return false end
            return not isPlayerPlaying(playerHandle)
        end },

    -- Typing in SA-MP chat: cursor only, so overlays stay clickable with
    -- chat's pointer. mimgui swallows keys only while an ImGui text field is
    -- focused.
    chatInput = { needs = { 'sampIsChatInputActive' }, samp = true, scope = CURSOR_ONLY,
        fn = function() return sampIsChatInputActive() end },

    -- Not spawned yet (class selection, login). autobind and autologin relax
    -- it; their menus are used before spawning.
    spawned = { needs = { 'sampIsLocalPlayerSpawned' }, samp = true, scope = ALL,
        fn = function() return not sampIsLocalPlayerSpawned() end },

    -- The rest: someone else has a pointer, so cursor only.
    console = { needs = { 'isSampfuncsConsoleActive' }, samp = false, scope = CURSOR_ONLY,
        fn = function() return isSampfuncsConsoleActive() end },

    dialog = { needs = { 'sampIsDialogActive' }, samp = true, scope = CURSOR_ONLY,
        fn = function() return sampIsDialogActive() end },

    scoreboard = { needs = { 'sampIsScoreboardOpen' }, samp = true, scope = CURSOR_ONLY,
        fn = function() return sampIsScoreboardOpen() end },

    -- SA-MP's own cursor (textdraw selection, sampSetCursorMode). On ML 026
    -- showCursor() goes through SA-MP's cursor, so sampIsCursorActive() is
    -- also true for ours: it only counts while ours is NOT up. A dialog that
    -- opens while ours is up is the `dialog` guard's.
    sampCursor = { needs = { 'sampIsCursorActive' }, samp = true, scope = CURSOR_ONLY,
        fn = function() return sampIsCursorActive() and not M.cursorWanted() end },
}

-- Guards whose function this install lacks are dropped at load (autologin can
-- run on RakLua without SAMPFUNCS).
M.guards = {}
for name, def in pairs(guardDefs) do
    local available = true
    for _, needed in ipairs(def.needs) do
        if type(_G[needed]) ~= 'function' then
            available = false
            break
        end
    end
    def.available = available
    def.fails = 0
    M.guards[name] = available
end

local sampCheck = type(isSampLoaded) == 'function' and type(isSampAvailable) == 'function'

-- Reused per evaluation: every guard's state, and the names of those that
-- fired (none fired skips the per-consumer scope walk).
local guardState = {}
local firedList, nFired = {}, 0

local function evaluateGuards()
    local sampReady = sampCheck and isSampLoaded() and isSampAvailable()
    nFired = 0
    for name, def in pairs(guardDefs) do
        local fired = false
        if def.available and M.guards[name] and (not def.samp or sampReady) then
            local ok, result = pcall(def.fn)
            if ok then
                fired = result and true or false
            else
                def.fails = def.fails + 1
                if def.fails >= MAX_GUARD_FAILS then
                    def.available = false
                    log('guard %q disabled after %d errors: %s', name, def.fails, tostring(result))
                end
            end
        end
        guardState[name] = fired
        if fired then
            nFired = nFired + 1
            firedList[nFired] = name
        end
    end
    return guardState
end

--[[
    The guards are read every update while a consumer wants the pointer or
    the lock (it must give way to chat on the frame chat opens). With only
    overlays up they are read at most GUARD_IDLE_INTERVAL apart: all they
    decide then is clickability under another pointer and pause/alt-tab. The
    first update with a request, and the first after setup(), read fresh.
]]
M.GUARD_IDLE_INTERVAL = 0.1
M.clock = os.clock          -- tests drive their own
local guardsReadAt = nil    -- M.clock() at the last read; nil = read on the next update

--=========================================================================
-- 2. Consumers
--=========================================================================

local Consumer = {}
Consumer.__index = Consumer

--- True while this consumer asks for its capabilities. A `condition` function
--- wins over the imperative flag, so a missed edge cannot desync.
function Consumer:isRequested()
    if self.condition then
        local ok, result = pcall(self.condition)
        if not ok then
            self.condFails = (self.condFails or 0) + 1
            if self.condFails <= 3 then
                log('condition for %q failed: %s', self.name, tostring(result))
            end
            return false
        end
        return result and true or false
    end
    return self._on
end

--- Imperative request, for consumers that have no window bool to poll.
function Consumer:request(on)
    self._on = on and true or false
    return self
end

function Consumer:acquire() return self:request(true) end
function Consumer:release() return self:request(false) end

--- True when this consumer is requesting AND nothing is suppressing its cursor.
function Consumer:isGranted()
    return self:isRequested() and self._blockedBy == nil
end

--- Name of the guard currently suppressing this consumer's cursor, or nil.
function Consumer:blockedBy() return self._blockedBy end

--- Name of the guard currently suppressing this consumer's input, or nil.
function Consumer:inputBlockedBy() return self._blockedInput end

--- Change capabilities after registration (bool or function per capability).
function Consumer:setCaps(caps)
    if caps.cursor ~= nil then self.cursor = caps.cursor end
    if caps.input  ~= nil then self.input  = caps.input  end
    if caps.lock   ~= nil then self.lock   = caps.lock   end
    return self
end

local consumers = {} -- name -> Consumer
local order = {}     -- stable iteration order (pairs() order is not stable)

local function capOn(cap)
    if type(cap) == 'function' then
        local ok, result = pcall(cap)
        return ok and result and true or false
    end
    return cap and true or false
end

--- Register (or replace) a consumer.
--- opts.condition  function -> bool; polled every frame. Preferred.
--- opts.cursor     bool|function (default true)
--- opts.input      bool|function (default = opts.cursor)
--- opts.lock       bool|function (default false)
--- opts.guards     table of guard-name -> false, to relax specific guards.
--- opts.quiet      true: its condition can only hold while its owner is busy
---                 (a window open, an edit, a modal), so quiet() need not ask it
function M.register(name, opts)
    assert(type(name) == 'string', 'cursor.register: name must be a string')
    opts = opts or {}

    local cursor = opts.cursor
    if cursor == nil then cursor = true end
    local input = opts.input
    if input == nil then input = cursor end

    local relaxed = {}
    if type(opts.guards) == 'table' then
        for guardName, enabled in pairs(opts.guards) do
            if enabled == false then relaxed[guardName] = true end
        end
    end

    local existing = consumers[name]
    local consumer = setmetatable({
        name         = name,
        condition    = opts.condition,
        cursor       = cursor,
        input        = input,
        lock         = opts.lock or false,
        quiet        = opts.quiet and true or false,
        relaxed      = relaxed,
        _on          = existing and existing._on or false,
        _blockedBy   = nil,
        _blockedInput = nil,
    }, Consumer)

    if not existing then
        order[#order + 1] = name
    end
    consumers[name] = consumer
    M._ensureThread()
    return consumer
end

function M.unregister(name)
    if not consumers[name] then return false end
    consumers[name] = nil
    for i = 1, #order do
        if order[i] == name then
            table.remove(order, i)
            break
        end
    end
    return true
end

function M.get(name) return consumers[name] end

--- quiet() -> no consumer can be requesting unseen: each is a quiet one (its
--- owner says when it is busy) or an imperative one that is off. mimgui skips
--- update() on idle ticks only while this holds.
function M.quiet()
    for i = 1, #order do
        local c = consumers[order[i]]
        if c and not c.quiet and (c.condition or c._on) then return false end
    end
    return true
end

--- Ad-hoc request for code with no window of its own (a drag mode, a modal
--- flow). Idempotent per tag.
function M.request(tag, caps)
    local consumer = consumers[tag] or M.register(tag, caps or {})
    if caps then consumer:setCaps(caps) end
    return consumer:acquire()
end

function M.releaseTag(tag)
    local consumer = consumers[tag]
    if consumer then consumer:release() end
end

--=========================================================================
-- 3. mimgui subscriptions
--=========================================================================

local attached = {}

--- Hand every imgui.OnFrame subscription to the manager; its HideCursor and
--- LockPlayer are ours from here.
function M.attach(sub)
    assert(type(sub) == 'table' and sub.Condition, 'cursor.attach: expected an imgui.OnFrame subscription')
    for i = 1, #attached do
        if attached[i] == sub then return sub end
    end
    attached[#attached + 1] = sub
    sub.HideCursor = true -- neutral until the first update()
    sub.LockPlayer = false
    M._ensureThread()
    return sub
end

function M.detach(sub)
    for i = 1, #attached do
        if attached[i] == sub then
            table.remove(attached, i)
            return true
        end
    end
    return false
end

--=========================================================================
-- 4. The decision
--=========================================================================

local counts    = { cursor = 0, input = 0, lock = 0 }
local effective = { cursor = false, input = false, lock = false }
local inputDisabled = false -- last value we wrote to imgui.DisableInput
local everCursor, everLock = false, false
local shuttingDown = false

-- ImGui keeps io.MouseDown / io.KeysDown latched while input is disabled (no
-- up-event arrives), so on the rising edge they are wiped once: no phantom
-- drag or stuck modifier.
local function clearStaleInputState()
    if not imgui.IsInitialized or not imgui.IsInitialized() then return end
    pcall(function()
        imgui.SwitchContext()
        local io = imgui.GetIO()
        for i = 0, 4 do io.MouseDown[i] = false end
        io.MouseWheel = 0
        io.MouseWheelH = 0
        for i = 0, 511 do io.KeysDown[i] = false end
        io.KeyCtrl, io.KeyShift, io.KeyAlt, io.KeySuper = false, false, false, false
    end)
end

-- Who draws the pointer: ImGui's backend sets the OS cursor on WM_SETCURSOR
-- only over an ImGui window, GTA resets it everywhere else, and the two
-- flicker. NoMouseCursorChange keeps ImGui out, so MoonLoader's showCursor()
-- pointer stays. MouseDrawCursor (M.softwareCursor) is for a MoonLoader that
-- draws none; off by default (ML 026 draws one: two cursors).
local styleApplied = nil -- nil = never applied, so the first call always writes

local function applyCursorStyle(want)
    local draw = want and M.softwareCursor or false
    local key = (want and 1 or 0) + (draw and 2 or 0)
    if styleApplied == key then return end
    if not imgui.IsInitialized or not imgui.IsInitialized() then return end
    local ok = pcall(function()
        imgui.SwitchContext()
        local io = imgui.GetIO()
        local flag = imgui.ConfigFlags.NoMouseCursorChange
        io.MouseDrawCursor = draw
        if want then
            io.ConfigFlags = bit.bor(io.ConfigFlags, flag)
        else
            io.ConfigFlags = bit.band(io.ConfigFlags, bit.bnot(flag))
        end
    end)
    if ok then
        styleApplied = key
        log('cursor style: os-handoff=%s software=%s', tostring(want), tostring(draw))
    end
end

--- Recompute and apply everything. Once per frame by the internal thread; call
--- it by hand for a zero-latency update after closing a batch of windows.
--- wanted() -> true while this state shows the pointer or locks the player
--- (last update, after the guards), or a window keeps input under somebody
--- else's pointer (the CURSOR_ONLY guards: VehicleStorage clicked with chat
--- open). akacross.app builds a frame while true and never holds one. Not
--- "any consumer requested": every visible window has input by default.
local FOREIGN_POINTER = {'chatInput', 'dialog', 'console', 'scoreboard', 'sampCursor'}
function M.wanted() return M._wanted == true end
--- ownWanted() -> true while THIS state shows the pointer or locks the player
--- (wanted() without the foreign-pointer case). Under another pointer
--- akacross.app holds unless the pointer is over one of its windows.
function M.ownWanted() return M._ownWanted == true end

-- Per update, by position in `order`: whether the consumer requests, and its
-- three capabilities, each condition asked once.
local requested, capCursor, capInput, capLock = {}, {}, {}, {}

function M.update()
    if shuttingDown then return end

    local nCursor, nInput, nLock = 0, 0, 0

    local n = #order
    local anyRequest, ownRequest = false, false
    for i = 1, n do
        local consumer = consumers[order[i]]
        local r = consumer ~= nil and consumer:isRequested()
        requested[i] = r
        if r then
            anyRequest = true
            local c, l = capOn(consumer.cursor), capOn(consumer.lock)
            capCursor[i], capInput[i], capLock[i] = c, capOn(consumer.input), l
            if c or l then ownRequest = true end
        end
    end

    -- Skip the guards when nothing asks; read them only now and then while
    -- only overlays do (GUARD_IDLE_INTERVAL).
    local foreignPointer = false
    if anyRequest then
        local now = M.clock()
        if ownRequest or not guardsReadAt or now < guardsReadAt
            or now - guardsReadAt >= M.GUARD_IDLE_INTERVAL then
            evaluateGuards()
            guardsReadAt = now
        end
        local gv = guardState
        for j = 1, #FOREIGN_POINTER do
            if gv[FOREIGN_POINTER[j]] then foreignPointer = true; break end
        end
        for i = 1, n do
            local consumer = consumers[order[i]]
            if consumer then
                if requested[i] then
                    -- Per capability: a CURSOR_ONLY guard keeps input.
                    local blockCursor, blockInput, blockLock
                    local relaxed = consumer.relaxed
                    for j = 1, nFired do
                        local name = firedList[j]
                        if not relaxed[name] then
                            local scope = guardDefs[name].scope
                            if not blockCursor and (not scope or scope.cursor) then blockCursor = name end
                            if not blockInput  and (not scope or scope.input)  then blockInput  = name end
                            if not blockLock   and (not scope or scope.lock)   then blockLock   = name end
                        end
                    end
                    consumer._blockedBy    = blockCursor
                    consumer._blockedInput = blockInput

                    if not blockCursor and capCursor[i] then nCursor = nCursor + 1 end
                    if not blockInput  and capInput[i]  then nInput  = nInput  + 1 end
                    if not blockLock   and capLock[i]   then nLock   = nLock   + 1 end
                else
                    consumer._blockedBy, consumer._blockedInput = nil, nil
                end
            end
        end
    else
        guardsReadAt = nil
        for i = 1, n do
            local consumer = consumers[order[i]]
            if consumer then consumer._blockedBy, consumer._blockedInput = nil, nil end
        end
    end

    counts.cursor, counts.input, counts.lock = nCursor, nInput, nLock
    M._ownWanted = nCursor > 0 or nLock > 0
    M._wanted = M._ownWanted or (nInput > 0 and foreignPointer)
    local wantCursor, wantInput, wantLock = nCursor > 0, nInput > 0, nLock > 0

    -- Published first: the sampCursor guard reads effective.cursor.
    effective.cursor, effective.input, effective.lock = wantCursor, wantInput, wantLock

    -- "A window asked for the cursor and did not get it" is invisible from
    -- outside, so it is always reported - once per change of reason.
    if not wantCursor and anyRequest then
        local reason, who
        for i = 1, n do
            local consumer = consumers[order[i]]
            if consumer and consumer._blockedBy and capCursor[i] then
                reason, who = consumer._blockedBy, consumer.name
                break
            end
        end
        if reason ~= M._lastBlockReason then
            M._lastBlockReason = reason
            if reason and type(M.log) == 'function' then
                M.log(("[cursor] suppressed by guard %q (first affected: %s) - /ab cursor for detail")
                    :format(reason, who))
            end
        end
    elseif wantCursor then
        M._lastBlockReason = nil
    end

    -- ---- ImGui input capture --------------------------------------------
    if M.manageInput then
        local disable = not wantInput
        if disable ~= inputDisabled then
            inputDisabled = disable
            imgui.DisableInput = disable
            if not disable then clearStaleInputState() end
            log('input capture %s', disable and 'off' or 'on')
        end
    end

    -- ---- who draws the pointer ------------------------------------------
    applyCursorStyle(wantCursor)

    -- ---- hand the decision to mimgui ------------------------------------
    for i = 1, #attached do
        local sub = attached[i]
        sub.HideCursor = not wantCursor
        sub.LockPlayer = wantLock
    end

    if wantCursor then everCursor = true end
    if wantLock then everLock = true end
end

--=========================================================================
-- 5. Frame driver
--=========================================================================
-- Once a frame from mimgui's updater thread (mimgui.OnUpdate), before it
-- reads HideCursor/LockPlayer. Until that thread runs, and with a mimgui
-- without OnUpdate, a lua_thread of our own: wait(0), work_in_pause (the
-- `pause` guard acts there); it ends by its own condition, never terminate().

local thread, running = nil, false
local hooked, driven = false, false   -- driven: mimgui's updater calls tick()
local updateFails = 0

local function tick()
    local ok, err = pcall(M.update)
    if not ok then
        updateFails = updateFails + 1
        if updateFails <= 3 and type(M.log) == 'function' then
            M.log('[cursor] update failed: ' .. tostring(err))
        end
    end
end

function M._ensureThread()
    if shuttingDown then return end
    running = true
    if not hooked and type(imgui.OnUpdate) == 'function' then
        hooked = pcall(imgui.OnUpdate, function()
            driven = true
            if running then tick() end
        end)
    end
    if thread or driven then return end
    local creator = coroutine.running()
    thread = lua_thread.create(function()
        local _ = creator   -- holds its creator coroutine: see deps.thread
        while running and not driven do
            wait(0)
            if not running or driven then return end
            tick()
        end
    end)
    thread.work_in_pause = true
end

--=========================================================================
-- 6. Teardown
--=========================================================================
-- Reload, /unload, an error and game exit all reach onScriptTerminate. We stop
-- asking, restore what mimgui does not know about, then release defensively -
-- only what we took, never another script's lock.

function M.shutdown()
    if shuttingDown then return end
    shuttingDown = true
    running = false

    for i = 1, #order do
        local consumer = consumers[order[i]]
        if consumer then
            consumer.condition = nil
            consumer._on = false
            consumer._blockedBy, consumer._blockedInput = nil, nil
        end
    end
    counts.cursor, counts.input, counts.lock = 0, 0, 0
    effective.cursor, effective.input, effective.lock = false, false, false

    for i = 1, #attached do
        attached[i].HideCursor = true
        attached[i].LockPlayer = false
    end

    if M.manageInput and inputDisabled then
        pcall(function() imgui.DisableInput = false end)
        inputDisabled = false
    end

    -- hand the OS cursor back to the game and stop drawing any of our own
    applyCursorStyle(false)

    if everLock and type(lockPlayerControl) == 'function' then
        pcall(lockPlayerControl, false)
    end
    if everCursor and type(showCursor) == 'function' then
        -- Second arg: hide the cursor without touching player control.
        pcall(showCursor, false, false)
    end
end

pcall(addEventHandler, 'onScriptTerminate', function(scr)
    if scr == script.this then M.shutdown() end
end)
pcall(addEventHandler, 'onExitScript', function() M.shutdown() end)

-- `focused` is a latch fed by window messages, and an unpaired WM_KILLFOCUS
-- (device resets, alt-tab races) would stick it: key-down and button-down,
-- delivered only to a focused window, heal it. Not mouse-move (hover).
local focusHealMsgs = {
    [0x0100] = true, -- WM_KEYDOWN
    [0x0104] = true, -- WM_SYSKEYDOWN
    [0x0201] = true, -- WM_LBUTTONDOWN
    [0x0204] = true, -- WM_RBUTTONDOWN
    [0x0207] = true, -- WM_MBUTTONDOWN
}

--- lastInput() -> os.clock() of the last mouse or keyboard message (0 before
--- any). akacross.app holds an open menu's frame only once this is a moment old.
M._lastInput = 0
function M.lastInput() return M._lastInput end

local function onMessage(msg, wparam)
    if (msg >= 0x0100 and msg <= 0x0109) or (msg >= 0x0200 and msg <= 0x020E) then
        M._lastInput = os.clock()   -- WM_KEYFIRST..WM_UNICHAR, WM_MOUSEFIRST..WM_MOUSEHWHEEL
    end
    if msg == 0x0007 then     -- WM_SETFOCUS
        focused = true
    elseif msg == 0x0008 then -- WM_KILLFOCUS
        focused = false
    elseif msg == 0x001C then -- WM_ACTIVATEAPP
        focused = wparam ~= 0
    elseif focusHealMsgs[msg] then
        focused = true
    end
end

-- One handler per state: inside mimgui's when it offers that.
if not (type(imgui.OnWindowMessage) == 'function' and pcall(imgui.OnWindowMessage, onMessage)) then
    pcall(addEventHandler, 'onWindowMessage', onMessage)
end

--=========================================================================
-- 7. Introspection / configuration
--=========================================================================

--- setup({ guards = {...}, manageInput = bool, softwareCursor = bool,
---         debug = bool, log = function })
--- Merges; may be called more than once.
function M.setup(opts)
    opts = opts or {}
    if type(opts.guards) == 'table' then
        for name, enabled in pairs(opts.guards) do
            if guardDefs[name] == nil then
                log('setup: unknown guard %q ignored', name)
            else
                M.guards[name] = enabled and guardDefs[name].available or false
            end
        end
    end
    if opts.manageInput ~= nil then M.manageInput = opts.manageInput and true or false end
    if opts.softwareCursor ~= nil then M.softwareCursor = opts.softwareCursor and true or false end
    if opts.debug ~= nil then M.debug = opts.debug and true or false end
    if type(opts.log) == 'function' then M.log = opts.log end
    guardsReadAt = nil   -- a changed guard set applies on the next update
    M._ensureThread()
    return M
end

--- Live reference counts: how many consumers are granted each capability.
function M.count(capability)
    if capability then return counts[capability] or 0 end
    return counts.cursor, counts.input, counts.lock
end

--- Convenience predicates.
function M.cursorWanted() return effective.cursor end
function M.inputWanted()  return effective.input end
function M.lockWanted()   return effective.lock end
function M.isFocused()    return focused end

--- Full snapshot, for a debug command.
function M.snapshot()
    local rows = {}
    for i = 1, #order do
        local consumer = consumers[order[i]]
        if consumer then
            rows[#rows + 1] = {
                name         = consumer.name,
                requested    = consumer:isRequested(),
                blockedBy    = consumer._blockedBy,
                blockedInput = consumer._blockedInput,
                cursor       = capOn(consumer.cursor),
                input        = capOn(consumer.input),
                lock         = capOn(consumer.lock),
            }
        end
    end
    return {
        counts    = { cursor = counts.cursor, input = counts.input, lock = counts.lock },
        effective = { cursor = effective.cursor, input = effective.input, lock = effective.lock },
        guards    = guardState,
        focused   = focused,
        drawnBy   = (styleApplied or 0) >= 2 and 'imgui (software)'
                    or ((styleApplied or 0) == 1 and 'moonloader (os cursor)' or 'game'),
        inputHeld = M.manageInput and not inputDisabled,
        consumers = rows,
    }
end

return M
