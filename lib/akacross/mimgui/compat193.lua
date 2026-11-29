--[[
    akacross.mimgui.compat193 - run code written for the 1.93.1 build on the
    1.92.8 and 1.72 builds: 1.93 names, dispatchers, enums and argument shapes.

    What 1.72 cannot do (tables, dynamic font sizes, multi-select, ...) stays
    missing: callers feature-test it. A name the bundle already defines is
    never replaced, except the draw-list strokes, which take both argument
    orders on every build (see strokes()).

    Applied by akacross.mimgui.loader: names and enums on 1.72 and 1.92.8,
    draw-list methods on every build.
]]

local M = { _VERSION = '0.1.0' }
local ffi = require('ffi')
local band, bor, rshift = bit.band, bit.bor, bit.rshift

-- 1.93 overload names whose 1.72 spelling drops the underscore.
local RENAMED = {
    'BeginChild_ID', 'CollapsingHeader_BoolPtr', 'Combo_Str', 'GetColorU32_U32', 'GetColorU32_Vec4',
    'GetID_Ptr', 'GetID_Str', 'IsRectVisible_Vec2', 'MenuItem_Bool', 'MenuItem_BoolPtr',
    'PlotHistogram_FloatPtr', 'PushID_Int', 'PushID_Ptr', 'PushID_Str', 'PushStyleColor_U32',
    'PushStyleVar_Float', 'PushStyleVar_Vec2', 'RadioButton_Bool', 'RadioButton_IntPtr',
    'Selectable_BoolPtr', 'SetWindowCollapsed_Bool', 'SetWindowCollapsed_Str', 'SetWindowFocus_Str',
    'SetWindowPos_Str', 'SetWindowPos_Vec2', 'SetWindowSize_Str', 'SetWindowSize_Vec2',
    'TreeNodeExV_Ptr', 'TreeNodeExV_Str', 'TreeNodeEx_Ptr', 'TreeNodeEx_Str', 'TreeNodeEx_StrStr',
    'TreeNodeV_Ptr', 'TreeNodeV_Str', 'TreeNode_Ptr', 'TreeNode_Str', 'TreeNode_StrStr',
    'TreePush_Ptr', 'TreePush_Str', 'Value_Bool', 'Value_Float', 'Value_Int', 'Value_Uint',
}

-- 1.93 values. On 1.72 they are this layer's own: the strokes translate them.
local DRAW_FLAGS = {
    None = 0, RoundTopLeft = 16, RoundTopRight = 32, RoundBottomLeft = 64, RoundBottomRight = 128,
    RoundNone = 256, RoundAll = 240, RoundTop = 48, RoundBottom = 192, RoundLeft = 80, RoundRight = 160,
    Closed = 512, JoinMiter = 1024, CapSquare = 2048, AAFill = 4096, AALines = 8192, AALineEnds = 16384,
    StrokeInside = 131072, StrokeCenter = 262144, StrokeCenterBiased = 393216, StrokeOutside = 524288,
    StrokeLegacy = 917504, TextNoPixelSnap = 1048576,
}
local CHILD_FLAGS = {
    None = 0, Borders = 1, AlwaysUseWindowPadding = 2, ResizeX = 4, ResizeY = 8, AutoResizeX = 16,
    AutoResizeY = 32, AlwaysAutoResize = 64, FrameStyle = 128, NavFlattened = 256,
}
local MOUSE_BUTTON = { Left = 0, Right = 1, Middle = 2, COUNT = 5 }
-- 1.93 colour names 1.72 spells differently.
local COL_72 = {
    TabSelected = 'TabActive', TabDimmed = 'TabUnfocused', TabDimmedSelected = 'TabUnfocusedActive',
    NavCursor = 'NavHighlight',
}
-- 1.93 enum tables 1.72 lacks, built over the 1.72 constants that exist.
local ENUMS_72 = {
    TabBarFlags = 'ImGuiTabBarFlags_', TabItemFlags = 'ImGuiTabItemFlags_',
    ColorEditFlags = 'ImGuiColorEditFlags_', DragDropFlags = 'ImGuiDragDropFlags_',
}

