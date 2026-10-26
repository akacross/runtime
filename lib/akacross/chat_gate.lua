-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.chat_gate - hides or rewrites a server line for the client only.
    A script of its own (loaded by import()) that every mod reaches through
    EXPORTS: mods mark a line while handling it, every other mod still gets
    the line as sent, and it is dropped or rewritten when samp.dll shows it
    (akacross.chat_hook; incoming RPCs do not reach scripts in load order).
    The rules are akacross.chat_gate_core's.

    No hook (an unchecked samp.dll build, or another hook first) means
    hide/replace answer false and clients hide lines themselves. The hook's
    callback lives in this state, so onScriptTerminate removes it.
]]
script_name('akacross.chat_gate')
script_version('0.2.1')

-- /perf (akacross.perf): first, so it sees this script's waits and handlers. Inert until /perf.
do local ok, perf = pcall(require, 'akacross.perf'); if ok then perf.setup{env = getfenv(1)} end end
-- Not 'work-in-pause': nothing here needs to run while paused.
local _VERSION = '0.2.2'

local core = require('akacross.chat_gate_core').new()
local hookM = require('akacross.chat_hook')

local gateLog do
    local ok, logM = pcall(require, 'akacross.log')
    gateLog = (ok and type(logM) == 'table' and logM.setup) and logM.setup{name = 'chat_gate'} or nil
end
local function log(level, fmt, ...)
    if gateLog and gateLog[level] then gateLog[level](fmt, ...)
    else print('[chat_gate] ' .. fmt:format(...)) end
end

-- SAMPFUNCS globals: integers shared by every script in the process.
local function globalInt(name)
    if not isSampfuncsGlobalVarDefined(name) then return 0 end
    local ok, value = getSampfuncsGlobalVar(name)
    return ok and value or 0
end

-- Which load of the gate this is: a reload keeps the same script id, so each
-- load bumps this shared counter and a client holding another number
-- reconnects.
local EPOCH_VAR = 'akacross_chat_gate_epoch'
local epoch = globalInt(EPOCH_VAR) + 1
setSampfuncsGlobalVar(EPOCH_VAR, epoch)

local hooked, hookProblem = false, 'not tried yet'
local reportedMiss = false

-- Called by samp.dll's handler for every server chat line, after every
-- script has had it. Returns 'drop', or a new colour and text, or nil.
local function onLine(color, text)
    local missBefore = core.lastMiss
    local result, newText = core:settle(color, text)
    if core.lastMiss ~= missBefore and not reportedMiss then
        reportedMiss = true -- once: the first is the evidence, the rest is noise
        local m = core.lastMiss
        log('info', 'a mark did not match its line: mark %s %q, line %s %q',
            tostring(m.markColor), m.markText:sub(1, 60), tostring(m.lineColor), m.lineText:sub(1, 60))
    end
    return result, newText
end

local function tryHook()
    if hooked then return true end
    local ok, problem = hookM.install(onLine)
    if ok then
        hooked, hookProblem = true, nil
        log('info', 'hooked samp.dll %s: lines are hidden for the client only', tostring(hookM.installed()))
        return true
    end
    hookProblem = tostring(problem)
    return false
end

EXPORTS = {}
function EXPORTS.epoch() return epoch end
-- Unhooked, the gate cannot act: false tells the client to hide it itself.
function EXPORTS.hide(color, text) return hooked and core:hide(color, text) or false end
function EXPORTS.replace(color, text, newColor, newText)
    return hooked and core:replace(color, text, newColor, newText) or false
end
function EXPORTS.version() return _VERSION end

function onScriptTerminate(s)
    -- By id: two handles to the same script need not be the same object.
    if s and s.id == thisScript().id then hookM.uninstall(); hooked = false end
end

-- /chatgate: what the gate has seen, for checking it in game.
local function report()
    local st = core.stats
    local say = function(text) sampAddChatMessage('{9A9A9A}[chat_gate]{FFFFFF} ' .. text, -1) end
    say(('v%s, load %d, %s'):format(_VERSION, epoch,
        hooked and ('hooked samp.dll ' .. tostring(hookM.installed())) or ('NOT hooked: ' .. tostring(hookProblem))))
    say(('lines seen %d, marks %d, hidden %d, rewritten %d, stale marks %d'):format(
        st.lines, st.marks, st.hidden, st.replaced, st.stale))
    local m = core.lastMiss
    if m then
        say(('last unmatched mark: %s "%s"'):format(tostring(m.markColor), m.markText:sub(1, 50)))
        say(('  met line: %s "%s"'):format(tostring(m.lineColor), m.lineText:sub(1, 50)))
    end
end

tryHook() -- usually samp.dll is already loaded; main() retries if not

function main()
    while not tryHook() and hookProblem:find('not loaded', 1, true) do wait(500) end
    if not hooked then log('warn', 'not hooked (%s); mods hide lines the old way', hookProblem) end
    while not isSampAvailable() do wait(100) end
    -- Ours by name: a reload must take it over from the dead copy.
    if sampIsChatCommandDefined('chatgate') then sampUnregisterChatCommand('chatgate') end
    sampRegisterChatCommand('chatgate', report)
    wait(-1)
end
