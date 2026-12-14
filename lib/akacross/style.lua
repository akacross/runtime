--[[
    akacross.style - the shared ImGui theme and layout helpers, so every mod
    looks like one family. Metrics go through akacross.scale (the panel grows
    with the UI factor); fractions (alignment, alpha) stay as they are.
]]

local M = { _VERSION = '0.11.0' }

local imgui = require('akacross.mimgui')
local scaleM = require('akacross.scale')
-- For TextColoredRGB (window titles carry {RRGGBB} tokens); requires only
-- mimgui, so no cycle.
local imgui_funcs = require('akacross.imgui_funcs')

local ImVec2, ImVec4 = imgui.ImVec2, imgui.ImVec4

-- Some mimgui releases bind BeginTabItem without publishing TabItemFlags; the
-- C enum value is stable, so it stands in.
local TAB_SET_SELECTED = imgui.TabItemFlags
    and imgui.TabItemFlags.SetSelected or 2

-- The default accent: autobind's purple.
local ACCENT       = {0.62, 0.36, 0.86}
local ACCENT_DIM   = {0.44, 0.26, 0.62}

local function rgba(c, a) return ImVec4(c[1], c[2], c[3], a or 1.0) end
local function grey(v, a) return ImVec4(v, v, v, a or 1.0) end

M.ACCENT = ACCENT

