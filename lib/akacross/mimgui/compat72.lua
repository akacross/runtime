--[[
    akacross.mimgui.compat72 - make code written for mimgui 1.7.1 / ImGui 1.72
    run on the 1.92.8 build. Kept out of the bundle (generated imgui.lua and
    cdefs.lua are replaced wholesale on an upgrade).

    Mostly names: cimgui's overload suffixes changed (`PushIDStr` ->
    `PushID_Str`) and `_nonUDT2` variants are gone (structs now return by
    value). Draw-list strokes get the 1.72 argument order back explicitly
    (nil corner flags, any width): the bundle's heuristics cannot tell a
    corner mask from a thickness. PushFont, Combo, BeginChild and enum remaps
    stay in the bundle.

    Applied by akacross.mimgui.loader for 1.92.8 only; an alias the bundle
    already defines is skipped.
]]

local M = { _VERSION = '0.3.1' }
local OVERLOADS = {
    BeginChildID                         = 'BeginChild_ID',
    CollapsingHeaderBoolPtr              = 'CollapsingHeader_BoolPtr',
    ComboFnPtr                           = 'Combo_FnStrPtr',
    ComboStr                             = 'Combo_Str',
    GetIDPtr                             = 'GetID_Ptr',
    GetIDRange                           = 'GetID_StrStr',
    GetIDStr                             = 'GetID_Str',
    IsRectVisibleVec2                    = 'IsRectVisible_Vec2',
    ListBoxFnPtr                         = 'ListBox_FnStrPtr',
    ListBoxStr_arr                       = 'ListBox_Str_arr',
    MenuItemBool                         = 'MenuItem_Bool',
    MenuItemBoolPtr                      = 'MenuItem_BoolPtr',
    PlotHistogramFloatPtr                = 'PlotHistogram_FloatPtr',
    PlotHistogramFnPtr                   = 'PlotHistogram_FnFloatPtr',
    PlotLinesFnPtr                       = 'PlotLines_FnFloatPtr',
    PushIDInt                            = 'PushID_Int',
    PushIDPtr                            = 'PushID_Ptr',
    PushIDRange                          = 'PushID_StrStr',
    PushIDStr                            = 'PushID_Str',
    RadioButtonBool                      = 'RadioButton_Bool',
    RadioButtonIntPtr                    = 'RadioButton_IntPtr',
    SelectableBoolPtr                    = 'Selectable_BoolPtr',
    SetWindowCollapsedBool               = 'SetWindowCollapsed_Bool',
    SetWindowCollapsedStr                = 'SetWindowCollapsed_Str',
    SetWindowFocusStr                    = 'SetWindowFocus_Str',
    SetWindowPosStr                      = 'SetWindowPos_Str',
    SetWindowPosVec2                     = 'SetWindowPos_Vec2',
    SetWindowSizeStr                     = 'SetWindowSize_Str',
    SetWindowSizeVec2                    = 'SetWindowSize_Vec2',
    TreeNodeExPtr                        = 'TreeNodeEx_Ptr',
    TreeNodeExStr                        = 'TreeNodeEx_Str',
    TreeNodeExStrStr                     = 'TreeNodeEx_StrStr',
    TreeNodeExVPtr                       = 'TreeNodeExV_Ptr',
    TreeNodeExVStr                       = 'TreeNodeExV_Str',
    TreeNodePtr                          = 'TreeNode_Ptr',
    TreeNodeStr                          = 'TreeNode_Str',
    TreeNodeStrStr                       = 'TreeNode_StrStr',
    TreeNodeVPtr                         = 'TreeNodeV_Ptr',
    TreeNodeVStr                         = 'TreeNodeV_Str',
    TreePushPtr                          = 'TreePush_Ptr',
    TreePushStr                          = 'TreePush_Str',
    ValueBool                            = 'Value_Bool',
    ValueFloat                           = 'Value_Float',
    ValueInt                             = 'Value_Int',
    ValueUint                            = 'Value_Uint',
}

