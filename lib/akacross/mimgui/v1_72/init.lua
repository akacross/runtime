-- This file is part of mimgui project
-- Licensed under the MIT License
-- Copyright (c) 2018, FYP <https://github.com/THE-FYP>

assert(getMoonloaderVersion() >= 025)

local imgui = require 'akacross.mimgui.v1_72.imgui'
local DX9 = require 'akacross.mimgui.v1_72.dx9'
local ffi = require 'ffi'
local winmsg = require 'windows.message'
local memory = require 'memory'
local mimgui = {}

local renderer = nil
local subscriptionsInitialize = {}
local subscriptionsNewFrame = {}
local eventsRegistered = false
local subscriptionsUpdate = {}
local subscriptionsMessage = {}
local messagesRegistered = false
local active = false
-- A held frame (mimgui HOLD) is still a live window: its input is routed to
-- ImGui and processed by the next real frame. Dropping it with `active`
-- swallowed every key typed into a text box once its menu idled (1.7.7).
local held = false
local cursorActive = false
local playerLocked = false
local iniFilePath = nil
local defaultGlyphRanges = nil
local dpiScaling

setmetatable(mimgui, {
    __index = imgui,
    __newindex = function(t, k, v)
        if imgui[k] then
            print('[mimgui] Warning! Overwriting existing key "' .. k .. '"!')
        end
        rawset(t, k, v)
    end
})

-- background "Shift" triggering fix
memory.fill(0x00531155, 0x90, 5, true)

local function ScaleFontSize(size_pixels)
    return math.floor(mimgui.GetDpiScale() * size_pixels)
end

local function HookAddFont(f, size_pixels_argn, font_cfg_argn)
    return function(...)
        local args, argc = { ... }, select('#', ...)
        args[size_pixels_argn] = args[size_pixels_argn] and ScaleFontSize(args[size_pixels_argn])
        local font_cfg = args[font_cfg_argn]
        local size_backup
        if font_cfg then
            size_backup = font_cfg.SizePixels
            font_cfg.SizePixels = ScaleFontSize(size_backup)
        end
        local ret = f(unpack(args, 1, argc))
        if font_cfg then
            font_cfg.SizePixels = size_backup
        end
        return ret
    end
end

local function ShowCursor(show)
    if show then
        showCursor(true)
    elseif cursorActive then
        showCursor(false)
    end
    cursorActive = show
end

local function LockPlayer(lock)
    if lock then
        lockPlayerControl(true)
    elseif playerLocked then
        lockPlayerControl(false)
    end
    playerLocked = lock
end

-- MoonLoader v.027
if not isCursorActive then
    isCursorActive = function() return cursorActive end
end

local function InitializeRenderer()
    -- init renderer
    local hwnd = ffi.cast('HWND', readMemory(0x00C8CF88, 4, false))
    local d3ddevice = ffi.cast('LPDIRECT3DDEVICE9', getD3DDevicePtr())
    renderer = assert(DX9.new(d3ddevice, hwnd))
    renderer:SwitchContext()

    -- configure imgui
    imgui.GetIO().ImeWindowHandle = nil -- default causes crash. TODO: why?
    imgui.GetIO().LogFilename = nil
    local confdir = getWorkingDirectory() .. [[\config\akacross.mimgui.v1_72\]]
    if not doesDirectoryExist(confdir) then
        createDirectory(confdir)
    end
    iniFilePath = ffi.new('char[260]', confdir .. script.this.filename .. '.ini')
    imgui.GetIO().IniFilename = iniFilePath

    local dsm = mimgui.GetDpiScalingMode()
    if dsm == 1 or dsm == 2 then
        imgui.GetIO().FontGlobalScale = mimgui.GetDpiScale()
    elseif dsm == 4 then
        local index = imgui.ImFontAtlas.__index
        index.AddFont = HookAddFont(index.AddFont, 0, 2)
        index.AddFontDefault = HookAddFont(index.AddFontDefault, 0, 2)
        index.AddFontFromFileTTF = HookAddFont(index.AddFontFromFileTTF, 3, 4)
        index.AddFontFromMemoryTTF = HookAddFont(index.AddFontFromMemoryTTF, 4, 5)
        index.AddFontFromMemoryCompressedTTF = HookAddFont(index.AddFontFromMemoryCompressedTTF, 4, 5)
        index.AddFontFromMemoryCompressedBase85TTF = HookAddFont(index.AddFontFromMemoryCompressedBase85TTF, 3, 4)
    end

    -- change font
    local fontFile = getFolderPath(0x14) .. '\\trebucbd.ttf'
    assert(doesFileExist(fontFile), '[mimgui] Font "' .. fontFile .. '" doesn\'t exist!')
    local builder = imgui.ImFontGlyphRangesBuilder()
    builder:AddRanges(imgui.GetIO().Fonts:GetGlyphRangesCyrillic())
    builder:AddText([[‚„…†‡€‰‹‘’“”•–—™›№]])
    defaultGlyphRanges = imgui.ImVector_ImWchar()
    builder:BuildRanges(defaultGlyphRanges)
    local fontSize = dsm == 3 and ScaleFontSize(14) or 14
    imgui.GetIO().Fonts:AddFontFromFileTTF(fontFile, fontSize, nil, defaultGlyphRanges[0].Data)

    -- invoke initializers
    for _, cb in ipairs(subscriptionsInitialize) do
        cb()
    end

    if dsm == 2 or dsm == 3 or dsm == 4 then
        imgui.GetStyle():ScaleAllSizes(mimgui.GetDpiScale())
    end
