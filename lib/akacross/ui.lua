--[[
    akacross.ui - small UI helpers for settings panels: the Font Awesome icon
    lookup, the nine overlay pivots, the colour editor (ImVec4 config <->
    ImGui float[3]/[4]) and a font picker. lib/wanted/ui.lua re-exports it.

    Icons need both the codepoint table (fAwesome5, not 6: autobind ships
    fa-solid-900.ttf, Font Awesome 5, and fAwesome6 has no ICON_FA_ keys) and
    the glyphs merged into the mod's font atlas (the ENTRY merges the TTF).
    Missing either draws ImGui's '?', so `available` is false and callers
    fall back to text.
]]
local M = { _VERSION = '0.3.3' }

local imgui = require('akacross.mimgui')
local ffi = require('ffi')
local new, str = imgui.new, ffi.string

-- ------------------------------------------------------------------- icons
local fa
do
    local ok, mod = pcall(require, 'fAwesome5')
    if ok and type(mod) == 'table' and mod.ICON_FA_STAR then fa = mod end
end

-- The glyph file. getWorkingDirectory is asked through a pcall: a host test has
-- no such native, and no path just means no icon font.
M.iconFont = nil
do
    local ok, dir = pcall(function() return _G['getWorkingDirectory']() end)
    if ok and type(dir) == 'string' and dir ~= '' then
        M.iconFont = dir .. '\\resource\\fonts\\fa-solid-900.ttf'
    end
end

local haveFont = false
if M.iconFont then
    local f = io.open(M.iconFont, 'rb')
    if f then haveFont = true; f:close() end
end

--- True only when both halves are present; callers degrade to text otherwise.
M.available = (fa ~= nil) and haveFont
M.fa = fa
M.minRange = fa and fa.min_range or 0xF000
M.maxRange = fa and fa.max_range or 0xF83E

--- Why icons are unavailable (a one-line startup warning), nil when fine. Keyed
--- on `available`, so the two never disagree.
function M.unavailableReason()
    if M.available then return nil end
    if not fa then return 'fAwesome5 (lib/fAwesome5.lua) is missing' end
    if not M.iconFont then return 'the working directory could not be read' end
    if not haveFont then return ('the glyph file is missing (%s)'):format(M.iconFont) end
    return 'icons are disabled'
end

local iconCache = {}

--- "STAR" -> the glyph, or "" when icons are unavailable (a gap, not a '?').
--- Memoized.
function M.icon(name)
    local cached = iconCache[name]
    if cached then return cached end
    cached = (M.available and fa and fa['ICON_FA_' .. name]) or ''
    iconCache[name] = cached
    return cached
end

--- Test seam: force availability and drop the memoized glyphs.
function M._setAvailableForTest(v)
    M.available = v and (fa ~= nil)
    iconCache = {}
end

-- ------------------------------------------------------------------ pivots
-- The nine anchors a draggable overlay can be pinned to: an auto-sized window
-- grows away from its pivot (the wanted list, Bottom-Center, grows upward).
M.pivotTypes = {
    {name = 'Top-Left',      value = imgui.ImVec2(0.0, 0.0), icon = M.icon('ARROW_LEFT')},
    {name = 'Top-Center',    value = imgui.ImVec2(0.5, 0.0), icon = M.icon('ARROW_UP')},
    {name = 'Top-Right',     value = imgui.ImVec2(1.0, 0.0), icon = M.icon('ARROW_RIGHT')},
    {name = 'Center-Left',   value = imgui.ImVec2(0.0, 0.5), icon = M.icon('ARROW_LEFT')},
    {name = 'Center',        value = imgui.ImVec2(0.5, 0.5), icon = M.icon('SQUARE')},
    {name = 'Center-Right',  value = imgui.ImVec2(1.0, 0.5), icon = M.icon('ARROW_RIGHT')},
    {name = 'Bottom-Left',   value = imgui.ImVec2(0.0, 1.0), icon = M.icon('ARROW_LEFT')},
    {name = 'Bottom-Center', value = imgui.ImVec2(0.5, 1.0), icon = M.icon('ARROW_DOWN')},
    {name = 'Bottom-Right',  value = imgui.ImVec2(1.0, 1.0), icon = M.icon('ARROW_RIGHT')}
}

