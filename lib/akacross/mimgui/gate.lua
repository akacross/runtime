--[[
    akacross.mimgui.gate - keep the mouse out of a context whose window is
    covered by another script's. Every context gets the same window messages,
    so a click on the top window also lands on the one underneath; the
    overlay host knows which is on top. While `filter(x, y)` says another
    script covers the point, this context gets no buttons, wheel or position
    (no hover either). nil filter passes everything. `hover(x, y)`, optional,
    says whether anything of this context can be hovered at the point: false
    leaves the position alone without asking the filter (buttons and the wheel
    always ask).

    A press keeps its route until release: one this context received keeps
    coming (a drag across another window), one it did not keeps being
    withheld, release included. `frame(isDown)` reconciles held buttons with
    the real state every frame (a release outside the window is missed).

    Data only; the mimgui runtime feeds it and does the ImGui side.
]]

local M = { _VERSION = '0.1.5' }

-- Win32 message ids. Double-clicks are presses: ImGui treats them as one.
local DOWN = { [0x201] = 1, [0x203] = 1, [0x204] = 2, [0x206] = 2, [0x207] = 3, [0x209] = 3 }
local UP   = { [0x202] = 1, [0x205] = 2, [0x208] = 3 }
local WHEEL = { [0x20A] = true, [0x20E] = true }
-- What the gate looks at: buttons, the wheel and WM_KILLFOCUS. Any other
-- message (WM_SETCURSOR on every mouse move, keys) is delivered untouched.
local GATED = { [0x0008] = true }
for msg in pairs(DOWN) do GATED[msg] = true end
for msg in pairs(UP) do GATED[msg] = true end
for msg in pairs(WHEEL) do GATED[msg] = true end
-- Virtual keys for the reconcile: left, right, middle.
M.VK = { 0x01, 0x02, 0x04 }

local function signed16(v)
    v = v % 65536
    return v >= 32768 and v - 65536 or v
end

--- Client coordinates from a button message's lParam (wheel messages carry
--- screen coordinates).
function M.pointOf(lparam)
    lparam = tonumber(lparam) or 0
    return signed16(lparam % 65536), signed16(math.floor(lparam / 65536))
end

function M.new(filter, hover)
    local g = { filter = filter, hover = hover, delivered = {}, withheld = {}, hidden = false }

    local function any(t) return next(t) ~= nil end

    local function covered(x, y)
        if not g.filter or x == nil then return false end
        local ok, result = pcall(g.filter, x, y)
        return ok and result == true
    end

    -- A hover that fails asks the filter, as with none.
    local function hoverable(x, y)
        if not g.hover then return true end
        local ok, result = pcall(g.hover, x, y)
        return not ok or result ~= false
    end

    -- message(msg, lparam, cursorX, cursorY) -> deliver? Buttons use lparam's
    -- point; wheel and move use the passed cursor (client coordinates).
    function g:message(msg, lparam, cx, cy)
        local b = DOWN[msg]
        if b then
            if any(self.delivered) then self.delivered[b] = true; return true end
            if any(self.withheld) then self.withheld[b] = true; return false end
            local x, y = M.pointOf(lparam)
            if covered(x, y) then self.withheld[b] = true; return false end
            self.delivered[b] = true
            return true
        end
        b = UP[msg]
        if b then
            if self.withheld[b] then self.withheld[b] = nil; return false end
            self.delivered[b] = nil
            return true
        end
        if WHEEL[msg] then
            if any(self.delivered) then return true end
            if any(self.withheld) then return false end
            return not covered(cx, cy)
        end
        return true
    end

    -- frame(isDown, cursorX, cursorY) -> hide, restore. Before ImGui reads
    -- input: `hide` blanks the position this frame; `restore` hands the real
    -- position back on the first uncovered frame (a backend that reports
    -- position only on movement would stay blind).
    function g:frame(isDown, cx, cy)
        if isDown then
            for b in pairs(self.delivered) do
                if not isDown(M.VK[b]) then self.delivered[b] = nil end
            end
            for b in pairs(self.withheld) do
                if not isDown(M.VK[b]) then self.withheld[b] = nil end
            end
        end
        local hide
        if any(self.delivered) then hide = false
        elseif any(self.withheld) then hide = true
        else hide = hoverable(cx, cy) and covered(cx, cy) end
        local restore = self.hidden and not hide
        self.hidden = hide
        return hide, restore
    end

    --- Forget every held button: focus lost, or the renderer was recreated.
    function g:reset()
        self.delivered, self.withheld, self.hidden = {}, {}, false
    end

    return g
