--[[
    akacross.interface - the Interface settings tab. Mods differ only in data:
    which overlay scales to offer, what to call the readout's factors, and
    anything mod-specific at the end.

    The UI scale is PENDING behind Apply/Revert: committing re-bakes the font
    atlas (a D3D rebuild), too costly per frame of a drag. An overlay scale is
    geometry and stays live; `onCommit` fires once when its drag ends (for an
    overlay with its own baked face).

        local ifaceM = require('akacross.interface')

        ifaceM.render{
            uiScale = Settings.uiScale,
            onApply = function() uiScaleDirty = true end,
            overlays = { {label = 'Mini map scale', ...} },
            factors  = { {label = 'Menus', value = ...}, ... },
            notes    = { 'line one', 'line two' },
            extras   = function() ... end,
        }

    After a config reset call resync(uiScale), or Apply would offer the
    pre-reset value back over the defaults.
]]

local M = { _VERSION = '0.2.1' }

local imgui = require('akacross.mimgui')
local scaleM = require('akacross.scale')
local imgui_funcs = require('akacross.imgui_funcs')
local style = require('akacross.style')
local windowOk, windowM = pcall(require, 'akacross.window')
if not windowOk or type(windowM) ~= 'table' or not windowM.setEditing then windowM = nil end

local new = imgui.new

-- One UI scale per script, so one buffer per state; seeded on first render
-- (at load the config still holds its defaults).
local pending = new.float[1](1.0)
local seeded = false

local UI_SCALE_MIN, UI_SCALE_MAX = 0.5, 2.0
local EPSILON = 0.001

--- Point the pending value back at the live one. Call after a config reset.
function M.resync(uiScale)
    if uiScale then pending[0] = uiScale[0] end
    seeded = true
end

--- The pending value, for a caller that wants to show it elsewhere.
function M.pendingScale() return pending[0] end

--[[
    render(opts)
        opts.uiScale   REQUIRED cdata float[1] - the mod's persisted UI scale
        opts.onApply   REQUIRED function - raise the mod's uiScaleDirty flag
                       (the re-bake happens in the before-frame hook)
        opts.overlays  list of independent scales, each:
                         {label, id, cdata, min, max, tooltip,
                          onChange  - fired live while dragging (geometry)
                          onCommit  - fired once when the drag ends (font re-bake)}
        opts.factors   list of {label, value} for the readout line; `value` is a
                       function returning a number, evaluated per frame
        opts.notes     list of strings printed dim under the readout
        opts.extras    function drawn last, for anything mod-specific
        opts.min, opts.max   the UI-scale slider's range (default 0.5 - 2.0)
]]
function M.render(opts)
    local uiScale = opts.uiScale
    if not seeded then
        pending[0] = uiScale[0]
        seeded = true
    end

    style.section("Interface")

    style.labelled("UI scale")
    imgui.SliderFloat("##IfaceUiScale", pending, opts.min or UI_SCALE_MIN, opts.max or UI_SCALE_MAX, "%.2fx")
    style.endLabelled()
    imgui_funcs.CustomTooltip(opts.scaleTooltip or
        "Size of this mod's windows, on top of the automatic resolution scaling.\n" ..
        "1.00 is auto only - already larger than design size on a display above 1080p.")

    -- Apply and Revert only when something is pending.
    imgui.SameLine()
    if math.abs(pending[0] - uiScale[0]) > EPSILON then
        if imgui.Button("Apply##IfaceUiScale") then
            uiScale[0] = pending[0]
            opts.onApply()
        end
        imgui_funcs.CustomTooltip("Rebuilds the font atlas at the new size.")
        imgui.SameLine()
        if imgui.Button("Revert##IfaceUiScale") then
            pending[0] = uiScale[0]
        end
    else
        imgui.TextDisabled("applied")
    end

    for _, ov in ipairs(opts.overlays or {}) do
        style.labelled(ov.label)
        if imgui.SliderFloat(("##Iface%s"):format(ov.id), ov.cdata,
                             ov.min or 0.4, ov.max or 3.0, "%.2fx") then
            if ov.onChange then ov.onChange() end
        end
        -- Drag end only: one re-bake, not one per frame.
        if ov.onCommit and imgui.IsItemDeactivatedAfterEdit() then ov.onCommit() end
        style.endLabelled()
        if ov.tooltip then imgui_funcs.CustomTooltip(ov.tooltip) end
    end

    M.layout()

    if opts.factors and #opts.factors > 0 then
        imgui.Spacing()
        local parts = {}
        for _, f in ipairs(opts.factors) do
            local ok, v = pcall(f.value)
            parts[#parts + 1] = ("%s: %.2fx"):format(f.label, (ok and v) or 0)
        end
        imgui.Text(table.concat(parts, "    "))
    end

    for _, line in ipairs(opts.notes or {}) do
        imgui.TextDisabled(line)
    end

    if opts.extras then
        local ok, err = pcall(opts.extras)
        if not ok then imgui.TextDisabled("extras failed: " .. tostring(err)) end
    end
end

-- layout(): the Layout section - move and resize this mod's on-screen elements,
-- or every mod's. render() draws it when the mod has any; others call it.
function M.layout()
    if not windowM or not windowM.hasEditables() then return end
    style.section("Layout")
    local scope = windowM.editScope()
    if imgui.Button((scope == 'local' and "Done editing" or "Edit layout") .. "##IfaceLayoutLocal") then
        windowM.setEditing('local', scope ~= 'local')
    end
    imgui_funcs.CustomTooltip("Move and resize this mod's on-screen elements.")
    imgui.SameLine()
    if imgui.Button((scope == 'global' and "Done editing all" or "Edit all mods") .. "##IfaceLayoutGlobal") then
        windowM.setEditing('global', scope ~= 'global')
    end
    imgui_funcs.CustomTooltip("Move and resize every mod's on-screen elements at once.\n/layout does the same from anywhere.")
    imgui.TextDisabled(scope and "Drag an outlined element to move it, scroll over it to resize. Escape finishes."
        or "Elements only move while you edit the layout.")
end

return M
