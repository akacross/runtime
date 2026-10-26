-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.commands - the chat commands this script registered, and only
    those, handed back on terminate (LIFE-4).

        local cmdM = modules.cmdM            -- {name = 'akacross.commands', var = 'cmdM'}
        cmdM.register('hud', function(params) ... end)
        ...
        function onScriptTerminate(script, quitGame)
            if script ~= thisScriptRef then return end
            terminating = true
            pcall(cmdM.release, quitGame)
            ...

    Unregistering by name removes whoever holds the name now, so a script
    hands back exactly what it registered. Nothing on quit: samp.dll is going
    away, and an SA-MP call then can fault. One list per script.

    Each registration records its holder (script id, in the SAMPFUNCS global
    akx_cmd_<name>): a name left by a dead script or an older instance of this
    one (no onScriptTerminate) is taken over; one another live script holds,
    or with no record, is left alone and the failure logged.
]]

local M = { _VERSION = '0.2.1' }

-- Lines go to the script's logger (akacross.log); plain print without it.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('commands') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[commands] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end

local registered, order = {}, {}

local function native(name)
    local fn = rawget(_G, name)
    if type(fn) == 'function' then return fn end
    return nil
end

local function forget(name)
    if not registered[name] then return end
    registered[name] = nil
    for i = #order, 1, -1 do
        if order[i] == name then table.remove(order, i) end
    end
end

local HOLDER = 'akx_cmd_'

local function me()
    local ok, id, name = pcall(function()
        local t = thisScript()
        return t.id, t.name
    end)
    if ok then return id, name end
end

local function holderOf(name)
    local isDef, get = native('isSampfuncsGlobalVarDefined'), native('getSampfuncsGlobalVar')
    if not (isDef and get) then return nil end
    local ok, defined = pcall(isDef, HOLDER .. name)
    if not (ok and defined) then return nil end
    local okGet, okVar, value = pcall(get, HOLDER .. name)
    if okGet and okVar and type(value) == 'number' and value ~= 0 then return value end
end

local function recordHolder(name, id)
    local set = native('setSampfuncsGlobalVar')
    if set and type(id) == 'number' then pcall(set, HOLDER .. name, id) end
end

-- Whose is the name now: 'gone' (a script that no longer runs), 'older' (an
-- earlier instance of this script), 'other' (a live script), or nil (no record).
local function holderState(name, myId, myName)
    local id = holderOf(name)
    if not id then return nil end
    if id == myId then return 'self' end
    local get = type(script) == 'table' and script.get
    if type(get) ~= 'function' then return 'other' end
    local ok, s = pcall(get, id)
    if not ok or s == nil then return 'gone' end
    local okName, n = pcall(function() return s.name end)
    if okName and n ~= nil and n == myName then return 'older' end
    return 'other'
end

local function defined(name)
    local isDef = native('sampIsChatCommandDefined')
    if not isDef then return nil end
    local ok, result = pcall(isDef, name)
    if ok then return result and true or false end
end

--- register(name, fn) -> true when SA-MP took it; recorded for release(). A
--- name left by a dead or older instance of this script is taken over.
function M.register(name, fn)
    local reg = native('sampRegisterChatCommand')
    if not reg then return false end
    local unreg = native('sampUnregisterChatCommand')
    local myId, myName = me()
    if registered[name] then
        if unreg then pcall(unreg, name) end   -- ours already: replace the handler
    elseif defined(name) then
        local holder = holderState(name, myId, myName)
        if holder == 'gone' or holder == 'older' or holder == 'self' then
            if unreg then pcall(unreg, name) end
            L.warn('/%s was left registered by a script instance that is gone - taking it over', name)
        else
            L.warn('/%s is already registered by %s - not taken', name,
                holder == 'other' and 'another running script' or 'a script outside akacross')
            return false
        end
    end
    local ok, result = pcall(reg, name, fn)
    if not ok or result == false or defined(name) == false then
        L.warn('/%s could not be registered%s', name, ok and '' or (': ' .. tostring(result)))
        return false
    end
    recordHolder(name, myId)
    if not registered[name] then
        registered[name] = true
        order[#order + 1] = name
    end
    return true
end

--- unregister(name) -> true when it was ours; anyone else's is left alone.
function M.unregister(name)
    if not registered[name] then return false end
    forget(name)
    local unreg = native('sampUnregisterChatCommand')
    if unreg then pcall(unreg, name) end
    return true
end

--- onScriptTerminate: hand back every command this script registered - none
--- while the game quits.
function M.release(quitGame)
    local unreg = not quitGame and native('sampUnregisterChatCommand') or nil
    if unreg then
        local myId = me()
        for _, name in ipairs(order) do
            pcall(unreg, name)
            if holderOf(name) == myId then recordHolder(name, 0) end
        end
    end
    registered, order = {}, {}
end

--- The names registered, in order (a copy).
function M.list()
    local out = {}
    for i, name in ipairs(order) do out[i] = name end
    return out
end

--- True when this script registered `name`.
function M.owns(name) return registered[name] == true end

return M