end

--[[
    HOLD (akacross). A subscription may say its last frame still stands:
    sub.CanHold() true, and sub.OnHold() hands that frame on (the overlay host
    paints it again). When EVERY subscription that wants to render can hold,
    this context runs no frame at all - no NewFrame, no Render - so its draw
    data stays exactly as last rendered and remains valid to paint. Decided
    here, with every subscription in view: one that does not hold means a real
    frame for all of them, because they share the context.
]]
-- Set by a device lost or reset, cleared by the next frame that renders: the
-- last draw data points at textures the reset released (the font atlas), and
-- painting it again crashed d3d9.dll on alt-tab (2026-10-09). No hold until a
-- real frame has rebuilt them.
local mustRender = false

-- The updater's steps as nested /perf rows (thread:mimgui/update, conditions,
-- hold, hold: stick and hold: handover) while akacross.perf runs; fn() alone
-- otherwise.
local perfModule
local function timed(key, fn)
    if perfModule == nil then
        local ok, p = pcall(require, 'akacross.perf')
        perfModule = ok and type(p) == 'table' and type(p.timed) == 'function' and p or false
    end
    if perfModule and perfModule.on then return perfModule.timed(key, fn) end
    return fn()
end

local function RunOnHolds()
    for _, sub in ipairs(subscriptionsNewFrame) do
        if sub._render and sub.OnHold then pcall(sub.OnHold) end
    end
end

--[[
    SLEEP (akacross). A subscription may say how long the updater can go
    without a tick: sub.Sleep() -> ms (0 = the next frame). The updater waits
    the shortest of them. Held frames sleep only if every rendering
    subscription sticks its frame first (sub.OnSleep() true: the overlay host
    paints it until the next present); else they hold frame by frame.
    sub.OnStop() runs when a subscription stops rendering, so a stuck frame is
    released.
]]
local function SleepAll()
    local ms = math.huge
    for _, sub in ipairs(subscriptionsNewFrame) do
        if not sub.Sleep then return 0 end
        local ok, v = pcall(sub.Sleep)
        v = ok and tonumber(v) or 0
        if v <= 0 then return 0 end
        if v < ms then ms = v end
    end
    return ms == math.huge and 0 or ms
end

local function RunOnSleeps()
    for _, sub in ipairs(subscriptionsNewFrame) do
        if sub._render then
            if not sub.OnSleep then return false end
            local ok, stuck = pcall(sub.OnSleep)
            if not (ok and stuck) then return false end
        end
    end
    return true
end

local function holdAll()
    if mustRender or not renderer or renderer.lost then return false end
    local any = false
    for _, sub in ipairs(subscriptionsNewFrame) do
        if sub._render then
            if not sub.CanHold then return false end
            local ok, can = pcall(sub.CanHold)
            if not (ok and can) then return false end
            any = true
        end
    end
    if not any then return false end
    local sleep = SleepAll()
    if sleep > 0 and not timed('thread:mimgui/hold: stick', RunOnSleeps) then sleep = 0 end
    if sleep == 0 then timed('thread:mimgui/hold: handover', RunOnHolds) end
    return true, sleep
