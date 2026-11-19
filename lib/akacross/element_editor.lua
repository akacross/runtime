--[[
    akacross.element_editor v1: independent, transient on-screen text editors.

    new(options) requires items() -> dense draw-ordered descriptors,
    setField(key, path, value), setPosition(key, screenX, screenY), reset(key).
    A descriptor has key, label, text, enabled, bounds (nil or
    {left, top, width, height}), position={x,y} (alignment point), align,
    font, size, flags={{key,label,value},...}, colors={{key,label,value},...},
    and optionally shown (true: the consumer draws this item's text even while
    it is switched off - it is then boxed like any other, tagged "(hidden)",
    instead of a ghost label written over that text).
    Color values are ARGB. Supported paths: enabled, align, font, size,
    flags.<key>, colors.<key>. Consumers validate fields and rebuild fonts
    only when the font specification changes; reset affects one item only.

    Optional: settingsOpen(), setSettingsOpen(bool), editWhenSettingsOpen,
    editWhen() (edit in place while it is true - the layout edit; the wheel over
    an element then steps its size),
    beforeOpen(), accent() -> ImVec4, font() -> ImFont*, scale(pixels),
    icon(portableName), log(error). Legacy geometry adapters may additionally
    supply beginDrag(key,mx,my) -> accepted, moveDrag(mx,my), endDrag(); the
    instance still owns the drag session and release/capture decisions.

    Methods: open(key?), close(), editing(), standalone(), selected(),
    escapeArmed(), escape(), render(). Call render after registered windows
    and before modals. The consumer owns OnFrame, compositor content, cursor
    registration and Escape routing. No state here is persisted.
]]
local M = { _VERSION = '0.2.2' }
local imgui = require('akacross.mimgui')
local akui = require('akacross.ui')
local imgui_funcs = require('akacross.imgui_funcs')
local colorsM = require('akacross.colors')
local ALIGNS = {
    {value = 'left', icon = 'ALIGN_LEFT', tip = 'Left: the position is the left edge'},
    {value = 'center', icon = 'ALIGN_CENTER', tip = 'Centre: the position is the middle'},
    {value = 'right', icon = 'ALIGN_RIGHT', tip = 'Right: the position is the right edge'},
}
local serial = 0
function M.new(deps)
    for _, name in ipairs({'items', 'setField', 'setPosition', 'reset'}) do
        assert(type(deps[name]) == 'function', 'element_editor requires ' .. name)
    end
    serial = serial + 1
    local instanceId = tostring(serial)
    local editor = {}
    local state = {standalone = false, reopen = false, panelW = 0, panelH = 0}
    local scaleM = {f = deps.scale or function(n) return n end}
    local function report(err)
        if deps.log then pcall(deps.log, tostring(err)) end
    end
    local function call(fn, ...)
        if not fn then return end
        local ok, value = pcall(fn, ...)
        if not ok then report(value); return end
        return value
    end
    local function settingsOpen() return call(deps.settingsOpen) or false end
    local function endDrag()
        state.drag = nil
        call(deps.endDrag)
    end
    function editor:editing()
        return state.standalone or (deps.editWhen and call(deps.editWhen)) or (deps.editWhenSettingsOpen and settingsOpen()) or false
    end
    function editor:standalone() return state.standalone end
    function editor:selected() return state.selected end
    function editor:open(key)
        if not state.standalone then
            call(deps.beforeOpen)
            endDrag()
            state.reopen = settingsOpen() and deps.setSettingsOpen ~= nil
            state.standalone = true
            if state.reopen then call(deps.setSettingsOpen, false) end
        end
        state.selected = key or state.selected
    end
    function editor:close()
        endDrag()
        state.standalone, state.selected, state.hovered = false, nil, nil
        local reopen = state.reopen
        state.reopen = false
        if reopen then call(deps.setSettingsOpen, true) end
    end
    function editor:escapeArmed() return state.selected ~= nil or state.standalone end
    function editor:escape()
        if state.selected then endDrag(); state.selected = nil
        elseif state.standalone then self:close() end
    end
    local v1, v2
    local function vecs()
        if not v1 then v1, v2 = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0) end
    end

    local function u32(r, g, b, a)
        return imgui.GetColorU32Vec4(imgui.ImVec4(r, g, b, a))
    end

    local palette
    local function colours()
        local acc = deps.accent and deps.accent()
        local r, g, b = 0.23, 0.81, 0.87
        if acc then r, g, b = acc.x, acc.y, acc.z end
        if not palette or palette.r ~= r or palette.g ~= g or palette.b ~= b then
            palette = {
                r = r, g = g, b = b,
                idle = u32(1, 1, 1, 0.18),
                idleFill = u32(1, 1, 1, 0.03),
                -- the layout edit's amber (akacross.window), so editing every
                -- mod's elements at once reads as one tool
                layoutIdle = u32(0.95, 0.72, 0.18, 0.95),
                layoutIdleFill = u32(0.95, 0.72, 0.18, 0.09),
                hover = u32(1, 1, 1, 0.55),
                hoverFill = u32(1, 1, 1, 0.07),
                sel = u32(r, g, b, 0.95),
                selFill = u32(r, g, b, 0.10),
                ghost = u32(0.75, 0.75, 0.78, 0.45),
                ghostFill = u32(0, 0, 0, 0.35),
                ghostText = u32(0.85, 0.85, 0.88, 0.75),
                tag = u32(0.07, 0.08, 0.10, 0.92),
                tagText = u32(1, 1, 1, 0.95),
                onBtn = imgui.ImVec4(r * 0.8, g * 0.8, b * 0.8, 0.85),
                onBtnHover = imgui.ImVec4(r * 0.9, g * 0.9, b * 0.9, 0.95),
            }
        end
        return palette
    end

    local function rect(dl, x1, y1, x2, y2, col, fill)
        v1.x, v1.y, v2.x, v2.y = x1, y1, x2, y2
        if fill then dl:AddRectFilled(v1, v2, fill, 3, 15) end
        dl:AddRect(v1, v2, col, 3, 15, 1)
    end

    -- A name tag on the box's top edge, slightly smaller than menu text.
    local function tag(dl, text, x, y, pal, textColour)
        local font = imgui.GetFont()
        local addText = dl.AddTextFontPtr or dl.AddText_FontPtr
        if not addText then return end
        local size = math.max(10, imgui.GetFontSize() * 0.78)
        local tw = font:CalcTextSizeA(size, 3.4e38, 0, text).x
        local px, py = scaleM.f(4), scaleM.f(1)
        local top = y - size - py * 2 - 1
        if top < 0 then top = y + 1 end
        v1.x, v1.y, v2.x, v2.y = x, top, x + tw + px * 2, top + size + py * 2
        dl:AddRectFilled(v1, v2, pal.tag, 3, 15)
        v1.x, v1.y = x + px, top + py
        addText(dl, font, size, v1, textColour or pal.tagText, text, nil, 0)
    end

    -- ---------------------------------------------------------------------------
    -- The panel
    -- ---------------------------------------------------------------------------
    local PANEL_FLAGS
    local ids = {}
    local function idsFor(item)
        local key = item.key
        local t = ids[key]
        if not t then
            local suffix = instanceId .. '_' .. key
            t = {
                shown = 'Show##ee_shown_' .. suffix, font = '##ee_font_' .. suffix,
                size = '##ee_size_' .. suffix, x = 'X##ee_x_' .. suffix, y = 'Y##ee_y_' .. suffix,
                reset = 'Reset##ee_reset_' .. suffix, close = 'Close##ee_close_' .. suffix,
                align = {}, flags = {}, colors = {}, alignWidth = 30,
            }
            for i, a in ipairs(ALIGNS) do
                local glyph = call(deps.icon, a.icon)
                if not glyph or glyph == '' then t.alignWidth = 60 end
                t.align[i] = ((glyph and glyph ~= '') and glyph or a.value) .. '##ee_al_' .. suffix .. i
            end
            ids[key] = t
        end
        for i, f in ipairs(item.flags) do t.flags[i] = t.flags[i] or (f.label .. '##ee_fl_' .. instanceId .. '_' .. key .. '_' .. f.key) end
        for i, c in ipairs(item.colors) do t.colors[i] = t.colors[i] or (c.label .. '##ee_col_' .. instanceId .. '_' .. key .. '_' .. c.key) end
        return t
    end

    local colourBufs, posBufs = {}, {}
    local function colourBuf(id, rgb)
        local b = colourBufs[id]
        if not b then b = {value = nil, edit = imgui.new.float[3](0, 0, 0)}; colourBufs[id] = b end
        if b.value ~= rgb then
            b.value = rgb
            local c = colorsM.convertColor(rgb, true, false, false)
            b.edit[0], b.edit[1], b.edit[2] = c.r, c.g, c.b
        end
        return b.edit
    end
    local function posBuf(key)
        local b = posBufs[key]
        if not b then b = {x = imgui.new.int(0), y = imgui.new.int(0)}; posBufs[key] = b end
        return b
    end

    local function toggleButton(label, on, pal, width)
        if on then
            imgui.PushStyleColor(imgui.Col.Button, pal.onBtn)
            imgui.PushStyleColor(imgui.Col.ButtonHovered, pal.onBtnHover)
        end
        v1.x, v1.y = width or 0, 0
        local pressed = imgui.Button(label, v1)
        if on then imgui.PopStyleColor(2) end
        return pressed
    end

    local clearButton, shownBuf, sizeBuf
    local function panelBody(item, pal, sw, sh)
        local key, id = item.key, idsFor(item)
        local style = imgui.GetStyle()
        local padX, gapX = style.WindowPadding.x, style.ItemSpacing.x
        local w = scaleM.f(250)
        clearButton = clearButton or imgui.ImVec4(0, 0, 0, 0)
        shownBuf = shownBuf or imgui.new.bool(false)
        sizeBuf = sizeBuf or imgui.new.int(0)
        local function field(path, value) call(deps.setField, key, path, value) end
        v1.x, v1.y = w, 0
        imgui.Dummy(v1)
        imgui.TextUnformatted(item.label)
        local closeW = scaleM.f(45)
        imgui.SameLine(padX + w - closeW)
        v1.x, v1.y = closeW, 0
        imgui.PushStyleColor(imgui.Col.Button, clearButton)
        if imgui.Button(id.close, v1) then endDrag(); state.selected = nil end
        imgui.PopStyleColor()
        imgui.Separator()
        shownBuf[0] = item.enabled
        if imgui.Checkbox(id.shown, shownBuf) then field('enabled', shownBuf[0]) end
        local bw = scaleM.f(id.alignWidth)
        imgui.SameLine(padX + w - (bw * 3 + gapX * 2))
        for i, a in ipairs(ALIGNS) do
            if i > 1 then imgui.SameLine() end
            if toggleButton(id.align[i], item.align == a.value, pal, bw) then field('align', a.value) end
            imgui_funcs.CustomTooltip(a.tip)
        end
        local sizeW = scaleM.f(104)
        local face = akui.fontCombo(id.font, item.font, w - sizeW - gapX)
        if face and face ~= item.font then field('font', face) end
        imgui.SameLine()
        imgui.PushItemWidth(sizeW)
        sizeBuf[0] = item.size
        if imgui.InputInt(id.size, sizeBuf, 1) then
            field('size', math.max(4, math.min(72, sizeBuf[0])))
        end
        imgui.PopItemWidth()
        local fw = (w - gapX * 2) / 3
        for i, f in ipairs(item.flags) do
            if (i - 1) % 3 ~= 0 then imgui.SameLine() end
            if toggleButton(id.flags[i], f.value, pal, fw) then field('flags.' .. f.key, not f.value) end
        end
        for i, c in ipairs(item.colors) do
            if i > 1 then imgui.SameLine(padX + w * (i - 1) / #item.colors) end
            local buf = colourBuf(id.colors[i], c.value)
            if imgui.ColorEdit3(id.colors[i], buf, imgui.ColorEditFlags.NoInputs + imgui.ColorEditFlags.NoLabel) then
                local alpha = colorsM.convertColor(c.value, true, true, false).a
                field('colors.' .. c.key, colorsM.joinARGB(alpha, buf[0], buf[1], buf[2], true))
            end
            imgui.SameLine()
            imgui.TextUnformatted(c.label)
        end
        local p = posBuf(key)
        p.x[0], p.y[0] = math.floor(item.position.x + 0.5), math.floor(item.position.y + 0.5)
        imgui.PushItemWidth((w - gapX - imgui.CalcTextSize('XY').x - gapX * 2) * 0.5)
        local changed = imgui.DragInt(id.x, p.x, 1, 0, sw)
        imgui.SameLine()
        changed = imgui.DragInt(id.y, p.y, 1, 0, sh) or changed
        if changed then call(deps.setPosition, key, p.x[0], p.y[0]) end
        imgui.PopItemWidth()
        v1.x, v1.y = w, 0
        if imgui.Button(id.reset, v1) then call(deps.reset, key) end
        imgui.TextDisabled('Drag the text to move it. Esc to deselect.')
    end

    local function overlap(ax1, ay1, ax2, ay2, bx1, by1, bx2, by2)
        local w = math.min(ax2, bx2) - math.max(ax1, bx1)
        local h = math.min(ay2, by2) - math.max(ay1, by1)
        return (w > 0 and h > 0) and w * h or 0
    end

    local function panelPos(box, all, sw, sh)
        local pw = state.panelW > 0 and state.panelW or scaleM.f(270)
        local ph = state.panelH > 0 and state.panelH or scaleM.f(230)
        local gap = scaleM.f(12)
        local cx, cy = (box.vx1 + box.vx2) * 0.5, (box.vy1 + box.vy2) * 0.5
        local function clampX(x) return math.max(0, math.min(math.max(0, sw - pw), x)) end
        local function clampY(y) return math.max(0, math.min(math.max(0, sh - ph), y)) end
        local towardLeft = cx > sw * 0.5
        -- the column the element stands in: everything in the panel's height band
        local sideY = clampY(cy - ph * 0.5)
        local colLeft, colRight = box.vx1, box.vx2
        for i = 1, #all do
            local b = all[i]
            if b.vy2 > sideY and b.vy1 < sideY + ph then
                colLeft, colRight = math.min(colLeft, b.vx1), math.max(colRight, b.vx2)
            end
        end
        local candidates = {
            {clampX(box.vx1 - gap - pw), sideY, towardLeft and 0 or 1},
            {clampX(box.vx2 + gap), sideY, towardLeft and 1 or 0},
            {clampX(colLeft - gap - pw), sideY, towardLeft and 0.5 or 1.5},
            {clampX(colRight + gap), sideY, towardLeft and 1.5 or 0.5},
            {clampX(cx - pw * 0.5), clampY(box.vy2 + gap), 2},
            {clampX(cx - pw * 0.5), clampY(box.vy1 - gap - ph), 2},
        }
        local best, bestScore
        for _, c in ipairs(candidates) do
            local x, y = c[1], c[2]
            local score = c[3]
            -- covering the edited element itself is the worst case of all
            score = score + overlap(x, y, x + pw, y + ph, box.vx1, box.vy1, box.vx2, box.vy2) * 100
            for i = 1, #all do
                local b = all[i]
                if b ~= box then
                    score = score + overlap(x, y, x + pw, y + ph, b.vx1, b.vy1, b.vx2, b.vy2)
                end
            end
            if not bestScore or score < bestScore then best, bestScore = c, score end
        end
        return best[1], best[2]
    end

    local function renderPanel(box, all, pal, sw, sh)
        if not PANEL_FLAGS then
            local f = imgui.WindowFlags
            PANEL_FLAGS = f.NoTitleBar + f.NoResize + f.NoMove + f.NoCollapse
                + f.NoSavedSettings + f.NoScrollbar + f.AlwaysAutoResize
        end
        v1.x, v1.y = panelPos(box, all, sw, sh)
        imgui.SetNextWindowPos(v1, imgui.Cond.Always)
        local font = deps.font and deps.font()
        if font then imgui.PushFont(font) end
        if imgui.Begin('##element_editor_' .. instanceId, nil, PANEL_FLAGS) then
            if imgui.BringWindowToDisplayBack and imgui.GetCurrentWindow then
                imgui.BringWindowToDisplayBack(imgui.GetCurrentWindow())
            end
            call(panelBody, box.item, pal, sw, sh)
            state.panelW, state.panelH = imgui.GetWindowWidth(), imgui.GetWindowHeight()
        end
        imgui.End()
        if font then imgui.PopFont() end
    end

    -- The Done bar, when editing without the settings window.
    local BAR_FLAGS
    local function renderBar(sw)
        if not BAR_FLAGS then
            local f = imgui.WindowFlags
            BAR_FLAGS = f.NoTitleBar + f.NoResize + f.NoMove + f.NoCollapse
                + f.NoSavedSettings + f.NoScrollbar + f.AlwaysAutoResize
        end
        v1.x, v1.y, v2.x, v2.y = sw * 0.5, scaleM.f(12), 0.5, 0
        imgui.SetNextWindowPos(v1, imgui.Cond.Always, v2)
        local font = deps.font and deps.font()
        if font then imgui.PushFont(font) end
        if imgui.Begin('##element_editor_bar_' .. instanceId, nil, BAR_FLAGS) then
            imgui.TextUnformatted('Editing screen text: click one to edit it, drag to move it.')
            imgui.SameLine()
            v1.x, v1.y = scaleM.f(70), 0
            if imgui.Button('Done##element_editor_done_' .. instanceId, v1) then editor:close() end
        end
        imgui.End()
        if font then imgui.PopFont() end
    end

    local boxes = {}
    local function pick(x, y)
        for i = #boxes, 1, -1 do
            local b = boxes[i]
            if x >= b.vx1 and x <= b.vx2 and y >= b.vy1 and y <= b.vy2 then return b end
        end
    end
    local function render()
        if not editor:editing() then
            endDrag()
            state.selected, state.hovered = nil, nil
            return
        end
        vecs()
        local pal, io = colours(), imgui.GetIO()
        local mx, my = io.MousePos.x, io.MousePos.y
        local sw, sh = io.DisplaySize.x, io.DisplaySize.y
        local overUi = io.WantCaptureMouse
        local items = deps.items()
        local dl, font = imgui.GetBackgroundDrawList(), imgui.GetFont()
        local addText = dl.AddTextFontPtr or dl.AddText_FontPtr
        local pad = scaleM.f(3)
        for i, item in ipairs(items) do
            local b = boxes[i] or {}
            boxes[i] = b
            b.item, b.key = item, item.key
            local bounds = item.bounds
            -- Switched off but drawn by the consumer (item.shown): boxed, with a
            -- "(hidden)" tag.
            b.hiddenShown = not item.enabled and item.shown and bounds ~= nil and item.text ~= ''
            b.ghost = (not item.enabled and not b.hiddenShown) or not bounds or item.text == ''
            local left, top = item.position.x, item.position.y
            local w, h = 0, imgui.GetFontSize()
            if bounds then left, top, w, h = bounds.left, bounds.top, bounds.width, bounds.height end
            b.vx1, b.vy1 = left - pad, top - pad
            b.vx2, b.vy2 = left + w + pad, top + h + pad
            if b.ghost then
                b.label = item.label .. (not item.enabled and ' (hidden)' or ' (empty)')
                b.labelSize = math.max(8, math.min(imgui.GetFontSize(), h > 0 and h or imgui.GetFontSize()))
                local lw = font:CalcTextSizeA(b.labelSize, 3.4e38, 0, b.label).x
                -- The position is an alignment point, measured text or not: the
                -- label sits there and the hit box covers both rectangles.
                local factor = item.align == 'right' and 1 or (item.align == 'center' and 0.5 or 0)
                b.labelX = item.position.x - lw * factor
                b.vx1 = math.min(b.vx1, b.labelX - pad)
                b.vx2 = math.max(b.vx2, b.labelX + lw + pad)
                b.vy2 = math.max(b.vy2, b.vy1 + b.labelSize + pad * 2)
            end
        end
        for i = #items + 1, #boxes do boxes[i] = nil end
        if state.drag then
            local d = state.drag
            if not imgui.IsMouseDown(0) or overUi then endDrag()
            elseif d.legacy then call(deps.moveDrag, mx, my)
            else call(deps.setPosition, d.key, mx - d.dx, my - d.dy) end
        elseif imgui.IsMouseClicked(0) and not overUi then
            local b = pick(mx, my)
            state.selected = b and b.key or nil
            if b then
                local legacy = call(deps.beginDrag, b.key, mx, my)
                state.drag = {key = b.key, dx = mx - b.item.position.x, dy = my - b.item.position.y, legacy = legacy}
            end
        end
        state.hovered = not overUi and pick(mx, my) or nil
        local inLayout = not state.standalone and deps.editWhen and call(deps.editWhen)
        local idle, idleFill = inLayout and pal.layoutIdle or pal.idle, inLayout and pal.layoutIdleFill or pal.idleFill
        -- The wheel over an element steps its size (the consumer clamps it).
        local wheel = tonumber(io.MouseWheel) or 0
        if wheel ~= 0 and state.hovered and not state.drag and type(state.hovered.item.size) == 'number' then
            call(deps.setField, state.hovered.key, 'size', state.hovered.item.size + (wheel > 0 and 1 or -1))
        end
        local selectedBox
        for i = 1, #boxes do
            local b = boxes[i]
            local sel, hover = b.key == state.selected, b == state.hovered
            if sel then selectedBox = b end
            if b.ghost then
                rect(dl, b.vx1, b.vy1, b.vx2, b.vy2, sel and pal.sel or (hover and pal.hover or pal.ghost), pal.ghostFill)
                if addText then
                    v1.x, v1.y = b.labelX, b.vy1 + pad
                    addText(dl, font, b.labelSize, v1, pal.ghostText, b.label, nil, 0)
                end
            elseif b.hiddenShown then
                rect(dl, b.vx1, b.vy1, b.vx2, b.vy2, sel and pal.sel or (hover and pal.hover or pal.ghost),
                    sel and pal.selFill or (hover and pal.hoverFill or nil))
                b.hiddenTag = b.hiddenTag or (b.item.label .. ' (hidden)')
                tag(dl, b.hiddenTag, b.vx1, b.vy1, pal, pal.ghostText)
            else
                rect(dl, b.vx1, b.vy1, b.vx2, b.vy2, sel and pal.sel or (hover and pal.hover or idle),
                    sel and pal.selFill or (hover and pal.hoverFill or idleFill))
            end
            if b.item.enabled and (sel or hover) then tag(dl, b.item.label, b.vx1, b.vy1, pal) end
        end
        if state.standalone then renderBar(sw) end
        if selectedBox and state.selected then renderPanel(selectedBox, boxes, pal, sw, sh)
        elseif state.selected then endDrag(); state.selected = nil end
    end
    --- The pointer at x, y needs real frames: by an outline, or a drag, the
    --- panel or the Done bar is up.
    function editor:busyAt(x, y, margin)
        if state.standalone or state.selected or state.drag then return true end
        margin = margin or 0
        for i = 1, #boxes do
            local b = boxes[i]
            if x >= b.vx1 - margin and x <= b.vx2 + margin
               and y >= b.vy1 - margin and y <= b.vy2 + margin then
                return true
            end
        end
        return false
    end
    function editor:render()
        local ok, err = pcall(render)
        if not ok then endDrag(); report(err) end
    end
    return editor
end
return M
