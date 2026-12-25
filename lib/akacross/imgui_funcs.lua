local imgui_funcs = {}
imgui_funcs._VERSION = '0.2.10'
imgui_funcs.__index = imgui_funcs

local imgui = require("akacross.mimgui")

local tempOffset = imgui.ImVec2(0, 0)
local currentlyDragging = nil

local offset = imgui.ImVec2(0, 0)
local boxPos = imgui.ImVec2(0, 0)
local newBoxPos = imgui.ImVec2(0, 0)

-- canStart comes from the registry after ImGui resolved occlusion (older
-- callers omit it). The fourth result is true only on the capture edge.
function imgui_funcs.handleWindowDragging(menuId, pos, size, pivot, borderSize, mousePos, screenRes, dragging, titlebarHeight, canStart)
    if not imgui.IsMouseDown(0) then
        imgui_funcs.resetCurrentWindowDragging()
    end
    if not dragging then
        imgui_funcs.resetCurrentWindowDragging(menuId)
        return false, pos.x, pos.y
    end

    offset.x = size.x * pivot.x
    offset.y = size.y * pivot.y
    boxPos.x = pos.x - offset.x
    boxPos.y = pos.y - offset.y

    local inDragZone = mousePos.x >= boxPos.x and mousePos.x <= boxPos.x + size.x and
                       mousePos.y >= boxPos.y and mousePos.y <= boxPos.y + (titlebarHeight == -1 and size.y or titlebarHeight)

    local started = false
    if inDragZone and canStart ~= false and currentlyDragging == nil then
        if imgui.IsMouseClicked(0) and not imgui.IsAnyItemHovered() and not imgui.IsAnyItemActive() then
            currentlyDragging = menuId
            started = true
            tempOffset.x = mousePos.x - boxPos.x
            tempOffset.y = mousePos.y - boxPos.y
        end
    end

    if currentlyDragging == menuId then
        if imgui.IsMouseReleased(0) then
            tempOffset.x = 0
            tempOffset.y = 0
            currentlyDragging = nil
        else
            newBoxPos.x = mousePos.x - tempOffset.x
            newBoxPos.y = mousePos.y - tempOffset.y

            newBoxPos.x = math.max(borderSize / 2, math.min(newBoxPos.x, screenRes.x - size.x - borderSize / 2 + 0.5))
            newBoxPos.y = math.max(borderSize / 2, math.min(newBoxPos.y, screenRes.y - size.y - borderSize / 2 + 0.5))

            return true, newBoxPos.x + offset.x, newBoxPos.y + offset.y, started
        end
    end

    return false, pos.x, pos.y
end

--- A window of this script is being dragged.
function imgui_funcs.dragging() return currentlyDragging ~= nil end

function imgui_funcs.resetCurrentWindowDragging(menuId)
    if menuId ~= nil and currentlyDragging ~= menuId then return end
    currentlyDragging = nil
    tempOffset.x = 0
    tempOffset.y = 0
end

-- A string without its colour tokens; measuring and drawing share this one
-- rule, so a centred line lands where it was measured.
local function stripColorTokens(text)
    if not text:find('{', 1, true) then return text end
    return (text:gsub('{(%x%x%x%x%x%x)}', '{%1FF}'):gsub('{........}', ''))
end

function imgui_funcs.calcTextSize(text)
    return imgui.CalcTextSize(stripColorTokens(text))
end

function imgui_funcs.calculateWindowSize(lines, padding)
    local totalHeight = 0
    local maxWidth = 0
    local lineSpacing = imgui.GetTextLineHeightWithSpacing() - imgui.GetTextLineHeight()

    for _, text in ipairs(lines) do
        local textSize = imgui_funcs.calcTextSize(text)
        totalHeight = totalHeight + textSize.y + lineSpacing
        if textSize.x > maxWidth then
            maxWidth = textSize.x
        end
    end
    totalHeight = totalHeight - lineSpacing

    return maxWidth + padding.x * 2, totalHeight + padding.y * 2
end