end

local function RunUpdates()
    for i = 1, #subscriptionsUpdate do
        pcall(subscriptionsUpdate[i])
    end
end

--[[
    IDLE (akacross). A subscription may say nothing it shows can change until
    a window opens: sub.Idle() true. When EVERY subscription is idle and the
    last full tick wanted no frame, the tick is skipped - no update hooks,
    Conditions or hold - as it would only repeat that answer: nothing active,
    nothing held, no pointer, no lock.
]]
local wantedLast = true
local function AllIdle()
    if wantedLast or #subscriptionsNewFrame == 0 then return false end
    for _, sub in ipairs(subscriptionsNewFrame) do
        if not sub.Idle then return false end
        local ok, idle = pcall(sub.Idle)
        if not (ok and idle) then return false end
    end
    return true
end

local function ComputeSubscriptionsState()
    local activate, hideCursor, lockPlayer = false, true, false
    for _, sub in ipairs(subscriptionsNewFrame) do
        local was = sub._render
        if type(sub.Condition) == 'function' then
            sub._render = sub.Condition()
        else
            sub._render = sub.Condition and true
        end
        if was and not sub._render and sub.OnStop then pcall(sub.OnStop) end
        if sub._render then
            hideCursor = hideCursor and sub.HideCursor
            lockPlayer = lockPlayer or sub.LockPlayer
        end
        activate = activate or sub._render
    end
    return activate, hideCursor, lockPlayer
end

local function RegisterWindowMessages()
    if messagesRegistered then return end
    messagesRegistered = true
    local keyState = {}
    local WM_MOUSEHWHEEL = 0x020E
    local mouseMsgs = {
        [WM_MOUSEHWHEEL] = true,
        [winmsg.WM_LBUTTONDOWN] = true,
        [winmsg.WM_LBUTTONDBLCLK] = true,
        [winmsg.WM_RBUTTONDOWN] = true,
        [winmsg.WM_RBUTTONDBLCLK] = true,
        [winmsg.WM_MBUTTONDOWN] = true,
        [winmsg.WM_MBUTTONDBLCLK] = true,
        [winmsg.WM_LBUTTONUP] = true,
        [winmsg.WM_RBUTTONUP] = true,
        [winmsg.WM_MBUTTONUP] = true,
        [winmsg.WM_MOUSEWHEEL] = true,
        [winmsg.WM_SETCURSOR] = true
    }
    local keyboardMsgs = {
        [winmsg.WM_KEYDOWN] = true,
        [winmsg.WM_SYSKEYDOWN] = true,
        [winmsg.WM_KEYUP] = true,
        [winmsg.WM_SYSKEYUP] = true,
        [winmsg.WM_CHAR] = true
    }
    addEventHandler('onWindowMessage', function(msg, wparam, lparam)
        for i = 1, #subscriptionsMessage do
            pcall(subscriptionsMessage[i], msg, wparam, lparam)
        end
        if not renderer then
            return
        end

        if not mimgui.DisableInput then
            local keyboard = keyboardMsgs[msg]
            local mouse = mouseMsgs[msg]
            if (active or held) and (keyboard or mouse) then
                renderer:SwitchContext()
                local io = imgui.GetIO()
                renderer:WindowMessage(msg, wparam, lparam)
                if (keyboard and io.WantCaptureKeyboard) or (mouse and io.WantCaptureMouse) then
                    if msg == winmsg.WM_KEYDOWN or msg == winmsg.WM_SYSKEYDOWN then
                        keyState[wparam] = false
                        consumeWindowMessage(true, true, true)
                    elseif msg == winmsg.WM_KEYUP or msg == winmsg.WM_SYSKEYUP then
                        if not keyState[wparam] then
                            consumeWindowMessage(true, true, true)
                        end
                    else
                        consumeWindowMessage(true, true, true)
                    end
                end
            end
        end

        -- save key states to prevent key sticking
        if msg == winmsg.WM_KILLFOCUS then
            keyState = {}
        elseif wparam < 256 then
            if msg == winmsg.WM_KEYDOWN or msg == winmsg.WM_SYSKEYDOWN then
                keyState[wparam] = true
            elseif msg == winmsg.WM_KEYUP or msg == winmsg.WM_SYSKEYUP then
                keyState[wparam] = false
            end
        end
    end)
