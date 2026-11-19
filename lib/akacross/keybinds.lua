--[[
    akacross.keybinds - the click-then-press keybind editor.

    A bind is autobind's shape:

        Keybinds.GearUp = {Toggle = new.bool(true),
                           Keys = {VK_MENU, VK_G},
                           Types = {'KeyDown', 'KeyPressed'}}

    Keys is the chord in press order; Types is per key: 'KeyDown' for held
    modifiers, the trigger type for the last one.

    Wired through akacross.hotkeys' set, never by hand:

        bindSet:render()                                  -- the tab
        if bindSet:message(msg, wparam, lparam) then return end   -- onWindowMessage

    onWindowMessage is the only place a press arrives once, with its VK,
    before the game acts on it (polling in a render pass catches the click
    that armed the rebind). State is per Lua state, so two mods never capture
    each other's keys.
]]

local M = { _VERSION = '0.4.4' }

local imgui = require('akacross.mimgui')
local scaleM = require('akacross.scale')
local imgui_funcs = require('akacross.imgui_funcs')
local style = require('akacross.style')
local vk = require('vkeys')
local hotkeys = require('akacross.hotkeys')

-- Abbreviations ("ALT + M"), keyed on the names lib/vkeys.lua returns;
-- keybinds_test checks every entry against it.
local KEY_SHORT = {
    ['Left Ctrl']  = 'LCTRL',  ['Right Ctrl']  = 'RCTRL',
    ['Left Shift'] = 'LSHIFT', ['Right Shift'] = 'RSHIFT',
    ['Left Alt']   = 'LALT',   ['Right Alt']   = 'RALT',
    ['Alt'] = 'ALT', ['Ctrl'] = 'CTRL', ['Shift'] = 'SHIFT',
    ['Space'] = 'SPACE', ['Esc'] = 'ESC',
    -- Named as the game's controls menu names them.
    ['Left Button'] = 'MOUSE1', ['Right Button'] = 'MOUSE2',
    ['Middle Button'] = 'MOUSE3',
    ['X Button 1'] = 'MOUSE4', ['X Button 2'] = 'MOUSE5',
}
M.KEY_SHORT = KEY_SHORT

local function keyName(id)
    local ok, name = pcall(vk.id_to_name, id)
    if not ok or not name then return ('#%d'):format(tonumber(id) or 0) end
    return KEY_SHORT[name] or name
end