local function constTable(name, values)
    return setmetatable({}, { __index = function(_, k)
        local v = values[k]
        if v == nil then error('unknown imgui enum ' .. name .. k, 2) end
        return v
    end })
end

local function libEnum(lib, prefix)
    return setmetatable({}, { __index = function(_, k)
        local ok, v = pcall(function() return lib[prefix .. k] end)
        if not ok or v == nil then error('unknown imgui enum ' .. prefix .. k, 2) end
        return v
    end })
end

local function isInt(v) return type(v) == 'number' and v == math.floor(v) end
-- 1.93 flags never use bits 0-3; path flags start at Closed (512).
local function isFlags(v) return v == 0 or (isInt(v) and v >= 16 and v % 16 == 0) end
local function isPathFlags(v) return v == 0 or (isInt(v) and v >= 512 and v % 16 == 0) end
-- A 1.72 corner mask (0 = none, 1..15 = corners) as 1.93 flags; larger values
-- already are.
local function cornersToFlags(m)
    if m == nil then return 0 end
    if m == 0 then return DRAW_FLAGS.RoundNone end
    if m < 16 then return m * 16 end
    return m
end

--[[
    The ambiguous strokes, resolved by argument shape:
      AddRect(a, b, col, rounding, thickness, flags)          1.93
      AddRect(a, b, col, rounding, corners, thickness)        1.72
        a 6th argument that is 1.93 flags (0 or a multiple of 16) or a
        non-integer 5th means 1.93; a nil 5th with a 6th means 1.72; five
        arguments are 1.93 (thickness).
      AddPolyline(points, n, col, thickness, flags) / PathStroke(col, thickness, flags)
        a boolean `closed`, or a numeric one followed by a 1.72 thickness,
        means 1.72.
      AddRectFilled / PathRect(..., rounding, flags)
        1..15 is a 1.72 corner mask; 0 and multiples of 16 are 1.93.
]]
local function rectArgs(x5, x6)
    if x6 == nil then return x5 or 1, 0 end
    if x5 == nil then return x6, 0 end
    if not isInt(x5) or isFlags(x6) then return x5, x6 end
    return x6, cornersToFlags(x5)
end
local function pathArgs(x, y)
    if type(x) == 'boolean' then return y or 1, x and DRAW_FLAGS.Closed or 0 end
    if x == nil then return y or 1, 0 end
    if y == nil or isPathFlags(y) then return x, y or 0 end
    return y, x ~= 0 and DRAW_FLAGS.Closed or 0
end
local function fillArgs(x)
    if x == nil then return 0 end
    if isInt(x) and x > 0 and x < 16 then return x * 16 end
    return x
end

-- 1.93 flags to the 1.72 ABI: corner mask (all = 15) and the closed bool.
local function flagsTo72(f)
    local r = band(f, 0x1F0)
    local corners = r == 0 and 15 or (band(r, 0x100) ~= 0 and 0 or rshift(band(r, 0xF0), 4))
    return corners, band(f, 512) ~= 0
end