end

local function RegisterEvents()
    addEventHandler('onD3DPresent', function()
        if active then
            if not renderer then
                InitializeRenderer()
            end
            if renderer and not renderer.lost then
                renderer:SwitchContext()
                for _, sub in ipairs(subscriptionsNewFrame) do
                    if sub._render and sub._before then
                        sub:_before()
                    end
                end
                -- /perf rows ui:frame/new and ui:frame/end: a built frame's cost
                -- outside the windows' own draws
                local perf = perfModule and perfModule.on and perfModule
                local t0, m0
                if perf then t0, m0 = perf.begin() end
                renderer:NewFrame()
                if perf then perf.finish('ui:frame/new', t0, m0, true) end
                local hideCursor = true
                for _, sub in ipairs(subscriptionsNewFrame) do
                    if sub._render then
                        sub:_draw()
                        hideCursor = hideCursor and sub.HideCursor
                    end
                end
                if hideCursor and not isCursorActive() then
                    imgui.SetMouseCursor(imgui.lib.ImGuiMouseCursor_None)
                end
                if perf then t0, m0 = perf.begin() end
                renderer:EndFrame()
                if perf then perf.finish('ui:frame/end', t0, m0, true) end
                mustRender = false   -- rendered on this device: holding is safe again
            end
        end
    end)

    RegisterWindowMessages()

    addEventHandler('onD3DDeviceLost', function()
        mustRender = true
        if renderer and not renderer.lost then
            renderer:InvalidateDeviceObjects()
            renderer.lost = true
        end
    end)

    addEventHandler('onD3DDeviceReset', function()
        mustRender = true
        if renderer then
            renderer.lost = false
        end
    end)

    addEventHandler('onScriptTerminate', function(scr, quitGame)
        if scr == script.this then
            ShowCursor(false)
            LockPlayer(false)
            -- Quitting: release nothing into a device being torn down (see
            -- ImplDX9:Abandon). A reload still releases everything.
            if quitGame and renderer and renderer.Abandon then pcall(renderer.Abandon, renderer) end
        end
    end)

    local updaterThread = lua_thread.create(function()
        local nextWait = 0
        while true do
            wait(nextWait)
            nextWait = 0
            mimgui.tick = mimgui.tick + 1
            if timed('thread:mimgui/idle', AllIdle) then
                nextWait = SleepAll()
            else
                timed('thread:mimgui/update', RunUpdates)
                local activate, hideCursor, lockPlayer = timed('thread:mimgui/conditions', ComputeSubscriptionsState)
                -- A held frame is still on screen: the pointer and the lock stay as
                -- they are. Dropping them with `active` hid the cursor on every
                -- hold and showed it again - re-centred - on the next real frame.
                local wanted = activate
                if activate then
                    local heldNow, sleep = timed('thread:mimgui/hold', holdAll)
                    if heldNow then activate, nextWait = false, sleep end
                else
                    nextWait = SleepAll()
                end
                active = activate
                held = wanted and not activate
                ShowCursor(wanted and not hideCursor)
                LockPlayer(wanted and lockPlayer)
                wantedLast = wanted
            end
        end
    end)
    updaterThread.work_in_pause = true
end

local function Unsubscribe(t, sub)
    for i, v in ipairs(t) do
        if v == sub then
            table.remove(t, i)
            return
        end
    end
end

local function ImGuiEnum(name)
    return setmetatable({ __name = name }, {
        __index = function(t, k)
            return imgui.lib[t.__name .. k]
        end
    })
end