function M.comparePivots(a, b)
    return a.x == b.x and a.y == b.y
end

function M.findPivotIndex(pivot)
    for _, p in ipairs(M.pivotTypes) do
        if M.comparePivots(p.value, pivot) then
            return p.name .. ' ' .. p.icon
        end
    end
    return 'Unknown'
end

-- ------------------------------------------------------------------ colors
-- editColor(label, buf, colorVec, displayLabel, useAlpha): copies the ImVec4 into
-- the float buffer, draws, and copies back only on a change. -> true when the
-- user moved something (to resync dependent widgets this frame).
function M.editColor(label, buf, colorVec, displayLabel, useAlpha)
    buf[0], buf[1], buf[2] = colorVec.x, colorVec.y, colorVec.z
    if useAlpha then buf[3] = colorVec.w end

    local flags = imgui.ColorEditFlags.NoInputs + imgui.ColorEditFlags.NoLabel
        + (useAlpha and imgui.ColorEditFlags.AlphaBar or 0)
    -- The function is picked, then called once: `useAlpha and f() or g()`
    -- would run both editors on every frame the first returns false.
    local editor = useAlpha and 'ColorEdit4' or 'ColorEdit3'

    local changed = false
    if imgui[editor](label .. displayLabel, buf, flags) then
        colorVec.x, colorVec.y, colorVec.z = buf[0], buf[1], buf[2]
        if useAlpha then colorVec.w = buf[3] end
        changed = true
    end
    imgui.SameLine()
    imgui.Text(displayLabel)
    return changed
end


-- ------------------------------------------------------------------- fonts
--[[
    fontCombo(id, current, width) -> the name the user chose, or nil

    A filter box over fonts.families() (every family that round-trips to its
    own file, so it renders as its own label in both renderers): typing
    narrows the list, Enter commits the typed text as is, a click commits the
    row. Free text alone invited fonts that are not installed (two renderers,
    two substitutes) or symbol fonts (no glyphs).
]]
local fonts = require('akacross.fonts')

local FILTER_LEN = 48
local filterBufs = {}

local function filterBuf(id)
    local buf = filterBufs[id]
    if not buf then
        buf = new.char[FILTER_LEN]()
        filterBufs[id] = buf
    end
    return buf
end

-- Case-insensitive plain-text `contains` (font names hold `+`, `(`, `-`).
local function matches(name, needle)
    if needle == '' then return true end
    return name:lower():find(needle:lower(), 1, true) ~= nil
end

function M.fontCombo(id, current, width)
    current = tostring(current or '')
    local picked = nil

    if width then imgui.PushItemWidth(width) end
    -- The preview shows what is stored, even a font not in the list.
    if imgui.BeginCombo(id, current ~= '' and current or '<none>') then
        local buf = filterBuf(id)
        -- -1 fills what is left: a width derived from the popup's own width
        -- grows the popup every frame (it sizes to its content).
        imgui.PushItemWidth(-1)
        if imgui.InputText(id .. 'flt', buf, FILTER_LEN,
                           imgui.InputTextFlags.EnterReturnsTrue) then
            -- Enter commits the typed text as typed: the way to name a font
            -- the list cannot vouch for.
            local typed = str(buf)
            if typed ~= '' then picked = typed end
        end
        imgui.PopItemWidth()
        if imgui.IsWindowAppearing() then imgui.SetKeyboardFocusHere(-1) end

        imgui.Separator()

        -- One id per row (the index): ImGui takes everything after the first
        -- `##` as the id, so `name .. '##' .. id` made every row one widget.
        local needle = str(buf)
        local list = fonts.families()
        local shown = 0
        for i = 1, #list do
            local name = list[i].name
            if matches(name, needle) then
                shown = shown + 1
                if imgui.Selectable(name .. '##row' .. i, name == current) then
                    picked = name
                end
            end
        end

        -- An empty list says why: an unreadable Fonts directory or a filter
        -- that matches nothing.
        if shown == 0 then
            imgui.TextDisabled(#list == 0
                and 'No fonts could be listed - type a name above'
                or 'No match - press Enter to use it anyway')
        end

        imgui.EndCombo()
    end
    if width then imgui.PopItemWidth() end

    -- A pick that changes nothing returns nil.
    if picked == nil or picked == current then return nil end
    return picked
end

return M