-- apply() takes an optional accent (autobind's is a user setting); without
-- one the palette is the shared purple.

-- Accepts {r,g,b} or anything with .x/.y/.z (an ImVec4 out of a colour picker).
local function toAccent(c)
    if type(c) ~= 'table' and type(c) ~= 'cdata' then return nil end
    local ok, r, g, b = pcall(function() return c.x, c.y, c.z end)
    if ok and r then return {r, g, b} end
    if type(c) == 'table' and c[1] then return {c[1], c[2], c[3]} end
    return nil
end

-- Colours derived from the active accent (section heading, card edge and
-- title), rebuilt by apply(). Draw-list colours are 0xAABBGGRR, not the
-- 0xAARRGGBB used elsewhere in this file.
local function abgr(c, a)
    return math.floor((a or 1.0) * 255) * 0x1000000
         + math.floor(c[3] * 255) * 0x10000
         + math.floor(c[2] * 255) * 0x100
         + math.floor(c[1] * 255)
end

-- A live ImVec4 (off the style or a caller) packed for the draw list
-- (0xAABBGGRR); `abgr` above takes a palette entry.
local function packABGR(c)
    return math.floor(c.w * 255) * 0x1000000
         + math.floor(c.z * 255) * 0x10000
         + math.floor(c.y * 255) * 0x100
         + math.floor(c.x * 255)
end

-- Close button: transparent at rest so the glyph sits on the bar; lit on hover.
local TRANSPARENT  = ImVec4(0, 0, 0, 0)
local CLOSE_HOVER  = ImVec4(0.85, 0.25, 0.25, 0.85)
local CLOSE_ACTIVE = ImVec4(0.70, 0.18, 0.18, 1.00)
local ACTION_REST  = ImVec4(1, 1, 1, 0.00)
local ACTION_HOVER = ImVec4(1, 1, 1, 0.16)
local ACTION_ACTIVE= ImVec4(1, 1, 1, 0.28)
local ACTION_LIT   = ImVec4(1, 1, 1, 0.22)
local WHITE        = ImVec4(1, 1, 1, 1)

-- The close glyph is a plain X: a shared widget cannot know whether the
-- caller's font atlas merged the icon range. A mod that has the glyph passes
-- opts.closeIcon.
local CLOSE_ICON = 'X'

local SECTION_TEXT, CARD_EDGE, CARD_TEXT
local function deriveAccentColors(A)
    SECTION_TEXT = rgba(A, 0.95)
    CARD_EDGE    = abgr(A)
    CARD_TEXT    = rgba(A, 1.0)
end
deriveAccentColors(ACCENT)

--- Apply the theme. Cheap enough to re-run on a scale change, and it must be:
--- every metric below is in scaled pixels.
---
--- accent     the LIVE colour: check marks, slider grabs, the active tab
---            underline, section headings, the card edge. Small marks.
--- accentDim  optional, the RESTING FILL: tabs, headers, hovers, borders,
---            separators, selection. Large areas.
function M.apply(accent, accentDim)
    -- Two roles: A for what is live (small marks), D for large resting fills
    -- (a full-strength accent tab is loud). D follows A when not given;
    -- with neither, the shared purple pair.
    local A = toAccent(accent) or ACCENT
    local D = toAccent(accentDim) or toAccent(accent) or ACCENT_DIM
    deriveAccentColors(A)

    imgui.SwitchContext()
    local s = imgui.GetStyle()

    -- Metrics: rounded frames and real padding.
    s.WindowRounding        = scaleM.f(6)
    s.WindowBorderSize      = scaleM.f(1)
    s.WindowPadding         = scaleM.v2(14, 12)
    s.WindowTitleAlign      = ImVec2(0.5, 0.5)
    s.ChildRounding         = scaleM.f(4)
    s.FrameRounding         = scaleM.f(4)
    s.FramePadding          = scaleM.v2(8, 4)
    s.ItemSpacing           = scaleM.v2(9, 7)
    s.ItemInnerSpacing      = scaleM.v2(7, 5)
    s.IndentSpacing         = scaleM.f(14)
    s.ScrollbarSize         = scaleM.f(12)
    s.ScrollbarRounding     = scaleM.f(6)
    s.GrabMinSize           = scaleM.f(11)
    s.GrabRounding          = scaleM.f(4)
    s.TabRounding           = scaleM.f(4)
    s.PopupRounding         = scaleM.f(4)
    s.ColumnsMinSpacing     = scaleM.f(6)     -- 0.3.0: autobind's element rows use Columns(7)
    s.ButtonTextAlign       = ImVec2(0.5, 0.5)
    s.AntiAliasedLines      = true
    s.AntiAliasedFill       = true
    s.Alpha                 = 1.0

    local c = s.Colors
    local C = imgui.Col

    c[C.Text]                  = grey(0.90)
    c[C.TextDisabled]          = grey(0.48)
    c[C.WindowBg]              = ImVec4(0.07, 0.07, 0.09, 0.97)
    c[C.ChildBg]               = ImVec4(0.00, 0.00, 0.00, 0.00)
    c[C.PopupBg]               = ImVec4(0.09, 0.09, 0.11, 0.98)
    c[C.Border]                = rgba(D, 0.55)
    c[C.BorderShadow]          = ImVec4(0, 0, 0, 0)

    c[C.FrameBg]               = ImVec4(0.16, 0.15, 0.19, 1.00)
    c[C.FrameBgHovered]        = rgba(D, 0.55)
    c[C.FrameBgActive]         = rgba(D, 0.80)

    c[C.TitleBg]               = ImVec4(0.10, 0.09, 0.12, 1.00)
    c[C.TitleBgActive]         = rgba(D, 0.85)
    c[C.TitleBgCollapsed]      = ImVec4(0.10, 0.09, 0.12, 0.75)
    c[C.MenuBarBg]             = ImVec4(0.12, 0.11, 0.14, 1.00)

    c[C.ScrollbarBg]           = ImVec4(0.06, 0.06, 0.08, 0.60)
    c[C.ScrollbarGrab]         = grey(0.28)
    c[C.ScrollbarGrabHovered]  = rgba(D, 0.80)
    c[C.ScrollbarGrabActive]   = rgba(A, 0.90)

    c[C.CheckMark]             = rgba(A, 1.00)
    c[C.SliderGrab]            = rgba(A, 0.85)
    c[C.SliderGrabActive]      = rgba(A, 1.00)

    c[C.Button]                = ImVec4(0.19, 0.18, 0.23, 1.00)
    c[C.ButtonHovered]         = rgba(D, 0.90)
    c[C.ButtonActive]          = rgba(A, 0.95)

    c[C.Header]                = rgba(D, 0.65)
    c[C.HeaderHovered]         = rgba(D, 0.85)
    c[C.HeaderActive]          = rgba(A, 0.90)

    c[C.Separator]             = rgba(D, 0.40)
    c[C.SeparatorHovered]      = rgba(A, 0.70)
    c[C.SeparatorActive]       = rgba(A, 0.95)

    c[C.ResizeGrip]            = ImVec4(0, 0, 0, 0)
    c[C.ResizeGripHovered]     = rgba(D, 0.60)
    c[C.ResizeGripActive]      = rgba(A, 0.80)

    -- Guarded: the tab enums moved across ImGui versions.
    pcall(function()
        c[C.Tab]                = ImVec4(0.14, 0.13, 0.17, 1.00)
        c[C.TabHovered]         = rgba(D, 0.85)
        c[C.TabActive]          = rgba(D, 1.00)
        c[C.TabUnfocused]       = ImVec4(0.12, 0.11, 0.14, 1.00)
        c[C.TabUnfocusedActive] = ImVec4(0.16, 0.15, 0.19, 1.00)
    end)

    c[C.PlotLines]             = rgba(A, 0.90)
    c[C.PlotLinesHovered]      = rgba(A, 1.00)
    c[C.PlotHistogram]         = rgba(A, 0.90)
    c[C.PlotHistogramHovered]  = rgba(A, 1.00)
    c[C.TextSelectedBg]        = rgba(D, 0.55)
end

-- ---------------------------------------------------------------------------
-- Layout helpers
-- ---------------------------------------------------------------------------

-- section(title): a titled divider, so headings do not read as more labels.
-- SECTION_TEXT is built per apply(), not per call (no ImVec4 per heading).

-- Uppercased captions, interned: no string per heading per frame. Keyed on
-- the original, so a computed title pays once per distinct string.
local sectionTitles = setmetatable({}, {__mode = 'k'})

function M.section(title)
    local caption = sectionTitles[title]
    if not caption then
        caption = title:upper()
        sectionTitles[title] = caption
    end
    imgui.Spacing()
    imgui.PushStyleColor(imgui.Col.Text, SECTION_TEXT)
    imgui.Text('%s', caption)
    imgui.PopStyleColor()
    imgui.Separator()
    imgui.Spacing()
end

--[[
    card(opts) - the status card at the top of a settings window: is the
    feature on, in what mode, what stops it.

    opts.title    REQUIRED function -> string. The headline, in the accent
                  colour. Usually the master on/off state.
    opts.onClick  optional. Makes the headline clickable (the master toggle).
    opts.tooltip  optional string, shown when the headline is hovered.
    opts.right    optional function -> string. Right-aligned, dim: which
                  config, server or profile.
    opts.status   optional function -> string. Second line, dim: why the
                  feature is or is not working.
    opts.height   optional design px, default CARD_H.

    Every callback runs once per frame: return a cached string, never format
    in it. Painted on the window draw list (no style stack to leak if the
    body below throws).
]]
local CARD_H, CARD_PAD = 54, 12

local pA, pB = ImVec2(0, 0), ImVec2(0, 0)
local clickSize = ImVec2(0, 0)

local function fillRect(dl, x1, y1, x2, y2, col, rounding)
    pA.x, pA.y = x1, y1
    pB.x, pB.y = x2, y2
    dl:AddRectFilled(pA, pB, col, rounding or 0)
end

-- The fill is fixed; the edge and title follow the accent.
local CARD_BG = abgr({0.11, 0.10, 0.14})

function M.card(opts)
    local dl    = imgui.GetWindowDrawList()
    local org   = imgui.GetCursorScreenPos()
    local x0    = imgui.GetCursorPosX()
    local avail = imgui.GetContentRegionAvail().x
    local pad   = scaleM.f(CARD_PAD)
    local h     = scaleM.f(opts.height or CARD_H)

    fillRect(dl, org.x, org.y, org.x + avail, org.y + h, CARD_BG, scaleM.f(6))
    -- The accent bar down the left edge, inset top and bottom (a marker, not
    -- a border).
    fillRect(dl, org.x, org.y + scaleM.f(7), org.x + scaleM.f(3),
             org.y + h - scaleM.f(7), CARD_EDGE, scaleM.f(1.5))

    imgui.SetCursorPosY(imgui.GetCursorPosY() + scaleM.f(8))

    local title = opts.title()
    imgui.SetCursorPosX(x0 + pad)
    imgui.PushStyleColor(imgui.Col.Text, CARD_TEXT)
    if opts.onClick then
        -- Sized to the text, so the right-hand fact is not a click target.
        clickSize.x, clickSize.y = imgui.CalcTextSize(title).x, 0
        if imgui.Selectable(title, false, 0, clickSize) then opts.onClick() end
    else
        imgui.Text('%s', title)
    end
    imgui.PopStyleColor()
    if opts.tooltip and imgui.IsItemHovered() then imgui.SetTooltip('%s', opts.tooltip) end

    if opts.right then
        local text = opts.right()
        imgui.SameLine()
        imgui.SetCursorPosX(x0 + avail - imgui.CalcTextSize(text).x - pad)
        imgui.TextDisabled('%s', text)
    end

    if opts.status then
        imgui.SetCursorPosX(x0 + pad)
        imgui.TextDisabled('%s', opts.status())
    end

    imgui.SetCursorPosY(imgui.GetCursorPosY() + scaleM.f(10))
end

--[[
    titleBar(opts) - a full-bleed title bar across the top of the current
    window, in screen coordinates (GetWindowPos/GetWindowSize), so it spans
    the window whatever the padding, scroll or ImGui version.

    opts.title      REQUIRED string. May carry {RRGGBB} colour tokens.
    opts.align      'left' (default), 'center' or 'right'; anything else reads
                    as 'left'.
    opts.height     design px, default TITLEBAR_H.
    opts.scaledHeight  an already-scaled height, used as is. Pass the same
                    number given to akacross.window as `titlebarHeight`: the
                    drag zone and the bar must be one height.
    opts.color      ImVec4 bar fill. Defaults to the active accent.
    opts.textColor  ImVec4 for the close glyph. Default white.
    opts.onClose    function or nil. With one, a close button is drawn at the
                    right and called when clicked. Without, no button.
    opts.closeIcon  the glyph for that button; the caller owns the icon set.
    opts.closeTip   tooltip for it, default "Close (ESC)".
    opts.actions    optional list of extra square buttons, drawn immediately
                    left of the close button (or at the right edge if there
                    is no close). Each:
                      id       string, used in the ImGui id
                      icon     glyph; defaults to '?'
                      tip      tooltip
                      onClick  function
                      lit      if true, the button stays highlighted at rest
                               so a latched mode (cursor released, etc.) is
                               visible on the bar

    Returns the height it consumed; the cursor is left just below the bar.
]]
local TITLEBAR_H = 30
local TITLE_INSET_X, TITLE_INSET_Y = 10, 6

local tbA, tbB = ImVec2(0, 0), ImVec2(0, 0)
local tbBtn = ImVec2(0, 0)
local tbCursor = ImVec2(0, 0)

-- The window's width as a number (GetWindowSize made an ImVec2 per call).
local function windowWidth()
    if imgui.GetWindowWidth then return imgui.GetWindowWidth() end
    return imgui.GetWindowSize().x
end

function M.titleBar(opts)
    local dl   = imgui.GetWindowDrawList()
    local wpos = imgui.GetWindowPos()
    local wszX = windowWidth()
    local style = imgui.GetStyle()   -- once: each call boxed a new pointer
    local h    = opts.scaledHeight or scaleM.f(opts.height or TITLEBAR_H)

    -- Only the top corners are rounded (they follow WindowRounding; the
    -- bottom joins the body). imgui.PushClipRect widens the window's clip
    -- (inset by WindowPadding) for both the draw list and the widgets, so the
    -- fill reaches the corners and the close button is not culled.
    local fill = opts.color or CARD_TEXT
    tbA.x, tbA.y = wpos.x, wpos.y
    tbB.x, tbB.y = wpos.x + wszX, wpos.y + h
    imgui.PushClipRect(tbA, tbB, false)
    dl:AddRectFilled(tbA, tbB, packABGR(fill),
        style.WindowRounding, imgui.DrawFlags.RoundTop)

    -- Title text, vertically centred, placed here rather than through
    -- TextColoredRGB's align: that aligns within the padded content region
    -- from the cursor, and the bar spans the window's true width.
    local actions = type(opts.actions) == 'table' and opts.actions or nil
    local nAct = actions and #actions or 0
    local nRight = nAct + (opts.onClose and 1 or 0)

    local inset  = scaleM.f(TITLE_INSET_X)
    local titleX = inset
    if opts.align == 'center' or opts.align == 'right' then
        -- Strips {RRGGBB} tokens before measuring (a bare CalcTextSize counts
        -- them).
        local textW = imgui_funcs.calcTextSize(opts.title).x
        -- The furthest right the title may start: clear of every square on
        -- the right. Too long to centre, it slides left.
        local maxX = wszX - inset - nRight * h - textW
        local want = opts.align == 'center' and (wszX - textW) * 0.5 or maxX
        titleX = math.max(math.min(want, maxX), inset)
    end
    tbCursor.x = wpos.x + titleX
    tbCursor.y = wpos.y + (h - imgui.GetTextLineHeight()) * 0.5
    imgui.SetCursorScreenPos(tbCursor)
    imgui_funcs.TextColoredRGB(opts.title)

    local btn = h                     -- square, flush with the bar
    tbBtn.x, tbBtn.y = btn, btn

    -- Actions sit left of close, glyphs on the bar, in list order.
    if nAct > 0 then
        local closeSlots = opts.onClose and 1 or 0
        for i = 1, nAct do
            local act = actions[i]
            local fromRight = closeSlots + (nAct - i + 1)
            tbCursor.x = wpos.x + wszX - fromRight * btn
            tbCursor.y = wpos.y
            imgui.SetCursorScreenPos(tbCursor)
            imgui.PushStyleColor(imgui.Col.Button, act.lit and ACTION_LIT or ACTION_REST)
            imgui.PushStyleColor(imgui.Col.ButtonHovered, ACTION_HOVER)
            imgui.PushStyleColor(imgui.Col.ButtonActive, ACTION_ACTIVE)
            imgui.PushStyleColor(imgui.Col.Text, opts.textColor or WHITE)
            local id = '##akaTitleAct' .. tostring(act.id or i)
            if imgui.Button((act.icon or '?') .. id, tbBtn) then
                if act.onClick then act.onClick() end
            end
            imgui.PopStyleColor(4)
            if act.tip and imgui.IsItemHovered() then
                imgui.SetTooltip('%s', act.tip)
            end
        end
    end

    if opts.onClose then
        tbCursor.x = wpos.x + wszX - btn
        tbCursor.y = wpos.y
        imgui.SetCursorScreenPos(tbCursor)
        -- Transparent: the glyph sits on the painted bar.
        imgui.PushStyleColor(imgui.Col.Button, TRANSPARENT)
        imgui.PushStyleColor(imgui.Col.ButtonHovered, CLOSE_HOVER)
        imgui.PushStyleColor(imgui.Col.ButtonActive, CLOSE_ACTIVE)
        imgui.PushStyleColor(imgui.Col.Text, opts.textColor or WHITE)
        if imgui.Button((opts.closeIcon or CLOSE_ICON) .. '##akaTitleClose', tbBtn) then
            opts.onClose()
        end
        imgui.PopStyleColor(4)
        if imgui.IsItemHovered() then
            imgui.SetTooltip('%s', opts.closeTip or 'Close (ESC)')
        end
    end

    imgui.PopClipRect()

    -- Leave the cursor below the bar, back at the window's padded left edge.
    tbCursor.x = wpos.x + style.WindowPadding.x
    tbCursor.y = wpos.y + h + style.ItemSpacing.y
    imgui.SetCursorScreenPos(tbCursor)
    return h
end

--[[
    tabs(list, activeIndex) -> newIndex
    ImGui's native tab bar (themed by apply()) with an index in and out, for
    callers that render the body after the strip. Entries are strings or
    tables with `label`/`title`; PushIDInt keeps '#' legal in captions. The
    list must be stable across frames.
]]
local tabState = setmetatable({}, {__mode = 'k'})
local nextTabId = 0

local function tabLabel(tab)
    if type(tab) == 'table' then return tab.label or tab.title or '?' end
    return tostring(tab)
end

function M.tabs(list, activeIndex)
    if type(list) ~= 'table' or #list == 0 then return activeIndex end

    local requested = math.floor(tonumber(activeIndex) or 1)
    if requested < 1 then requested = 1 end
    if requested > #list then requested = #list end

    local state = tabState[list]
    if not state then
        nextTabId = nextTabId + 1
        state = {active = nil, id = nextTabId}
        tabState[list] = state
    end

    local selected = requested
    local force = state.active ~= requested
    imgui.PushID(state.id)
    if imgui.BeginTabBar('##akaTabs') then
        for i = 1, #list do
            imgui.PushID(i)
            local flags = force and i == requested
                and TAB_SET_SELECTED or 0
            if imgui.BeginTabItem(tabLabel(list[i]), nil, flags) then
                selected = i
                imgui.EndTabItem()
            end
            imgui.PopID()
        end
        imgui.EndTabBar()
    end
    imgui.PopID()
    state.active = selected
    return selected
end

--[[
    tabBodySize([minDesign]) -> ImVec2 for a tab's child body: what
    GetContentRegionAvail leaves inside a tab item, minus one footer row
    (button, spacing, window padding). Measured, never guessed - guessed
    offsets clipped footers whenever the theme changed. The floor (default
    120 design px) gives a short window a scrolling body, not a negative one.
    A non-number argument (tabBodies passes the tab) means the default. One
    reused vector: callers hand it to BeginChild on the spot.
]]
local tabBody = ImVec2(0, 0)
local TAB_BODY_MIN = 120

function M.tabBodySize(minDesign)
    if type(minDesign) ~= 'number' then minDesign = TAB_BODY_MIN end
    local avail = imgui.GetContentRegionAvail()
    local st = imgui.GetStyle()
    local footer = imgui.GetFrameHeightWithSpacing() + st.ItemSpacing.y + st.WindowPadding.y
    tabBody.x = 0
    tabBody.y = math.max(avail.y - footer, scaleM.i(minDesign))
    return tabBody
end

-- Native tab bar whose entries own child bodies. `bodySize` may be an ImVec2
-- or a function evaluated only for the visible tab. Optional tab.flags pass
-- through to BeginTabItem, including one-frame SetSelected requests.
function M.tabBodies(id, childPrefix, list, bodySize)
    if not imgui.BeginTabBar(id) then return end
    for _, tab in ipairs(list) do
        if imgui.BeginTabItem(tab.label or tab.title or '?', nil, tab.flags or 0) then
            local size = type(bodySize) == 'function' and bodySize(tab) or bodySize
            if imgui.BeginChild(childPrefix .. tostring(tab.id or tab.label), size) then
                tab.draw()
            end
            imgui.EndChild()
            imgui.EndTabItem()
        end
    end
    imgui.EndTabBar()
end

-- badge(text, tooltip, muted): a compact inline status word in the theme's
-- accent or disabled colour. Both strings are data, never format strings.
function M.badge(text, tooltip, muted)
    if muted then
        imgui.TextDisabled('%s', text)
    else
        imgui.PushStyleColor(imgui.Col.Text, CARD_TEXT)
        imgui.Text('%s', text)
        imgui.PopStyleColor()
    end
    if tooltip and imgui.IsItemHovered() then imgui.SetTooltip('%s', tooltip) end
end

-- Label in a fixed-width gutter, then the control, so rows line up. LABEL_W
-- (design px) is exported for rows whose left side is not a label (a
-- checkbox, a heading); scale it at the call site.
local LABEL_W = 150
M.LABEL_W = LABEL_W
function M.labelled(text, tooltipFn)
    imgui.Text('%s', text)
    if tooltipFn then tooltipFn() end
    imgui.SameLine(scaleM.f(LABEL_W))
    imgui.PushItemWidth(scaleM.f(210))
end

function M.endLabelled()
    imgui.PopItemWidth()
end

-- footer{save, reset, close, extra, resetLabel}: a settings window's Save /
-- Reset to defaults / Close row under a separator. Draw it outside every child
-- so it cannot scroll away. `extra` draws more buttons after Save; `resetLabel`
-- shortens the Reset caption for a crowded row. Build it once and call the
-- result each frame; `close` is a function because a config reset can replace
-- the window's open flag.
function M.footer(o)
    local save, reset, close, extra = o.save, o.reset, o.close, o.extra
    assert(save and reset and close, 'akacross.style.footer: save, reset and close are required')
    local resetLabel = o.resetLabel or 'Reset to defaults'
    return function()
        imgui.Separator()
        if imgui.Button('Save') then save() end
        if extra then imgui.SameLine(); extra() end
        imgui.SameLine()
        if imgui.Button(resetLabel) then reset() end
        imgui.SameLine()
        if imgui.Button('Close') then close() end
    end
end

--- Checkbox whose caption carries its own state ("Enable On" / "Enable Off"),
--- on a grid so a row of them lines up.
function M.toggle(label, id, cdata, column)
    if column and column > 1 then imgui.SameLine(scaleM.f(20 + (column - 1) * 175)) end
    imgui.Checkbox(("%s %s##%s"):format(label, cdata[0] and "On" or "Off", id), cdata)
end

return M