-- ---- colored-text pipeline (hot path) -----------------------------------
-- TextColoredRGB almost always draws last frame's string: parsing
-- ({RRGGBB[AA]} tokens) is cached per string (colours as ready ImVec4s;
-- `false` = the style's text colour), and plain strings take a fast path.

local BLACK_OUTLINE = imgui.ImVec4(0, 0, 0, 1)
local outlinePos = imgui.ImVec2(0, 0)
local segmentPos = imgui.ImVec2(0, 0)

-- The black 1px outline, always drawn (5 text draws per segment): every caller
-- draws inside our own windows, so no game setting decides legibility.
-- The segment is an ARGUMENT, never the format: igTextColored is C variadic,
-- and the text is user- or server-supplied (a player named `100%s`).
-- The cursor is read as two numbers (GetCursorPos made an ImVec2 per segment).
local function drawTextSegment(str, color)
    local px, py = imgui.GetCursorPosX(), imgui.GetCursorPosY()
    outlinePos.x, outlinePos.y = px + 1, py
    imgui.SetCursorPos(outlinePos)
    imgui.TextColored(BLACK_OUTLINE, '%s', str)
    outlinePos.x = px - 1
    imgui.SetCursorPos(outlinePos)
    imgui.TextColored(BLACK_OUTLINE, '%s', str)
    outlinePos.x, outlinePos.y = px, py + 1
    imgui.SetCursorPos(outlinePos)
    imgui.TextColored(BLACK_OUTLINE, '%s', str)
    outlinePos.y = py - 1
    imgui.SetCursorPos(outlinePos)
    imgui.TextColored(BLACK_OUTLINE, '%s', str)
    segmentPos.x, segmentPos.y = px, py
    imgui.SetCursorPos(segmentPos)
    imgui.TextColored(color, '%s', str)
end

-- cache entry: { segments = {str1, color1, str2, color2, ...} (flat pairs),
--               tail = string|nil, tailColor = ImVec4|false, visible = str }
local textSegmentCache = {}
local textSegmentCount = 0
-- The generation before the current one: a full cache is set aside, not wiped,
-- so strings still on screen are moved over instead of parsed again.
local textSegmentOld = {}

local function remember(text, cached)
    -- Bounded: dynamic strings (countdowns) must not grow it forever.
    if textSegmentCount >= 512 then
        textSegmentOld = textSegmentCache
        textSegmentCache = {}
        textSegmentCount = 0
    end
    textSegmentCache[text] = cached
    textSegmentCount = textSegmentCount + 1
end

local function parseColoredText(text)
    local cached = textSegmentCache[text]
    if cached then return cached end
    cached = textSegmentOld[text]
    if cached then
        remember(text, cached)
        return cached
    end

    local norm = text:gsub('{(%x%x%x%x%x%x)}', '{%1FF}')
    local segments = {}
    local color = false
    local start = 1
    local a, b = norm:find('{........}', 1)
    while a do
        local chunk = norm:sub(start, a - 1)
        if #chunk > 0 then
            segments[#segments + 1] = chunk
            segments[#segments + 1] = color
        end
        local token = norm:sub(a + 1, b - 1)
        if token:upper() == 'STANDART' then
            color = false
        else
            local value = tonumber(token, 16)
            if value then
                color = imgui.ImVec4(
                    bit.band(bit.rshift(value, 24), 0xFF) / 255,
                    bit.band(bit.rshift(value, 16), 0xFF) / 255,
                    bit.band(bit.rshift(value, 8), 0xFF) / 255,
                    bit.band(value, 0xFF) / 255
                )
            end
        end
        start = b + 1
        a, b = norm:find('{........}', start)
    end

    cached = {
        segments = segments,
        tail = (#norm >= start) and norm:sub(start) or nil,
        tailColor = color,
        visible = norm:gsub('{........}', '')   -- same rule as stripColorTokens
    }

    remember(text, cached)
    return cached
end

local function applyAlignment(align, visibleText)
    if align and align ~= "left" then
        local textWidth = imgui.CalcTextSize(visibleText).x
        local availWidth = imgui.GetContentRegionAvail().x
        if align == "center" then
            imgui.SetCursorPosX(imgui.GetCursorPosX() + math.max((availWidth - textWidth) * 0.5, 0))
        elseif align == "right" then
            imgui.SetCursorPosX(imgui.GetCursorPosX() + math.max(availWidth - textWidth, 0))
        end
    end
end

function imgui_funcs.TextColoredRGB(text, align)
    -- fast path: no color tokens at all
    if not text:find('{', 1, true) then
        applyAlignment(align, text)
        drawTextSegment(text, imgui.GetStyle().Colors[imgui.Col.Text])
        return
    end

    local parsed = parseColoredText(text)
    applyAlignment(align, parsed.visible)

    local styleColor = imgui.GetStyle().Colors[imgui.Col.Text]
    local segments = parsed.segments
    for i = 1, #segments, 2 do
        drawTextSegment(segments[i], segments[i + 1] or styleColor)
        imgui.SameLine(nil, 0)
    end
    if parsed.tail then
        drawTextSegment(parsed.tail, parsed.tailColor or styleColor)
    else
        imgui.NewLine()
    end
end

-- File-local scratch for this function.
local customSizeButton = imgui.ImVec2(0, 0)
function imgui_funcs.CustomButton(name, color, colorHovered, colorActive, textColor, size)
    local clr = imgui.Col
    imgui.PushStyleColor(clr.Button, color)
    imgui.PushStyleColor(clr.ButtonHovered, colorHovered)
    imgui.PushStyleColor(clr.ButtonActive, colorActive)
    imgui.PushStyleColor(clr.Text, textColor)
    if not size then 
        size = customSizeButton 
    end
    local result = imgui.Button(name, size)
    imgui.PopStyleColor(4)
    return result
end

local tooltipPadding = imgui.ImVec2(8, 8)   -- CHANGED - was a bare global
function imgui_funcs.CustomTooltip(tooltip)
    if imgui.IsItemHovered() and tooltip then
        imgui.PushStyleVar(imgui.StyleVar.WindowPadding, tooltipPadding)
        imgui.BeginTooltip()
        imgui_funcs.TextColoredRGB(tooltip)
        imgui.EndTooltip()
        imgui.PopStyleVar()
    end
end

--[[
    Mouse capture for the two rebind editors (akacross.keybinds,
    akacross.controls_ui): which button was just pressed, from ImGui's own
    state (while a settings window is open the game has no mouse anyway).
    Edges, not levels, with the previous state held here so two editors in
    one window cannot claim one click. The press reported still has its
    release coming, which would activate the widget under the cursor:
    callers wait for mouseAllUp(). consumeWheel zeroes io.MouseWheel so a
    wheel binding does not scroll the list - call before the scrolling region.
]]
local mousePrev = {false, false, false, false, false}

--- What the mouse did this frame, as an edge.
---@param consumeWheel boolean|nil zero io.MouseWheel after reading it
---@return number|nil button ImGui button index 0..4, on the press edge only
---@return number|nil wheel  io.MouseWheel when it moved and no button fired
function imgui_funcs.mouseCapture(consumeWheel)
    local io = imgui.GetIO()
    local pressed = nil
    for i = 0, 4 do
        local down = io.MouseDown[i] and true or false
        if down and not mousePrev[i + 1] then pressed = pressed or i end
        mousePrev[i + 1] = down
    end
    if pressed then return pressed, nil end

    local wheel = io.MouseWheel
    if wheel ~= 0 then
        if consumeWheel then io.MouseWheel = 0 end
        return nil, wheel
    end
    return nil, nil
end

--- True when no mouse button is held (what a caller waits for before letting
--- clicks reach widgets again).
---@return boolean
function imgui_funcs.mouseAllUp()
    local io = imgui.GetIO()
    for i = 0, 4 do
        if io.MouseDown[i] then return false end
    end
    return true
end

--- Forget the held state, so a new capture cannot inherit an earlier edge.
function imgui_funcs.mouseCaptureReset()
    local io = imgui.GetIO()
    for i = 0, 4 do mousePrev[i + 1] = io.MouseDown[i] and true or false end
end

local keptRanges = {}
function imgui_funcs.loadFontIcons(fileOrMemory, fontSize, min, max, fontdata)
    local config = imgui.ImFontConfig()
    config.MergeMode = true
    config.PixelSnapH = true
    -- ImGui keeps the pointer until the atlas is built: a range table collected
    -- before that left every icon a '?'. One per range, kept.
    local key = tostring(min) .. ':' .. tostring(max)
    local iconRanges = keptRanges[key] or imgui.new.ImWchar[3](min, max, 0)
    keptRanges[key] = iconRanges
	if fileOrMemory then
		imgui.GetIO().Fonts:AddFontFromFileTTF(fontdata, fontSize, config, iconRanges)
	else
		imgui.GetIO().Fonts:AddFontFromMemoryCompressedBase85TTF(fontdata, fontSize, config, iconRanges)
	end
end

-- File-local animation state.
local animProgressState = {}
function imgui_funcs.AnimProgressBar(label, int, int2, duration, size, color, color2)
	-- (no `then;` empty statements: Lua 5.2-only syntax)
	local function bringFloatTo(from, to, start_time, duration)
		local timer = os.clock() - start_time
		if timer >= 0.00 and timer <= duration then
			local count = timer / (duration / int2)
			return from + (count * (to - from) / int2), timer, false
		end
		return (timer > duration) and to or from, timer, true
	end
    if int > int2 then imgui.TextColored(imgui.ImVec4(1,0,0,0.7),'error func imgui_funcs.AnimProgressBar(*),int > 100') return end
    if animProgressState[label] == nil then
        animProgressState[label] = {int = (int or 0), clock = 0}
    end
    local mf = math.floor
    local p = animProgressState[label];
    if (p['int']) ~= (int) then
        if p.clock == 0 then p.clock = os.clock() end
        local d = {bringFloatTo(p.int,int,p.clock,(duration or 2.25))}
        if d[1] > int  then
            if ((d[1])-0.01) < (int) then p.clock = 0; p.int = mf(d[1]-0.01) end
        elseif d[1] < int then
            if ((d[1])+0.01) > (int) then p.clock = 0; p.int = mf(d[1]+0.01) end
        end
        p.int = d[1];
    end
	local clr = imgui.Col
    imgui.PushStyleColor(clr.Text, imgui.ImVec4(0,0,0,0))
    imgui.PushStyleColor(clr.FrameBg, color) -- background color progress bar
    imgui.PushStyleColor(clr.PlotHistogram, color2) -- fill color progress bar
    imgui.ProgressBar(p.int / int2,size or imgui.ImVec2(-1,15))
    imgui.PopStyleColor(3)
end

return imgui_funcs