local function strokes(mimgui, build)
    local lib = mimgui.lib
    local ok, methods = pcall(function() return mimgui.ImDrawList.__index end)
    if not ok or type(methods) ~= 'table' or methods._akacrossStrokes then return end
    local rect, line, stroke = lib.ImDrawList_AddRect, lib.ImDrawList_AddPolyline, lib.ImDrawList_PathStroke
    local fill, pathRect = lib.ImDrawList_AddRectFilled, lib.ImDrawList_PathRect
    if build == '1.72' then
        function methods:AddRect(a, b, col, rounding, x5, x6)
            local thickness, flags = rectArgs(x5, x6)
            return rect(self, a, b, col, rounding or 0, (flagsTo72(flags)), thickness)
        end
        function methods:AddPolyline(points, count, col, x, y)
            local thickness, flags = pathArgs(x, y)
            return line(self, points, count, col, band(flags, 512) ~= 0, thickness)
        end
        function methods:PathStroke(col, x, y)
            local thickness, flags = pathArgs(x, y)
            return stroke(self, col, band(flags, 512) ~= 0, thickness)
        end
        function methods:AddRectFilled(a, b, col, rounding, x)
            return fill(self, a, b, col, rounding or 0, (flagsTo72(fillArgs(x))))
        end
        function methods:PathRect(a, b, rounding, x)
            return pathRect(self, a, b, rounding or 0, (flagsTo72(fillArgs(x))))
        end
    else
        -- 1.92.8 knows only the round and closed bits.
        local mask = build == '1.93.1' and 0xFFFFFFFF or 0x3F0
        function methods:AddRect(a, b, col, rounding, x5, x6)
            local thickness, flags = rectArgs(x5, x6)
            return rect(self, a, b, col, rounding or 0, thickness, band(flags, mask))
        end
        function methods:AddPolyline(points, count, col, x, y)
            local thickness, flags = pathArgs(x, y)
            return line(self, points, count, col, thickness, band(flags, mask))
        end
        function methods:PathStroke(col, x, y)
            local thickness, flags = pathArgs(x, y)
            return stroke(self, col, thickness, band(flags, mask))
        end
        function methods:AddRectFilled(a, b, col, rounding, x)
            return fill(self, a, b, col, rounding or 0, band(fillArgs(x), mask))
        end
        function methods:PathRect(a, b, rounding, x)
            return pathRect(self, a, b, rounding or 0, band(fillArgs(x), mask))
        end
    end
    methods._akacrossStrokes = true
end

-- 1.93's trailing flags on methods older builds bind straight to C.
local function trailingFlags(mimgui, build)
    if build == '1.93.1' then return end
    local lib = mimgui.lib
    local ok, methods = pcall(function() return mimgui.ImDrawList.__index end)
    if not ok or type(methods) ~= 'table' or methods._akacrossTrailing then return end
    local convex, fillConvex = lib.ImDrawList_AddConvexPolyFilled, lib.ImDrawList_PathFillConvex
    function methods:AddConvexPolyFilled(points, count, col) return convex(self, points, count, col) end
    function methods:PathFillConvex(col) return fillConvex(self, col) end
    if build == '1.72' then
        -- 1.72 has no automatic segment count: 0 draws nothing there.
        local circle, circleFilled = lib.ImDrawList_AddCircle, lib.ImDrawList_AddCircleFilled
        local function segments(radius, n)
            if n and n > 2 then return n end
            local r = math.max(radius, 0.5)
            local s = math.ceil(math.pi / math.acos(1 - math.min(0.3, r) / r))
            return math.max(12, math.min(512, s + s % 2))
        end
        function methods:AddCircle(c, radius, col, n, thickness)
            return circle(self, c, radius, col, segments(radius, n), thickness or 1)
        end
        function methods:AddCircleFilled(c, radius, col, n)
            return circleFilled(self, c, radius, col, segments(radius, n))
        end
        function methods:AddNgon(c, radius, col, n, thickness)
            return circle(self, c, radius, col, n, thickness or 1)
        end
        function methods:AddNgonFilled(c, radius, col, n)
            return circleFilled(self, c, radius, col, n)
        end
        local bezier = lib.ImDrawList_AddBezierCurve
        function methods:AddBezierCubic(p1, p2, p3, p4, col, thickness, n)
            return bezier(self, p1, p2, p3, p4, col, thickness or 1, n or 0)
        end
        function methods:AddBezierQuadratic(p1, p2, p3, col, thickness, n)
            local c1 = mimgui.ImVec2(p1.x + (p2.x - p1.x) * 2 / 3, p1.y + (p2.y - p1.y) * 2 / 3)
            local c2 = mimgui.ImVec2(p3.x + (p2.x - p3.x) * 2 / 3, p3.y + (p2.y - p3.y) * 2 / 3)
            return bezier(self, p1, c1, c2, p3, col, thickness or 1, n or 0)
        end
    end
    methods._akacrossTrailing = true