--- API ---
mimgui._VERSION = '1.7.11'  -- 1.7.7: input is routed while a frame is held; 1.7.6: a held frame keeps the pointer and the lock; 1.7.5: on quit no D3D object is released (ImplDX9:Abandon); 1.7.4: no hold until a frame has rendered on a reset device; 1.7.3: CanHold/OnHold - a context whose frames all hold runs no frame; 1.7.2: DeferPresent/RenderForeign, for central window compositing
mimgui._IMGUI_VERSION = '1.72'
mimgui.DisableInput = false
-- Counts updater ticks: what one tick worked out holds until the next
-- (akacross.window's visibleThisTick).
mimgui.tick = 0

mimgui.ComboFlags = ImGuiEnum('ImGuiComboFlags_')
mimgui.Dir = ImGuiEnum('ImGuiDir_')
mimgui.ColorEditFlags = ImGuiEnum('ImGuiColorEditFlags_')
mimgui.Col = ImGuiEnum('ImGuiCol_')
mimgui.WindowFlags = ImGuiEnum('ImGuiWindowFlags_')
mimgui.NavInput = ImGuiEnum('ImGuiNavInput_')
mimgui.FocusedFlags = ImGuiEnum('ImGuiFocusedFlags_')
mimgui.Cond = ImGuiEnum('ImGuiCond_')
mimgui.BackendFlags = ImGuiEnum('ImGuiBackendFlags_')
mimgui.TreeNodeFlags = ImGuiEnum('ImGuiTreeNodeFlags_')
mimgui.StyleVar = ImGuiEnum('ImGuiStyleVar_')
mimgui.DrawCornerFlags = ImGuiEnum('ImDrawCornerFlags_')
mimgui.DragDropFlags = ImGuiEnum('ImGuiDragDropFlags_')
mimgui.SelectableFlags = ImGuiEnum('ImGuiSelectableFlags_')
mimgui.InputTextFlags = ImGuiEnum('ImGuiInputTextFlags_')
mimgui.MouseCursor = ImGuiEnum('ImGuiMouseCursor_')
mimgui.FontAtlasFlags = ImGuiEnum('ImFontAtlasFlags_')
mimgui.HoveredFlags = ImGuiEnum('ImGuiHoveredFlags_')
mimgui.ConfigFlags = ImGuiEnum('ImGuiConfigFlags_')
mimgui.DrawListFlags = ImGuiEnum('ImDrawListFlags_')
mimgui.DataType = ImGuiEnum('ImGuiDataType_')
mimgui.Key = ImGuiEnum('ImGuiKey_')

function mimgui.OnInitialize(cb)
    assert(type(cb) == 'function')
    table.insert(subscriptionsInitialize, cb)
    return { Unsubscribe = function() Unsubscribe(subscriptionsInitialize, cb) end }
end

-- OnUpdate(cb): cb() starts every updater tick that is not idle (see IDLE;
-- once a frame from the first OnFrame on), before the Conditions. Saves a lua_thread per module.
function mimgui.OnUpdate(cb)
    assert(type(cb) == 'function')
    table.insert(subscriptionsUpdate, cb)
    return { Unsubscribe = function() Unsubscribe(subscriptionsUpdate, cb) end }
end

-- OnWindowMessage(cb): cb(msg, wparam, lparam) runs first in mimgui's message
-- handler, registered now. Saves an onWindowMessage handler per module.
function mimgui.OnWindowMessage(cb)
    assert(type(cb) == 'function')
    RegisterWindowMessages()
    table.insert(subscriptionsMessage, cb)
    return { Unsubscribe = function() Unsubscribe(subscriptionsMessage, cb) end }
end

function mimgui.OnFrame(cond, cbBeforeFrame, cbDraw)
    assert(type(cond) == 'function')
    assert(type(cbBeforeFrame) == 'function')
    if cbDraw then assert(type(cbDraw) == 'function') end
    if not eventsRegistered then
        RegisterEvents()
        eventsRegistered = true
    end
    local sub = {
        Condition = cond,
        LockPlayer = false,
        HideCursor = false,
        _before = cbDraw and cbBeforeFrame or nil,
        _draw = cbDraw or cbBeforeFrame,
        _render = false,
    }
    function sub:Unsubscribe()
        Unsubscribe(subscriptionsNewFrame, self)
    end

    function sub:IsActive()
        return self._render
    end

    table.insert(subscriptionsNewFrame, sub)
    return sub
end

--[[
    DeferPresent(fn) -> hands this script's finished frame to `fn` instead of
    drawing it, so another script can draw it in a z-order of its choosing.
    fn(drawData) is called inside the present, after imgui.Render(); the data
    is valid until this context's next NewFrame. nil restores normal drawing.

    RenderForeign(drawData) draws data another context built.
]]
function mimgui.DeferPresent(fn)
    assert(fn == nil or type(fn) == 'function')
    if not renderer then return false end
    renderer.deferPresent = fn
    return true
end

function mimgui.RenderForeign(drawData)
    if not renderer or renderer.lost then return false end
    renderer:RenderForeign(drawData)
    return true
end

function mimgui.SwitchContext()
    return renderer:SwitchContext()
end

--[[
    ForeignTarget() -> what native code needs to draw draw-data with this
    context's backend, as RenderForeign does: function addresses render
    (ImGui_ImplDX9_RenderDrawData), getctx / setctx (ig[GS]etCurrentContext)
    and the d3dctx / hostctx to pass them. nil before init and while lost.
]]
function mimgui.ForeignTarget()
    if not renderer or renderer.lost then return nil end
    local lib = imgui.lib
    local function at(p) return tonumber(ffi.cast('uintptr_t', p)) end
    return {
        render = at(lib.ImGui_ImplDX9_RenderDrawData),
        getctx = at(lib.igGetCurrentContext),
        setctx = at(lib.igSetCurrentContext),
        d3dctx = at(renderer.d3dcontext),
        hostctx = at(renderer.context),
    }
end

function mimgui.CreateTextureFromFile(path)
    return renderer:CreateTextureFromFile(path)
end

function mimgui.CreateTextureFromFileInMemory(src, size)
    return renderer:CreateTextureFromFileInMemory(src, size)
end

function mimgui.ReleaseTexture(tex)
    return renderer:ReleaseTexture(tex)
end

function mimgui.CreateFontsTexture()
    return renderer:CreateFontsTexture()
end

function mimgui.InvalidateFontsTexture()
    return renderer:InvalidateFontsTexture()
end

function mimgui.GetRenderer()
    return renderer
end

function mimgui.IsInitialized()
    return renderer ~= nil
end

function mimgui.StrCopy(dst, src, len)
    if len or tostring(ffi.typeof(dst)):find('*', 1, true) then
        ffi.copy(dst, src, len)
    else
        len = math.min(ffi.sizeof(dst) - 1, #src)
        ffi.copy(dst, src, len)
        dst[len] = 0
    end
end

local defaultSettings = {
    display_settings = {
        dpi_scaling_mode = 3
    }
}

--  0: None
--  1: ImGuiIO::FontGlobalScale
--  2: ImGuiIO::FontGlobalScale + ImGuiStyle::ScaleAllSizes
--  3: Default ImFontAtlas::AddFont* + ImGuiStyle::ScaleAllSizes
--  4: All ImFontAtlas::AddFont* + ImGuiStyle::ScaleAllSizes
function mimgui.SetDpiScalingMode(v)
    dpiScaling = v
end

function mimgui.GetDpiScalingMode()
    if not dpiScaling then
        local inicfg = require('inicfg')
        local data = inicfg.load(defaultSettings, 'akacross.mimgui.v1_72\\mimgui.user')
        data = inicfg.load(data, 'akacross.mimgui.v1_72\\' .. script.this.filename .. '.user')
        dpiScaling = data.display_settings.dpi_scaling_mode
    end
    return dpiScaling
end

function mimgui.GetDpiScale()
    return renderer.dpiscale
end

local new = {}
setmetatable(new, {
    __index = function(self, key)
        local basetype = ffi.typeof(key)
        local mt = {
            __index = function(self, sz)
                return setmetatable({ type = ffi.typeof('$[$]', self.type, sz) }, getmetatable(self))
            end,
            __call = function(self, ...)
                return self.type(...)
            end
        }
        return setmetatable({ type = ffi.typeof('$[1]', basetype), basetype = basetype }, {
            __index = function(self, sz)
                return setmetatable({ type = ffi.typeof('$[$]', self.basetype, sz) }, mt)
            end,
            __call = mt.__call
        })
    end,
    __call = function(self, t, ...)
        return ffi.new(t, ...)
    end
})
mimgui.new = new

return mimgui
