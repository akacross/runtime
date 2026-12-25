-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.chat_gate_client - a mod's handle on the chat gate, instead of
    returning false (or a rewritten table) from onServerMessage:

        local gate = require('akacross.chat_gate_client').new()
        -- main loop: gate:pump()
        function sampev.onServerMessage(color, text)
            -- whatever you would have returned: nil, false, or {clr, text}
            return gate:route(color, text, handle(color, text))
        end

    When the gate cannot take a line, route() returns the mod's own answer,
    so a missing or crashed gate costs the old behaviour. Only pump() (main
    loop) connects: import() mid-dispatch would load the gate mid-line. The
    gate settles lines in samp.dll's handler (core.dll), after every script,
    and refuses marks when not hooked.
]]
-- The gate this module import()s, shipped with every mod that requires this
-- file; the manifest generator reads SHIPS from the source.
local SHIPS = { 'akacross/chat_gate.lua' } -- luacheck: ignore
local M = {_VERSION = '0.2.4'}
local okProtocol, protocol = pcall(require, 'akacross.host_protocol')
-- the host protocol these calls belong to (akacross.host_protocol)
M.PROTOCOL = 1
-- pump() checks a connected gate this often (s): script.find each frame cost
-- 0.04 ms and 64 KB/s. hide/replace still check before every mark.
M.RECHECK = 0.5
M.HOST = 'akacross.chat_gate'

function M.new(env)
    env = env or {}
    local find = env.find or function() return script.find(M.HOST) end
    local clock = env.clock or os.clock
    local connect = env.connect or function()
        -- the gate hooks samp.dll's chat handler: 32-bit only
        if require('akacross.platform').x64 then error('no chat gate on 64-bit', 0) end
        return import(getWorkingDirectory() .. '\\lib\\akacross\\chat_gate.lua')
    end
    -- The gate's load counter (see chat_gate.lua). nil when it cannot be read.
    local currentEpoch = env.epoch or function()
        if type(isSampfuncsGlobalVarDefined) ~= 'function'
            or not isSampfuncsGlobalVarDefined('akacross_chat_gate_epoch') then return nil end
        local ok, value = getSampfuncsGlobalVar('akacross_chat_gate_epoch')
        return ok and value or nil
    end

    local api, hostId, hostEpoch, retry, tried, recheck = nil, nil, nil, 0, nil, 0
    local client = {}

    -- A reloaded gate keeps its script id, so the load counter shows whether
    -- `api` reaches a dead copy (its marks never settle). A gate too old to
    -- report one is trusted by id.
    local function live()
        if not api then return false end
        local host = find()
        if host and host.id == hostId
            and (hostEpoch == nil or currentEpoch() == hostEpoch) then return true end
        api, hostId, hostEpoch = nil, nil, nil -- reloaded or gone: pump() reconnects
        return false
    end

    local function identity(host)
        return host and (tostring(host.id) .. ':' .. tostring(currentEpoch())) or nil
    end

    --- Connect or reconnect. Call from the main loop, never from an event.
    function client:pump()
        if api and clock() < recheck then return true end
        if live() then recheck = clock() + M.RECHECK; return true end
        local host = find()
        -- A gate that only reloaded is reconnected at once; anything else waits
        -- out the retry.
        local moved = host ~= nil and identity(host) ~= tried
        if not moved and clock() < retry then return false end
        retry = clock() + 2
        local ok, found = pcall(connect)
        host = find()
        tried = identity(host)
        if ok and found and host and (not okProtocol or protocol.check(found, M.PROTOCOL)) then -- import's proxy: truthy, type unpromised
            local okEpoch, epoch = pcall(function() return found.epoch() end)
            api, hostId = found, host.id
            hostEpoch = okEpoch and type(epoch) == 'number' and epoch or nil
            return true
        end
        return false
    end

    local function call(name, ...)
        if not live() then return false end
        local ok, result = pcall(function(...) return api[name](...) end, ...)
        if not ok then api, hostId, hostEpoch = nil, nil, nil; return false end
        return result == true
    end

    --- Hide this line from the client only. False: hide it yourself.
    function client:hide(color, text) return call('hide', color, text) end

    --- Show the client this instead; others see the original. False: rewrite it yourself.
    function client:replace(color, text, newColor, newText)
        return call('replace', color, text, newColor, newText)
    end

    -- route(color, text, result) -> what onServerMessage should return. `result`
    -- is the mod's own answer (nil, false, {clr, text}); taken by the gate, the
    -- line goes on untouched (nil), else `result` comes back.
    function client:route(color, text, result)
        if result == false then
            if self:hide(color, text) then return nil end
        elseif type(result) == 'table' and type(result[1]) == 'number' and type(result[2]) == 'string' then
            if self:replace(color, text, result[1], result[2]) then return nil end
        end
        return result
    end

    function client:connected() return live() end

    return client
end

return M