end

-- 1.93's type-dispatched overloads, missing on 1.72.
local function dispatchers(mimgui, add)
    add('PushID', function(a, b)
        if type(a) == 'string' then
            if b ~= nil then return mimgui.PushIDRange(a, b) end
            return mimgui.PushIDStr(a)
        end
        if type(a) == 'number' then return mimgui.PushIDInt(a) end
        return mimgui.PushIDPtr(a)
    end)
    add('GetID', function(a, b)
        if type(a) == 'string' then
            if b ~= nil then return mimgui.GetIDRange(a, b) end
            return mimgui.GetIDStr(a)
        end
        return mimgui.GetIDPtr(a)
    end)
    add('RadioButton', function(label, a, b)
        if type(a) == 'boolean' then return mimgui.RadioButtonBool(label, a) end
        return mimgui.RadioButtonIntPtr(label, a, b)
    end)
    add('MenuItem', function(label, shortcut, selected, enabled)
        if enabled == nil then enabled = true end
        if type(selected) == 'cdata' then return mimgui.MenuItemBoolPtr(label, shortcut, selected, enabled) end
        return mimgui.MenuItemBool(label, shortcut, selected or false, enabled)
    end)
    add('TreeNode', function(a, fmt, ...)
        if fmt ~= nil then
            if type(a) == 'string' then return mimgui.TreeNodeStrStr(a, fmt, ...) end
            return mimgui.TreeNodePtr(a, fmt, ...)
        end
        return mimgui.TreeNodeStr(a)
    end)
    add('PushStyleVar', function(idx, v)
        if type(v) == 'number' then return mimgui.PushStyleVarFloat(idx, v) end
        return mimgui.PushStyleVarVec2(idx, v)
    end)
    -- The tint moved to ImageWithBg; a visible background is filled first.
    add('ImageWithBg', function(tex, size, uv0, uv1, bg, tint)
        if bg ~= nil and bg.w > 0 then
            local p = mimgui.GetCursorScreenPos()
            mimgui.GetWindowDrawList():AddRectFilled(p, mimgui.ImVec2(p.x + size.x, p.y + size.y),
                mimgui.GetColorU32Vec4(bg))
        end
        return mimgui.Image(tex, size, uv0, uv1, tint)
    end)
end