end

local HIDDEN = -3.402823466e+38   -- -FLT_MAX: ImGui's "no mouse"

--[[
    install(mimgui, dx9, imguiModule, imguiVersion) -> gate
    Wires a gate into a loaded runtime without editing it (the vendored
    v1_72/v1_92_8 bundles are installed only when missing):

      - DX9:WindowMessage is where every mouse message enters: a withheld one
        returns early and clears WantCaptureMouse (the top script still has
        to receive it).
      - The backend's NewFrame calls imgui.NewFrame through the module table
        after the Win32 input pass: the last point to change the position.
        1.72 re-reads the cursor each frame; 1.92 queues events, so the real
        position is handed back on the first uncovered frame.

    Adds mimgui.SetMouseFilter(fn). A second install is a no-op.
]]
function M.install(mimgui, dx9, imguiM, imguiVersion)
    -- rawget: mimgui falls through to the ImGui module for missing keys.
    if rawget(mimgui, '_mouseGate') then return rawget(mimgui, '_mouseGate') end
    local g = M.new()
    local function cursor()
        if type(getCursorPos) ~= 'function' then return nil end
        return getCursorPos()
    end
    local function isButtonDown(vk)
        return type(isKeyDown) == 'function' and isKeyDown(vk) or false
    end

    -- The gate must never kill a script: anything it cannot do it skips, and
    -- the input is delivered as without it.
    local function report(err)
        if not g.reported then
            g.reported = true
            print('[akacross.mimgui.gate] disabled after an error: ' .. tostring(err))
        end
    end

    -- 1.92.8's GetIO() is a Lua proxy for the 1.72 names: a method called on it
    -- hands the proxy to C, so position events go to the raw ImGuiIO*.
    local queued = imguiVersion ~= '1.72'
    local function addMousePos(x, y)
        local raw = imguiM.GetIO_Nil and imguiM.GetIO_Nil() or imguiM.GetIO()
        imguiM.lib.ImGuiIO_AddMousePosEvent(raw, x, y)
    end

    -- The protected steps are plain functions given their arguments: a closure
    -- per message and per NewFrame was garbage on every frame of every script.
    local function gateMessage(msg, lparam)
        if msg == 0x0008 then g:reset() end   -- WM_KILLFOCUS
        -- only the wheel reads the cursor position
        local cx, cy
        if WHEEL[msg] then cx, cy = cursor() end
        if g:message(msg, lparam, cx, cy) then return true end
        -- Withheld: also not consumed, so the script on top gets it.
        imguiM.GetIO().WantCaptureMouse = false
        return false
    end

    local deliver = dx9.WindowMessage
    dx9.WindowMessage = function(self, msg, wparam, lparam)
        if GATED[msg] and not g.reported then
            local ok, pass = pcall(gateMessage, msg, lparam)
            if not ok then report(pass)
            elseif not pass then return 0 end
        end
        return deliver(self, msg, wparam, lparam)
    end

    -- ImGui's "no mouse" position, made once: assigning it copies the struct.
    local hiddenPos
    local function gateFrame()
        local cx, cy = cursor()
        local hide, restore = g:frame(isButtonDown, cx, cy)
        if hide then
            if queued then addMousePos(HIDDEN, HIDDEN)
            else
                hiddenPos = hiddenPos or imguiM.ImVec2(HIDDEN, HIDDEN)
                imguiM.GetIO().MousePos = hiddenPos
            end
        elseif restore and queued and cx then
            addMousePos(cx, cy)
        end
    end

    local newFrame = imguiM.NewFrame
    imguiM.NewFrame = function(...)
        if not g.reported then
            local ok, err = pcall(gateFrame)
            if not ok then report(err) end
        end
        return newFrame(...)
    end

    -- SetMouseFilter(fn[, hover]): fn(x, y) -> is another script's window on top
    -- at this client point? nil removes the filter. hover(x, y) -> can the
    -- pointer touch anything of this script's there?
    function mimgui.SetMouseFilter(fn, hover) g.filter, g.hover = fn, hover end
    mimgui._mouseGate = g
    return g
end

return M