-- `Foo_nonUDT2` returned through an out-parameter; the plain name now returns
-- by value, so the alias is exact.
local NON_UDT = {
    CalcTextSize_nonUDT2                       = 'CalcTextSize',
    ColorConvertU32ToFloat4_nonUDT2            = 'ColorConvertU32ToFloat4',
    GetContentRegionAvail_nonUDT2              = 'GetContentRegionAvail',
    GetContentRegionMax_nonUDT2                = 'GetContentRegionMax',
    GetCursorPos_nonUDT2                       = 'GetCursorPos',
    GetCursorScreenPos_nonUDT2                 = 'GetCursorScreenPos',
    GetCursorStartPos_nonUDT2                  = 'GetCursorStartPos',
    GetFontTexUvWhitePixel_nonUDT2             = 'GetFontTexUvWhitePixel',
    GetItemRectMax_nonUDT2                     = 'GetItemRectMax',
    GetItemRectMin_nonUDT2                     = 'GetItemRectMin',
    GetItemRectSize_nonUDT2                    = 'GetItemRectSize',
    GetMouseDragDelta_nonUDT2                  = 'GetMouseDragDelta',
    GetMousePosOnOpeningCurrentPopup_nonUDT2   = 'GetMousePosOnOpeningCurrentPopup',
    GetMousePos_nonUDT2                        = 'GetMousePos',
    GetWindowContentRegionMax_nonUDT2          = 'GetWindowContentRegionMax',
    GetWindowContentRegionMin_nonUDT2          = 'GetWindowContentRegionMin',
    GetWindowPos_nonUDT2                       = 'GetWindowPos',
    GetWindowSize_nonUDT2                      = 'GetWindowSize',
}


-- Methods live on the FFI metatype. The 1.72 stroke contract, calling the new
-- C ABI directly (lib.ImDrawList_* for the new one); nothing per frame beyond
-- argument conversion.
local function strokeMethods(imgui)
    if imgui.lib == nil or imgui.ImDrawList == nil then return end
    local ok, methods = pcall(function() return imgui.ImDrawList.__index end)
    if not ok or type(methods) ~= 'table' or methods._akacrossStroke72 then return end
    local hasRect, rect = pcall(function() return imgui.lib.ImDrawList_AddRect end)
    local hasLine, line = pcall(function() return imgui.lib.ImDrawList_AddPolyline end)
    local hasStroke, stroke = pcall(function() return imgui.lib.ImDrawList_PathStroke end)
    if not (hasRect and rect and hasLine and line and hasStroke and stroke) then return end
    local closedFlag = imgui.DrawFlags.Closed
    local noCorners = imgui.DrawCornerFlags.None
    local function corners(flags)
        if flags == nil then return 0 end -- new ABI default: all corners
        if flags == 0 then return noCorners end -- old explicit zero: none
        if flags < 16 then return flags * 16 end -- old numeric corner masks
        return flags -- version-remapped DrawCornerFlags.* values
    end
    function methods:AddRect(a, b, col, rounding, roundingCorners, thickness)
        return rect(self, a, b, col, rounding or 0, thickness or 1, corners(roundingCorners))
    end
    function methods:AddPolyline(points, count, col, closed, thickness)
        return line(self, points, count, col, thickness, closed and closed ~= 0 and closedFlag or 0)
    end
    function methods:PathStroke(col, closed, thickness)
        return stroke(self, col, thickness or 1, closed and closed ~= 0 and closedFlag or 0)
    end
    methods._akacrossStroke72 = true
end