--- "ALT + M", or "unbound".
local function bindLabel(bind)
    if not bind or #bind.Keys == 0 then return "unbound" end
    local parts = {}
    for _, id in ipairs(bind.Keys) do parts[#parts + 1] = keyName(id) end
    return table.concat(parts, " + ")
end

M.keyName = keyName
M.bindLabel = bindLabel

--[[
    Default chords: cjc's reset cannot restore binds, because the config's
    `clear` hook empties Keys/Types before cjc snapshots the defaults. So the
    entry captures them first:

        local DEFAULTS = keybindsM.captureDefaults(Keybinds)   -- before cfg:load()
        ...
        cfg:load()
        if keybindsM.noneBound(Keybinds) then                  -- legacy repair
            keybindsM.restoreDefaults(Keybinds, DEFAULTS)
            cfg:save('keybinds')
        end

    Toggle (cdata) is not captured: restoring keys must not re-enable a bind
    the player switched off.
]]

--- Snapshot the chords as they ship. Call BEFORE the config set loads.
M.captureDefaults = hotkeys.captureDefaults
M.restoreDefaults = hotkeys.restoreDefaults
M.noneBound = hotkeys.noneBound
M.clearSaved = hotkeys.clearSaved
M.poller = hotkeys.poller

-- Which bind is currently capturing, or nil.
local capturing = nil
local capturePressed = {}

-- An armed rebind lapses when its editor is not drawn: render() stamps the
-- clock, and a capture undrawn for LAPSE seconds is dropped at the next ask.
local LAPSE = 0.5
local lastDrawn = -math.huge
local clock = os.clock
local function lapse()
    if capturing and clock() - lastDrawn > LAPSE then
        capturing, capturePressed = nil, {}
    end
end
--- Test seam: the clock lapse() reads.
function M._setClock(fn) clock = fn or os.clock end

local MODIFIERS = {[16]=true,[17]=true,[18]=true,[160]=true,[161]=true,
                   [162]=true,[163]=true,[164]=true,[165]=true}

-- Generic Shift/Ctrl/Alt (16/17/18) are what a message usually carries.
-- The side is the scan code (Shift) or the extended bit (Ctrl, Alt).
local VK_SHIFT, VK_LSHIFT, VK_RSHIFT = 16, 160, 161
local VK_CONTROL, VK_LCONTROL, VK_RCONTROL = 17, 162, 163
local VK_MENU, VK_LMENU, VK_RMENU = 18, 164, 165
local SCAN_LSHIFT, SCAN_RSHIFT = 0x2A, 0x36

local function msgBits(lparam)
    local l = tonumber(lparam) or 0
    if l < 0 then l = l + 0x100000000 end
    return l
end

local function scanCode(lparam)
    return math.floor(msgBits(lparam) / 0x10000) % 0x100
end

local function extended(lparam)
    return math.floor(msgBits(lparam) / 0x1000000) % 2 == 1
end

-- Host tests have no user32. In game this is the same question GTA asks.
local getKeyState
do
    local ffi = require('ffi')
    pcall(ffi.cdef, 'short __stdcall GetKeyState(int vk);')
    local loaded, user32 = pcall(ffi.load, 'user32')
    if loaded then
        local got, fn = pcall(function() return user32.GetKeyState end)
        if got and fn then
            getKeyState = function(vk)
                local okc, r = pcall(fn, vk)
                return okc and tonumber(r) or 0
            end
        end
    end
end

local function rightDown(vk)
    return getKeyState and getKeyState(vk) < 0
end

--- Generic modifier -> the left or right virtual key. A specific one is kept.
function M.side(wparam, lparam)
    if wparam == VK_LSHIFT or wparam == VK_RSHIFT
        or wparam == VK_LCONTROL or wparam == VK_RCONTROL
        or wparam == VK_LMENU or wparam == VK_RMENU then
        return wparam
    end
    if wparam == VK_SHIFT then
        local scan = scanCode(lparam)
        if scan == SCAN_RSHIFT then return VK_RSHIFT end
        if scan == SCAN_LSHIFT then return VK_LSHIFT end
        if rightDown(VK_RSHIFT) and not rightDown(VK_LSHIFT) then return VK_RSHIFT end
        return VK_LSHIFT
    end
    if wparam == VK_CONTROL then
        if extended(lparam) or (lparam == nil and rightDown(VK_RCONTROL) and not rightDown(VK_LCONTROL)) then
            return VK_RCONTROL
        end
        return VK_LCONTROL
    end
    if wparam == VK_MENU then
        if extended(lparam) or (lparam == nil and rightDown(VK_RMENU) and not rightDown(VK_LMENU)) then
            return VK_RMENU
        end
        return VK_LMENU
    end
    return wparam
end

-- Above both capture paths, being a local. The chord is complete on its last
-- key's WM_KEYDOWN, with that key still down: the keys just bound settle until
-- all are released (or SETTLE_MAX seconds), and akacross.hotkeys fires nothing
-- meanwhile - or binding a menu key would close the menu at once.
local SETTLE_MAX = 2
local settling, settleUntil = nil, 0

local function finishChord()
    local bind = capturing.bind
    bind.Keys, bind.Types = {}, {}
    settling = {}
    for i, id in ipairs(capturePressed) do
        bind.Keys[i] = id
        bind.Types[i] = (i < #capturePressed) and 'KeyDown' or capturing.trigger
        settling[i] = id
    end
    settleUntil = clock() + SETTLE_MAX
    capturing, capturePressed = nil, {}
end

--- isSettling() -> true from a bind until its keys are all released.
function M.isSettling()
    if not settling then return false end
    local isDown = _G.isKeyDown
    local held = clock() < settleUntil and type(isDown) == 'function'
    if held then
        held = false
        for _, id in ipairs(settling) do
            local ok, down = pcall(isDown, id)
            if ok and down then held = true; break end
        end
    end
    if not held then settling = nil end
    return held
end


--- captureKey(vkey) -> consumed. From the entry's onWindowMessage while a
--- rebind is armed; true when the key was taken.
function M.captureKey(vkey)
    lapse()
    if not capturing then return false end

    -- ESC abandons: a bind on ESC would be nearly impossible to undo in game.
    if vkey == 27 then
        capturing, capturePressed = nil, {}
        return true
    end

    -- Modifiers accumulate; the first non-modifier ends the chord (ALT+G).
    for _, id in ipairs(capturePressed) do
        if id == vkey then return true end -- already in the chord
    end
    capturePressed[#capturePressed + 1] = vkey

    -- every key but the last is a hold; the last is the trigger
    if not MODIFIERS[vkey] then finishChord() end
    return true
end

-- Feed a Windows message into the active rebind. The caller decides whether
-- chat/dialog focus permits capture and consumes the message when true.
-- A modifier alone (press Shift, release it) is a finished bind. The same
-- modifier held into another key is still the start of a chord (SHIFT + G).
function M.captureMessage(msg, wparam, lparam)
    local key = M.side(wparam, lparam)
    if msg == 256 or msg == 260 then -- WM_KEYDOWN / WM_SYSKEYDOWN
        return capturing ~= nil and M.captureKey(key)
    end
    if msg ~= 257 and msg ~= 261 then return false end -- WM_KEYUP / WM_SYSKEYUP
    lapse()
    -- Releasing a modifier with no other key finishes the bind. Left and
    -- right may not share a code between down and up; side() makes them.
    if not capturing or not MODIFIERS[key] or #capturePressed == 0 then return false end
    for _, id in ipairs(capturePressed) do
        if not MODIFIERS[id] then return false end
    end
    finishChord()
    return true
end

--- Test seam: arm a rebind without an ImGui frame.
function M._arm(bind, trigger)
    capturing = {bind = bind, trigger = trigger or 'KeyPressed'}
    capturePressed = {}
    lastDrawn = clock()
end

--[[
    Mouse buttons in a chord: the five with a virtual key (VK_LBUTTON 1,
    VK_RBUTTON 2, VK_MBUTTON 4, VK_XBUTTON1 5, VK_XBUTTON2 6), captured by
    polling ImGui (onWindowMessage sees no clicks). Not the wheel: a bind is
    polled for its held state, and the wheel has none. A mouse button always
    ends the chord (ALT+MOUSE1, never MOUSE1+ALT).
]]
local IMGUI_MOUSE_VK = {[0] = 1, [1] = 2, [2] = 4, [3] = 5, [4] = 6}

-- Held from a captured click until the mouse is released: ImGui buttons act
-- on release, which would re-arm the row under the cursor.
local swallowClicks = false

--- Poll ImGui for a mouse press while a rebind is armed: at the top of
--- render(), before any widget claims the press.
local function pollMouseCapture()
    if swallowClicks and imgui_funcs.mouseAllUp() then swallowClicks = false end
    if not capturing then return end

    local button = imgui_funcs.mouseCapture(false)
    if not button then return end
    local id = IMGUI_MOUSE_VK[button]
    if not id then return end

    for _, held in ipairs(capturePressed) do
        if held == id then return end
    end
    capturePressed[#capturePressed + 1] = id
    finishChord()
    swallowClicks = true
end

function M.isCapturing() lapse(); return capturing ~= nil end

--- Abandon an armed rebind (a window closing under the editor).
function M.cancel() capturing, capturePressed, settling = nil, {}, nil end

--[[
    render(binds, rows, extras)
        binds:  the mod's Keybinds table
        rows:   { {key = 'GearUp', label = 'Shift Up', desc = '...',
                   trigger = 'KeyPressed'}, ... }
                `trigger` is the last key's Type: 'KeyPressed' fires once per
                press, 'KeyDown' every frame it is held (the clutch).
        extras: optional function drawn under the rows (per-bind options)
    A row whose key is missing from `binds` is skipped.
]]
function M.render(binds, rows, extras)
    lastDrawn = clock()
    pollMouseCapture()
    style.section("Keybinds")

    for _, row in ipairs(rows) do
        local bind = binds[row.key]
        if bind then
            imgui.Checkbox(("##%s_on"):format(row.key), bind.Toggle)
            imgui_funcs.CustomTooltip("Enable or disable this bind without clearing it.")
            imgui.SameLine()
            imgui.Text(row.label)
            imgui.SameLine(scaleM.f(180))

            local armed = capturing and capturing.bind == bind
            local caption = armed and "press a key..." or bindLabel(bind)
            if imgui.Button(("%s##%s_key"):format(caption, row.key), imgui.ImVec2(scaleM.f(170), 0))
               and not swallowClicks then
                if armed then
                    capturing, capturePressed = nil, {}
                else
                    capturing = {bind = bind, trigger = row.trigger or 'KeyPressed'}
                    capturePressed = {}
                    imgui_funcs.mouseCaptureReset()
                end
            end
            imgui_funcs.CustomTooltip(armed
                and "Press the key, chord or mouse button to bind. ESC cancels."
                or "Click, then press a key, chord or mouse button.\nHold modifiers first (ALT, CTRL, SHIFT). The wheel cannot be bound.")

            imgui.SameLine()
            if imgui.Button(("Clear##%s_clr"):format(row.key)) and not swallowClicks then
                bind.Keys, bind.Types = {}, {}
                if armed then capturing, capturePressed = nil, {} end
            end

            if row.desc then
                imgui.TextDisabled(row.desc)
            end
            imgui.Spacing()
        end
    end

    if extras then
        style.section("Options")
        local ok, err = pcall(extras)
        if not ok then imgui.TextDisabled("options failed: " .. tostring(err)) end
    end
end

return M