-- BeginChild(id, size, childFlags, windowFlags) and PushFont(font, size) on 1.72.
local function childAndFont(mimgui)
    local beginChild, beginChildID, endChild = mimgui.BeginChild, mimgui.BeginChildID, mimgui.EndChild
    local pushFont, popFont, setScale = mimgui.PushFont, mimgui.PopFont, mimgui.SetWindowFontScale
    local lib = mimgui.lib
    local frames = {}   -- per open child: pushed style counts, or false
    local function open(fn, id, size, child, flags)
        flags = flags or 0
        if type(child) ~= 'number' then
            frames[#frames + 1] = false
            return fn(id, size, child or false, flags)
        end
        if band(child, CHILD_FLAGS.AlwaysUseWindowPadding) ~= 0 then
            flags = bor(flags, lib.ImGuiWindowFlags_AlwaysUseWindowPadding)
        end
        local frame = band(child, CHILD_FLAGS.FrameStyle) ~= 0
        if frame then
            local style = mimgui.GetStyle()
            mimgui.PushStyleColor(lib.ImGuiCol_ChildBg, style.Colors[lib.ImGuiCol_FrameBg])
            mimgui.PushStyleVarFloat(lib.ImGuiStyleVar_ChildRounding, style.FrameRounding)
            mimgui.PushStyleVarFloat(lib.ImGuiStyleVar_ChildBorderSize, style.FrameBorderSize)
            mimgui.PushStyleVarVec2(lib.ImGuiStyleVar_WindowPadding, style.FramePadding)
        end
        frames[#frames + 1] = frame
        return fn(id, size, band(child, CHILD_FLAGS.Borders) ~= 0 or frame, flags)
    end
    rawset(mimgui, 'BeginChild', function(id, size, child, flags)
        if type(id) == 'number' then return open(beginChildID, id, size, child, flags) end
        return open(beginChild, id, size, child, flags)
    end)
    rawset(mimgui, 'BeginChildID', function(id, size, child, flags) return open(beginChildID, id, size, child, flags) end)
    rawset(mimgui, 'EndChild', function()
        endChild()
        local frame = table.remove(frames)
        if frame then
            mimgui.PopStyleVar(3)
            mimgui.PopStyleColor(1)
        end
    end)

    -- 1.72 fonts are baked at one size: another size scales the window's
    -- font for the push, and PopFont puts the scale back.
    local scales = {}
    rawset(mimgui, 'PushFont', function(font, size)
        pushFont(font)
        local scale = false
        if font ~= nil and size and size > 0 and font.FontSize > 0 and math.abs(size - font.FontSize) > 0.01 then
            scale = size / font.FontSize
            setScale(scale)
        end
        scales[#scales + 1] = scale
    end)
    rawset(mimgui, 'PopFont', function()
        popFont()
        if table.remove(scales) then setScale(1) end
    end)
end

-- 1.93 enum names on the older builds.
local function enums(mimgui, build, add)
    local lib = mimgui.lib
    if build == '1.72' then
        add('DrawFlags', constTable('ImDrawFlags_', DRAW_FLAGS))
        add('ChildFlags', constTable('ImGuiChildFlags_', CHILD_FLAGS))
        add('MouseButton', constTable('ImGuiMouseButton_', MOUSE_BUTTON))
        for name, prefix in pairs(ENUMS_72) do add(name, libEnum(lib, prefix)) end
        local col = mimgui.Col
        rawset(mimgui, 'Col', setmetatable({}, { __index = function(_, k) return col[COL_72[k] or k] end }))
    else
        -- 1.92.8: Round* is spelled RoundCorners*; the 1.93-only bits mean nothing there.
        local draw = mimgui.DrawFlags
        rawset(mimgui, 'DrawFlags', setmetatable({}, { __index = function(_, k)
            if k:find('^Round') and not k:find('^RoundCorners') then return draw['RoundCorners' .. k:sub(6)] end
            if k:find('^Stroke') or k:find('^AA') or k == 'JoinMiter' or k == 'CapSquare' or k == 'TextNoPixelSnap' then
                return 0
            end
            return draw[k]
        end }))
    end
end

--- Apply to a loaded package. build: '1.72', '1.92.8' or '1.93.1'.
--- Returns it, plus how many names it added.
function M.apply(mimgui, build)
    assert(type(mimgui) == 'table', 'compat193: expected the mimgui package')
    local added, missing = 0, {}
    local function add(name, value)
        if mimgui[name] ~= nil then return end
        rawset(mimgui, name, value)
        added = added + 1
    end
    if build == '1.72' then
        for _, name in ipairs(RENAMED) do
            local old = name:gsub('_', '')
            if mimgui[name] == nil then
                if mimgui[old] ~= nil then add(name, mimgui[old]) else missing[#missing + 1] = name end
            end
        end
        dispatchers(mimgui, add)
        childAndFont(mimgui)
    end
    if build ~= '1.93.1' then enums(mimgui, build, add) end
    M.missing = missing
    strokes(mimgui, build)
    trailingFlags(mimgui, build)
    return mimgui, added
end

--- For the tests.
M.RENAMED = RENAMED
M.DRAW_FLAGS = DRAW_FLAGS
M.rectArgs, M.pathArgs, M.fillArgs, M.flagsTo72 = rectArgs, pathArgs, fillArgs, flagsTo72

return M