-- The bundle probes tex[0] in a pcall even for plain handles (two throws per
-- Image per frame). Known reference shapes are recognised by type; raw ids use
-- one scratch value (C takes ImTextureRef by value and keeps no address).
local function textureMethods(imgui)
    if imgui.lib == nil or imgui.ImDrawList == nil or imgui.ImTextureRef == nil then return end
    local ffi = require('ffi')
    local hasRef, refType = pcall(ffi.typeof, 'ImTextureRef')
    if not hasRef then return end
    local ok, methods = pcall(function() return imgui.ImDrawList.__index end)
    if not ok or type(methods) ~= 'table' or methods._akacrossTexture72 then return end
    local hasImage, image = pcall(function() return imgui.lib.ImDrawList_AddImage end)
    local hasQuad, quad = pcall(function() return imgui.lib.ImDrawList_AddImageQuad end)
    if not (hasImage and image and hasQuad and quad) then return end
    local refPtr, refArray = ffi.typeof('ImTextureRef*'), ffi.typeof('ImTextureRef[1]')
    local textureID, intptr = ffi.typeof('ImTextureID'), ffi.typeof('intptr_t')
    local scratch = ffi.new(refType)
    local lastID -- one raw handle, not an unbounded cache of released textures
    local function texture(value)
        if value == lastID then return scratch end
        -- istype(struct, pointer) is also true: unwrap pointers first.
        if ffi.istype(refPtr, value) or ffi.istype(refArray, value) then return value[0] end
        if ffi.istype(refType, value) then return value end
        scratch._TexData = nil
        if value == nil then
            scratch._TexID = 0
        elseif type(value) == 'number' or ffi.istype(textureID, value) then
            scratch._TexID = value
        else
            scratch._TexID = ffi.cast(textureID, ffi.cast(intptr, value))
        end
        lastID = value
        return scratch
    end
    local uv00, uv10 = imgui.ImVec2(0, 0), imgui.ImVec2(1, 0)
    local uv11, uv01 = imgui.ImVec2(1, 1), imgui.ImVec2(0, 1)
    function methods:AddImage(id, a, b, uvA, uvB, col)
        return image(self, texture(id), a, b, uvA or uv00, uvB or uv11, col or 4294967295)
    end
    function methods:AddImageQuad(id, a, b, c, d, uvA, uvB, uvC, uvD, col)
        return quad(self, texture(id), a, b, c, d,
            uvA or uv00, uvB or uv10, uvC or uv11, uvD or uv01, col or 4294967295)
    end

    -- Image widgets call the by-value C ABI directly, not the bundle's
    -- _coerce_tex.
    local hasWidget, imageWithBg = pcall(function() return imgui.lib.igImageWithBg end)
    if hasWidget and imageWithBg then
        local white, clear = imgui.ImVec4(1, 1, 1, 1), imgui.ImVec4(0, 0, 0, 0)
        local lib = imgui.lib
        function imgui.ImageWithBg(id, size, uvA, uvB, bg, tint)
            return imageWithBg(texture(id), size, uvA or uv00, uvB or uv11, bg or clear, tint or white)
        end
        function imgui.Image(id, size, uvA, uvB, tint, border)
            -- The 1.72 tint/border signature (the generated 1.92 Image drops
            -- both colours). No border keeps the style's border; an explicit
            -- one uses Dear ImGui's obsolete overload.
            if border == nil then
                return imageWithBg(texture(id), size, uvA or uv00, uvB or uv11, clear, tint or white)
            end
            local borderSize = border.w > 0 and math.max(1, imgui.GetStyle().ImageBorderSize) or 0
            lib.igPushStyleVar_Float(lib.ImGuiStyleVar_ImageBorderSize, borderSize)
            lib.igPushStyleColor_Vec4(lib.ImGuiCol_Border, border)
            imageWithBg(texture(id), size, uvA or uv00, uvB or uv11, clear, tint or white)
            lib.igPopStyleColor(1)
            lib.igPopStyleVar(1)
        end
    end
    methods._akacrossTexture72 = true
end

--- Apply to a loaded 1.92.8 package. Returns it, plus how many names it added.
function M.apply(mimgui)
    assert(type(mimgui) == 'table', 'compat72: expected the mimgui package')
    local added, missing = 0, {}
    local function alias(from, to)
        if mimgui[from] ~= nil then return end      -- the bundle already has it
        local target = mimgui[to]
        if target == nil then
            missing[#missing + 1] = from .. ' -> ' .. to
            return
        end
        mimgui[from] = target
        added = added + 1
    end
    for from, to in pairs(OVERLOADS) do alias(from, to) end
    for from, to in pairs(NON_UDT) do alias(from, to) end

    -- Reported, not thrown: a missing name nothing calls must not take the UI
    -- down at load.
    M.missing = missing
    strokeMethods(mimgui)
    textureMethods(mimgui)
    return mimgui, added
end

--- The names this file knows how to bridge, for the tests.
function M.names()
    local out = {}
    for from in pairs(OVERLOADS) do out[#out + 1] = from end
    for from in pairs(NON_UDT) do out[#out + 1] = from end
    table.sort(out)
    return out
end

return M
