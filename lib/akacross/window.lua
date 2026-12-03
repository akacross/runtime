--[[
    akacross.window - a registry of mimgui overlay/menu windows: descriptors,
    sizing, clamping, dragging, cursor ownership and one render loop. A
    window's `style` hook gets a pusher that counts its pushes, so the module
    pops exactly that many.

        local windowM = require('akacross.window')
        local windows = windowM.new{
            screenRes = screenRes,   -- live vector, updated on resolution change
            mousePos  = mousePos,    -- live vector, updated per frame
        }

        windows:add('Speedometer', {
            role       = windowM.ROLE_OVERLAY,
            open       = new.bool(true),
            conditions = function() return speedo.shouldRender() end,
            pos        = Windows.positions.Speedometer,
            pivot      = Speedo.Pivot,
            borderSize = Speedo.BorderSize,
            sizer      = function(size) size.x, size.y = speedo.windowSize() end,
            style      = function(p)
                p:color(imgui.Col.WindowBg, Speedo.BackgroundColor)
                p:varFloat(imgui.StyleVar.WindowRounding, Speedo.Rounding[0])
            end,
            draw       = function() speedo.render() end,
        })

        windows:buildSizes()             -- sizers + clamp; on load and on rebuild
        scaleM.onRebuild(function() windows:buildSizes() end)
        windows:attachCursor(cursorM, 'driving')
        -- inside your OnFrame:
        windows:render()

        -- Escape closes the focused menu instead of opening the pause screen;
        -- MoonLoader only gives the message hook to the script, so it owes:
        function onWindowMessage(msg, wparam, lparam)
            if windowM.escapeKey(msg, wparam, lparam) then return end
            ...
        end

    Each script (Lua state) holds its own registry; overlap between scripts is
    akacross.claims' and the overlay host's business.
]]

local window = {}
window._VERSION = '0.12.1'
window.IDLE_HZ = 15   -- an open menu's redraw rate while nobody touches it (spec.idle overrides)
-- The default `log`: the script's logger (akacross.log), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('ui').line or print
end

local imgui = require('akacross.mimgui')
local bit = require('bit')
local imgui_funcs = require('akacross.imgui_funcs')
-- akacross.style for the default title bar. Soft-required: without it a mod
-- just gets no default bar.
local styleM
do
    local ok, mod = pcall(require, 'akacross.style')
    if ok and type(mod) == 'table' and mod.titleBar then styleM = mod end
end

-- akacross.scale for the title bar's height. Soft-required: without it the
-- bar is unscaled.
local scaleM
do
    local ok, mod = pcall(require, 'akacross.scale')
    if ok and type(mod) == 'table' and mod.i then scaleM = mod end
end

-- Default flags for a chromeless overlay. Callers override per window.
window.OVERLAY_FLAGS = imgui.WindowFlags.NoTitleBar
    + imgui.WindowFlags.NoResize
    + imgui.WindowFlags.NoScrollbar
    + imgui.WindowFlags.NoCollapse
    + imgui.WindowFlags.NoSavedSettings

-- `role` decides interaction (focus, Escape); the `overlay` bool only decides
-- title chrome (FastMap is an overlay visually but a full window).
window.ROLE_WINDOW = 'window'
window.ROLE_OVERLAY = 'overlay'

--[[
    Layers share one number space with the overlay renderer's text streams,
    so `/overlaylayer` retunes a window and a HUD element alike. Higher draws
    nearer. By default passive overlays sit under interactive windows; equal
    layers never displace each other. LAYER_TOP is for a window that claims
    the screen while up (fastmap's full map).
]]
-- Under everything: scenery such as fastmap's minimap.
window.LAYER_BOTTOM = 0
window.LAYER_OVERLAY = 100
window.LAYER_WINDOW = 500
window.LAYER_TOP = 900

local OVERLAY_FOCUS_FLAGS = imgui.WindowFlags.NoFocusOnAppearing
    + imgui.WindowFlags.NoBringToFrontOnFocus
    + imgui.WindowFlags.NoNavFocus
    + imgui.WindowFlags.NoMouseInputs

-- ---------------------------------------------------------------------------
-- Escape closes the menu
--
-- GTA opens its pause menu on Escape even while our window has the cursor.
-- The message hook swallows the key; the close runs on the next frame, since
-- onWindowMessage fires outside the ImGui frame. `closers` is this script's.
-- ---------------------------------------------------------------------------

local WM_KEYDOWN, WM_KEYUP, WM_SYSKEYDOWN = 256, 257, 260
local VK_ESC = 0x1B

local closers = {}
-- When the key was pressed, not whether: a press must not linger to close the
-- next menu that opens after this one closed some other way.
local escapeAt = 0
local ESCAPE_STALE_AFTER = 0.5

-- Escape belongs to chat, dialogs, the SAMPFUNCS console, the pause menu and
-- another program's screen (window.foreignScreen) first. Guarded: scripts
-- without samp use this module too.
local function gameOwnsEscape()
    if sampIsChatInputActive and sampIsChatInputActive() then return true end
    if sampIsDialogActive and sampIsDialogActive() then return true end
    if isSampfuncsConsoleActive and isSampfuncsConsoleActive() then return true end
    if isPauseMenuActive and isPauseMenuActive() then return true end
    if window.foreignScreen() then return true end
    return false
end

--[[
    addEscape(armed, close)
        armed() -> is there something for Escape to close right now?
        close() -> close it (from escapeTick, the frame after the key)

    A registry adds itself. A script with a menu of its own adds one:

        windowM.addEscape(function() return menu.settings.window[0] end,
                          function() menu.settings.window[0] = false end)

    Later registrations are asked first, so a manual `armed` should include
    its own focus test (as CarbCrosshair's does).
]]
function window.addEscape(armed, close)
    closers[#closers + 1] = {armed = armed, close = close}
end

local editEscape   -- the layout edit's closer, set in LAYOUT EDIT below
local function escapeTarget()
    if gameOwnsEscape() then return nil end
    -- an edit in progress is what Escape ends first, before any menu
    if editEscape then
        local ok, armed = pcall(editEscape.armed)
        if ok and armed then return editEscape end
    end
    for i = #closers, 1, -1 do
        local c = closers[i]
        local ok, armed = pcall(c.armed)
        if ok and armed then return c end
    end
    return nil
end

-- Escape's scan code (bits 16-23 of lParam) is 1. Without lParam, a key
-- remapped to VK_ESCAPE also counts.
local function isEscapeScanCode(lparam)
    if type(lparam) ~= 'number' then return true end
    local l = lparam % 4294967296        -- KEYUP sets bit 31; normalise first
    return math.floor(l / 65536) % 256 == 1
end

--[[
    escapeKey(msg, wparam, lparam) -> handled
    First thing in onWindowMessage; true when it took the key. lParam is
    optional and only tightens which key counts.
]]
function window.escapeKey(msg, wparam, lparam)
    if wparam ~= VK_ESC then return false end
    if msg ~= WM_KEYDOWN and msg ~= WM_KEYUP and msg ~= WM_SYSKEYDOWN then
        return false
    end
    if not isEscapeScanCode(lparam) then return false end
    if not escapeTarget() then return false end
    if msg == WM_KEYUP then
        -- On the release: while held, every auto-repeat is swallowed too;
        -- closing on the press would let the repeats open the game's menu.
        escapeAt = os.clock()
    elseif consumeWindowMessage then
        -- Swallow the press. This is the message the pause menu listens for.
        consumeWindowMessage(true, false)
    end
    return true
end

--[[
    escapeTick() -> closed something
    Once per frame, after ImGui's focused root window is known (render() does
    this itself). The second return is the same result, for a cursor refresh.
]]
function window.escapeTick()
    if escapeAt == 0 then return false end
    local age = os.clock() - escapeAt
    escapeAt = 0
    if age > ESCAPE_STALE_AFTER then return false end
    local c = escapeTarget()
    if not c then return false end
    local ok = pcall(c.close)
    return ok
end

-- The pusher handed to a window's `style` hook: counts pushes so the module
-- pops exactly that many.
local Pusher = {}
Pusher.__index = Pusher

local function newPusher()
    return setmetatable({vars = 0, colors = 0, fonts = 0}, Pusher)
end

function Pusher:color(col, value)
    imgui.PushStyleColor(col, value)
    self.colors = self.colors + 1
    return self
end

function Pusher:varFloat(var, value)
    imgui.PushStyleVar(var, value)
    self.vars = self.vars + 1
    return self
end

function Pusher:varVec2(var, value)
    imgui.PushStyleVar(var, value)
    self.vars = self.vars + 1
    return self
end

-- size: pixels (1.93 PushFont); nil draws at the face's own size.
function Pusher:font(ptr, size)
    imgui.PushFont(ptr, size)
    self.fonts = self.fonts + 1
    return self
end

function Pusher:_unwind()
    if self.vars > 0 then imgui.PopStyleVar(self.vars) end
    if self.colors > 0 then imgui.PopStyleColor(self.colors) end
    for _ = 1, self.fonts do imgui.PopFont() end
    self.vars, self.colors, self.fonts = 0, 0, 0
end

local Registry = {}
Registry.__index = Registry

-- The rect drags and clamps test against: `size`, or for an AlwaysAutoResize
-- window (whose size stays 0,0) last frame's measured size. Defined above all
-- its callers, being a local.
local function dragRect(e)
    if e.size.x > 0 or e.size.y > 0 then return e.size end
    return e.measured or e.size
end

--[[
    new(cfg) -> registry
        cfg.screenRes  live vector read for clamping; required
        cfg.mousePos   live vector read for dragging; required
        cfg.log        defaults to print
        cfg.onError    (name, err) when a window's draw throws (default: log);
                       End() and the style unwind still run
        cfg.onTitleBar (name, titleText), drawn inside Begin for non-overlays
]]
function window.new(cfg)
    cfg = cfg or {}
    assert(cfg.screenRes, 'akacross.window: screenRes required')
    assert(cfg.mousePos, 'akacross.window: mousePos required')
    local self = setmetatable({
        screenRes = cfg.screenRes,
        mousePos = cfg.mousePos,
        log = cfg.log or DEFAULT_LOG,
        onError = cfg.onError,
        onTitleBar = cfg.onTitleBar,
        owner = cfg.owner,   -- the mod's name, on its elements' tags in a global edit
        order = {},
        overlays = {},
        windows = {},
        drawOrder = {},   -- `order` sorted by layer; see _rebuildDrawOrder
        entries = {},
        pusher = newPusher(),
        errorSeen = {},   -- dedup for per-frame draw errors
        focused = nil,    -- interactive window focused on the last frame
    }, Registry)
    -- Escape closes this registry's focused menu (each window declares
    -- whether it is one; see escapeTarget).
    window.addEscape(function() return self:escapeTarget() ~= nil end,
                     function() self:closeEscapeTarget() end)

    -- The default title bar (akacross.style) for windows with NoTitleBar and
    -- no onTitleBar of their own. Installed here: the closure needs `self`.
    if not self.onTitleBar and styleM then
        self.onTitleBar = function(name, title)
            local e = self.entries[name]
            if not e then return end
            local h = e.titlebarHeight and e.titlebarHeight[0]
            styleM.titleBar{
                title = title,
                -- the drag zone's height too, so the bar and the grab area
                -- are one rectangle
                scaledHeight = (h and h > 0) and h or nil,
                onClose = function() e.open[0] = false end,
            }
        end
    end
    return self
end

--[[
    add(name, spec) -> registry (chainable)

    Required: open (bool cdata), pos (vector), pivot (vector)
    Optional: conditions, size, sizer, draw, style, title, flags, dragging,
              titlebarHeight, borderSize, overlay, allowCursor, allowInput,
              lockPlayer, onOpen, onClose, escape, onEscape, role

    role = 'window' takes focus, comes forward when opened or dragged and
    closes on Escape; role = 'overlay' is passive (no focus, no raise, no
    Escape) but registry dragging still works, since it reads the global
    mouse. onOpen/onClose fire on the edges of visible(). `open` is the saved
    toggle, `conditions` everything else; both must pass, and the cursor
    predicate uses the same answer, so an invisible window never holds the
    cursor.
]]
function Registry:add(name, spec)
    assert(type(name) == 'string' and #name > 0, 'akacross.window: name required')
    assert(not self.entries[name], 'akacross.window: ' .. name .. ' already added')
    assert(spec and spec.open, 'akacross.window: ' .. name .. ' needs open')
    assert(spec.pos and spec.pivot, 'akacross.window: ' .. name .. ' needs pos and pivot')

    spec.size = spec.size or imgui.ImVec2(0, 0)
    spec.flags = spec.flags or window.OVERLAY_FLAGS
    spec.conditions = spec.conditions or function() return true end
    -- No role given: a cursor or an Escape policy means interaction.
    local cursorEnabled = spec.allowCursor
        and (type(spec.allowCursor) == 'boolean' and spec.allowCursor or spec.allowCursor[0])
    spec.role = spec.role or ((cursorEnabled or spec.escape ~= nil)
        and window.ROLE_WINDOW or window.ROLE_OVERLAY)
    assert(spec.role == window.ROLE_WINDOW or spec.role == window.ROLE_OVERLAY,
        'akacross.window: ' .. name .. ' role must be window or overlay')
    if spec.role == window.ROLE_OVERLAY then
        spec.flags = bit.bor(spec.flags, OVERLAY_FOCUS_FLAGS)
    end

    spec.layer = spec.layer or (spec.role == window.ROLE_OVERLAY
        and window.LAYER_OVERLAY or window.LAYER_WINDOW)
    -- A function is allowed, asked every frame: fastmap's minimap is scenery
    -- alone but must come over the full map once that opens.
    assert(type(spec.layer) == 'function' or
        (type(spec.layer) == 'number' and spec.layer == spec.layer
         and math.abs(spec.layer) < math.huge),
        'akacross.window: ' .. name .. ' layer must be a finite number or a function')

    if spec.movable then
        assert(spec.dragging == nil, 'akacross.window: ' .. name .. ' is movable: the layout edit decides when it drags')
        window._editables = (window._editables or 0) + 1
    end
    self.order[#self.order + 1] = name
    local layer = spec.role == window.ROLE_OVERLAY and self.overlays or self.windows
    layer[#layer + 1] = name
    self.entries[name] = spec
    spec._added = #self.order
    self:_rebuildDrawOrder()
    return self
end

-- Draw order within this script: by layer, then registration. Rebuilt on add,
-- not sorted per frame.
--- A window's layer right now; a throwing or non-numeric function form falls
--- back to its role default.
function Registry:layerOf(e)
    local l = e.layer
    if type(l) == 'function' then
        local ok, value = pcall(l)
        l = (ok and type(value) == 'number' and value == value) and value or nil
        if not l then
            l = e.role == window.ROLE_OVERLAY and window.LAYER_OVERLAY or window.LAYER_WINDOW
        end
    end
    return l
end

function Registry:_rebuildDrawOrder(inPlace)
    -- With a function layer (fastmap's minimap) render() runs this every
    -- frame, before it walks the list: the list and the comparator are kept
    -- and refilled in place (a new table and a closure a frame were most of
    -- ui:frame/windows). add() still gets a new list: it may run from inside
    -- a draw, while render() walks the current one.
    local out, dynamic = inPlace and self._drawOrderBuf or nil, false
    if not out then out = {}; self._drawOrderBuf = out end
    local n = 0
    for i, name in ipairs(self.order) do
        out[i] = name
        n = i
        if type(self.entries[name].layer) == 'function' then dynamic = true end
    end
    for i = #out, n + 1, -1 do out[i] = nil end
    local cmp = self._drawOrderCmp
    if not cmp then
        cmp = function(a, b)
            local entries = self.entries
            local ea, eb = entries[a], entries[b]
            local la, lb = self:layerOf(ea), self:layerOf(eb)
            if la ~= lb then return la < lb end
            return ea._added < eb._added
        end
        self._drawOrderCmp = cmp
    end
    table.sort(out, cmp)
    self.drawOrder = out
    -- Re-sorted per frame only when a layer is a function.
    self._dynamicLayers = dynamic
end

--[[
    attachLayers(client, prefix) -> self
    Cross-script layering: `client` (an akacross.overlay_client) publishes
    each window's rect and layer as `prefix:name` to the overlay host.
    Without it, layers order only this script's windows.
]]
function Registry:attachLayers(client, prefix)
    -- A string builds the client; passing one is for tests and for a mod
    -- that already has a client for its text streams.
    if type(client) == 'string' then
        prefix, client = client, nil
        local ok, mod = pcall(require, 'akacross.overlay_client')
        -- Without lib/akacross the registry works, unlayered.
        if not ok or type(mod) ~= 'table' then return self end
        local built, err = pcall(function() return mod.new(prefix, 0) end)
        if not built then
            self.log('akacross.window: layering unavailable: ' .. tostring(err))
            return self
        end
        client = err
    end
    assert(client and client.declare and client.occluder,
        'akacross.window: attachLayers needs an overlay_client')
    self.layerClient, self.layerPrefix = client, prefix or 'windows'
    return self
end

--- A window's screen box, as clamp() computes it (last frame's measured size
--- for an auto-sized one). One table per window, rewritten on each call.
function Registry:_screenRect(e)
    local size = dragRect(e)
    local r = e._screenBox
    if not r then r = {}; e._screenBox = r end
    r.x, r.y, r.w, r.h = e.pos.x - size.x * e.pivot.x, e.pos.y - size.y * e.pivot.y, size.x, size.y
    return r
end

--[[
    Compositing: a script draws all its windows into one ImGui frame, so the
    host gets one frame at the highest layer any visible window claims.
    `seq` breaks ties between scripts on one layer: bumped when one of this
    script's windows takes focus, so the last one grabbed draws last.

    A frame also counts when it has content that is not a registered window:
    akacross.notifications (read from package.loaded, never required here)
    and addContent(fn), where fn() returns the layer its content needs this
    frame, or nil. Per Lua state. refresh, optional, returns the Hz the
    content can be held at for now, nil for every frame.
]]
local contents, contentRates = {}, {}
function window.addContent(fn, refresh)
    assert(type(fn) == 'function', 'akacross.window.addContent: expected a function')
    contents[#contents + 1] = fn
    contentRates[#contents] = refresh or false
end

-- The interval (s) the extra content can be held at: math.huge with none up,
-- nil when some of it draws every frame.
local function contentInterval()
    local toasts = package.loaded['akacross.notifications']
    if type(toasts) == 'table' and type(toasts.HasActiveNotifications) == 'function' then
        local ok, active = pcall(toasts.HasActiveNotifications)
        if ok and active then return nil end
    end
    local interval = math.huge
    for i = 1, #contents do
        local ok, l = pcall(contents[i])
        if ok and type(l) == 'number' then
            local rate = contentRates[i]
            if not rate then return nil end
            local okHz, hz = pcall(rate)
            if not (okHz and type(hz) == 'number' and hz > 0) then return nil end
            if 1 / hz < interval then interval = 1 / hz end
        end
    end
    return interval
end

local function extraLayer()
    local top
    local toasts = package.loaded['akacross.notifications']
    if type(toasts) == 'table' and type(toasts.HasActiveNotifications) == 'function' then
        local ok, active = pcall(toasts.HasActiveNotifications)
        if ok and active then
            local okModal, modal = pcall(toasts.HasActiveModals)
            top = (okModal and modal) and window.LAYER_WINDOW or window.LAYER_OVERLAY
        end
    end
    for i = 1, #contents do
        local ok, l = pcall(contents[i])
        if ok and type(l) == 'number' and (top == nil or l > top) then top = l end
    end
    return top
end

function Registry:_presentLayer()
    -- Under another program's screen nothing is handed over.
    if window.foreignScreen() then return nil, false end
    -- After render in the same tick: what it drew (e._wasVisible), not the
    -- conditions again.
    local tick = rawget(self.imgui or imgui, 'tick')
    local rendered = tick ~= nil and self._renderTick == tick
    local top, any = nil, false
    for _, name in ipairs(self.drawOrder) do
        local visible
        if rendered then visible = self.entries[name]._wasVisible else visible = self:visible(name) end
        if visible then
            any = true
            local l = self:layerOf(self.entries[name])
            if top == nil or l > top then top = l end
        end
    end
    local extra = extraLayer()
    if extra then
        any = true
        if top == nil or extra > top then top = extra end
    end
    return top, any
end

-- Record that this script won a raise. With a host, `assigned` is the host's
-- process-wide number; a local counter would only order this script.
function Registry:_bumpFocus(assigned)
    if assigned then self._seq = assigned; return end
    Registry._focusSeq = (Registry._focusSeq or 0) + 1
    self._seq = Registry._focusSeq
end

-- Hand each finished frame to the host, wired lazily (no renderer before the
-- first present). Without a reachable host mimgui draws normally.
-- Whether the pointer at (x, y) can touch anything of this script's: with no
-- pointer up for it and none of its windows near, mimgui's gate need not ask
-- the host who is on top. Unknown (no cursor manager attached) is yes.
local HOVER_NEAR = 16
function Registry:_hoverable(x, y)
    local c = self.cursorM
    if not (c and c.wanted) or c.wanted() or window.editing() then return true end
    if extraLayer() ~= nil then return true end
    if type(x) ~= 'number' or type(y) ~= 'number' then return true end
    return self:pointerOver(x, y, HOVER_NEAR)
end

function Registry:_wireCompositor()
    if self._composited or not self.layerClient then return end
    local imguiM = self.imgui or imgui
    if type(imguiM.DeferPresent) ~= 'function' then return end   -- older mimgui
    local client = self.layerClient
    if not client.connected or not client:connected() then return end
    local ffiM = self.ffi or require('ffi')
    local ok = imguiM.DeferPresent(function(drawData)
        local layer, any = self:_presentLayer()
        -- Nothing visible: nothing to hand over, and nothing to draw either.
        if not any then self:release(); return end
        -- The address as a number, converted once per address (mimgui hands
        -- over the same ImDrawData each frame; the cast boxed a uint64 a call).
        local ptr = self._presentPtr
        if ptr == nil or drawData ~= self._presentFor then
            ptr = tonumber(ffiM.cast('uintptr_t', drawData))
            self._presentPtr, self._presentFor = ptr, drawData
        end
        self._stuck = false   -- a present replaces a stuck frame
        if not client:present(layer, ptr, imguiM._IMGUI_VERSION or '1.72') then
            -- The host went away mid-frame: draw it ourselves.
            imguiM.RenderForeign(drawData)
        end
    end)
    self._composited = ok and true or false
    -- Every context gets the same mouse, so a click on the top menu would
    -- also press what lies under it in another mod's. mimgui's gate asks the
    -- host, which paints the windows, before letting mouse input in. Only
    -- with the compositor: otherwise the host's answer would not match.
    if self._composited and type(imguiM.SetMouseFilter) == 'function' then
        imguiM.SetMouseFilter(function(x, y) return client:coveredAt(x, y) end,
                              function(x, y) return self:_hoverable(x, y) end)
    end
end

--- Who is covering `name`, or nil. Always nil without attachLayers.
function Registry:occludedBy(name)
    local client = self.layerClient
    if not client then return nil end
    local ok, result = pcall(client.occluder, client, self.layerPrefix .. ':' .. name)
    return ok and result or nil
end

--- Is another mod's window on top at screen point (x, y)? Always false
--- without attachLayers, or with a host too old to answer.
function Registry:coveredAt(x, y)
    local client = self.layerClient
    if not client or type(client.coveredAt) ~= 'function' then return false end
    local ok, result = pcall(client.coveredAt, client, x, y)
    return ok and result == true
end

function Registry:get(name) return self.entries[name] end
function Registry:names()
    local out = {}
    for i, n in ipairs(self.order) do out[i] = n end
    return out
end

--- needsFrame() -> true while there is something to draw or finish: a
--- visible window, a close edge not yet run, a toast, or addContent content.
--- akacross.app skips the ImGui frame when false.
function Registry:needsFrame()
    if window.editBarVisible and window.editBarVisible() then return true end
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        if e._wasVisible or self:visibleThisTick(name) then return true end
    end
    return extraLayer() ~= nil
end

--- idle() -> nothing can show or finish: every window closed with its close
--- edge run, no toast or addContent content, no layout edit. visible() needs
--- open[0], so until a window opens its conditions need not be asked.
function Registry:idle()
    if window.editing() then return false end
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        if e.open[0] or e._wasVisible then return false end
    end
    return extraLayer() == nil
end

--[[
    spec.refresh = Hz (or a function returning it; nil = every frame;
    window.displayHz follows the monitor): how often idle content redraws.
    canHold() is true while every visible window has a refresh, nothing is
    opening or closing, there is no other content, the overlay host
    composites (it repaints the last frame) and no refresh is due.
    akacross.app answers mimgui's CanHold with it.
]]
local holdClock = os.clock

--[[
    The monitor's refresh rate, for `refresh = window.displayHz`: one redraw
    per frame the screen shows. EnumDisplaySettingsA(ENUM_CURRENT_SETTINGS)
    on the primary display, re-read at most every 5 s; 60 where it cannot be
    read (moondev) or reads 0/1.
]]
local DISPLAY_FALLBACK_HZ, DISPLAY_REREAD_S = 60, 5
local displayHzValue, displayHzAt, devmode = nil, -math.huge, nil

function window.displayHz()
    local now = holdClock()
    if displayHzValue and now - displayHzAt < DISPLAY_REREAD_S then return displayHzValue end
    displayHzAt = now
    local hz
    local okFfi, ffi = pcall(require, 'ffi')
    if okFfi and ffi.os == 'Windows' then
        pcall(ffi.cdef, 'int __stdcall EnumDisplaySettingsA(const char *device, unsigned long mode, void *devmode);')
        local ok, v = pcall(function()
            -- DEVMODEA is 156 bytes: dmSize (WORD) at 36, dmDisplayFrequency
            -- (DWORD) at 120. A larger buffer, zeroed, with dmSize set.
            devmode = devmode or ffi.new('uint8_t[256]')
            ffi.fill(devmode, 256)
            ffi.cast('uint16_t *', devmode + 36)[0] = 156
            if ffi.C.EnumDisplaySettingsA(nil, 0xFFFFFFFF, devmode) == 0 then return nil end
            return tonumber(ffi.cast('uint32_t *', devmode + 120)[0])
        end)
        if ok and type(v) == 'number' and v > 1 then hz = v end
    end
    displayHzValue = hz or DISPLAY_FALLBACK_HZ
    return displayHzValue
end

local function wantsPointer(e)
    local ac = e.allowCursor
    return ac == true or ((type(ac) == 'cdata' or type(ac) == 'table') and ac[0])
end

-- How near a window (px) the pointer brings a layout edit's full frame rate.
local EDIT_NEAR = 16

--- editAway() -> the layout is edited but not here: no drag of ours, no open
--- menu, the pointer away from our windows. Their outlines stay as they are.
function Registry:editAway()
    if not window.editing() or type(getCursorPos) ~= 'function' then return false end
    if imgui_funcs.dragging() then return false end
    for _, name in ipairs(self.order) do
        if wantsPointer(self.entries[name]) and self:visibleThisTick(name) then return false end
    end
    local ok, x, y = pcall(getCursorPos)
    return ok and type(x) == 'number' and type(y) == 'number' and not self:pointerOver(x, y, EDIT_NEAR)
end

-- The shortest redraw interval (s) of the visible windows while a hold is
-- possible at all, else nil.
function Registry:_holdInterval()
    if not self._composited or not self.layerClient or not self._renderedAt then return nil end
    -- editing: outlines, drags and wheel resizes follow the pointer every frame
    if window.editing() and not self:editAway() then return nil end
    local interval = math.huge
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        local visible = self:visibleThisTick(name)
        if visible ~= (e._wasVisible or false) then return nil end   -- an edge to run
        if visible then
            -- any role: nothing can be clicked or typed into while the cursor
            -- is not wanted, which akacross.app checks before asking
            if e._focusRequested then return nil end
            local hz = e.refresh
            if type(hz) == 'function' then
                local ok, v = pcall(hz)
                hz = ok and v or nil
            end
            -- A window that wants the pointer (a menu) has an idle rate even
            -- without a refresh: spec.idle (Hz; default 15; false = every
            -- frame; or a function). akacross.app holds it only while no input
            -- arrived for a moment.
            local idle = e.idle
            if type(idle) == 'function' then
                local ok, v = pcall(idle)
                -- not `ok and v or nil`: that turns an answer of false
                -- (every frame) into nil (the default rate)
                if ok then idle = v else idle = nil end
            end
            if hz == nil and idle ~= false and wantsPointer(e) then
                hz = tonumber(idle) or window.IDLE_HZ
            end
            if type(hz) ~= 'number' or hz <= 0 then return nil end
            if 1 / hz < interval then interval = 1 / hz end
        end
    end
    local extra = contentInterval()
    if not extra then return nil end
    if extra < interval then interval = extra end
    if interval < math.huge then return interval end
    -- nothing of ours on screen: the frame only carries an edit's pointer
    return window.editing() and 1 / window.IDLE_HZ or nil
end

function Registry:canHold(now)
    local interval = self:_holdInterval()
    return interval ~= nil and ((now or holdClock()) - self._renderedAt) < interval
end

--[[
    sleepFor(now, cap) -> ms, why: how long mimgui's updater may sleep with
    this registry's last frame held (SLEEP): the time until the first refresh
    is due, at most `cap`. 0 and the reason when it cannot: 'no stick' (no
    host client that can stick a frame), 'no hold', 'due'.
]]
function Registry:sleepFor(now, cap)
    local client = self.layerClient
    if not (client and client.stick) then return 0, 'no stick' end
    local interval = self:_holdInterval()
    if not interval then return 0, 'no hold' end
    local left = interval - ((now or holdClock()) - self._renderedAt)
    if left < 0.001 then return 0, 'due' end
    return math.min(math.floor(left * 1000), cap or math.huge)
end

--- pointerOver(x, y, margin) -> a screen point is over (or within `margin` of)
--- one of this registry's visible windows. akacross.app renders that one at
--- full rate under somebody's pointer.
function Registry:pointerOver(x, y, margin)
    margin = margin or 0
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        if self:visibleThisTick(name) then
            local r = self:_screenRect(e)
            if x >= r.x - margin and x < r.x + r.w + margin
               and y >= r.y - margin and y < r.y + r.h + margin then
                return true
            end
        end
    end
    return false
end

--- hold() -> true when the overlay host paints the last frame again.
function Registry:hold()
    -- nothing to paint again: the frame only carries an edit's pointer
    if window.editing() and not self:needsFrame() then return true end
    local client = self.layerClient
    if not (client and client.hold) then return false end
    local ok, held = pcall(client.hold, client)
    return ok and held == true
end

--- stick() -> true when the host paints the last frame on every frame until
--- the next present or release(): mimgui sleeps on it.
function Registry:stick()
    local client = self.layerClient
    if not (client and client.stick) then return false end
    local ok, stuck = pcall(client.stick, client)
    self._stuck = ok and stuck == true
    return self._stuck
end

--- release(): nothing to show; a stuck frame must not stay on screen.
function Registry:release()
    if not self._stuck then return end
    self._stuck = false
    local client = self.layerClient
    if client and client.release then pcall(client.release, client) end
end

-- visible(name) -> bool. The single predicate behind both render and cursor.
--[[
    Another program's screen over the game (open.mp's server browser, see
    akacross.omp_browser; Unity RP's ESC menu, akacross.urp_menu): it takes
    the input, so every window counts as hidden meanwhile. `open` is
    untouched. Resolved on first use; false = not installed.
]]
local foreign = {}
local function foreignOpen(name)
    local mod = foreign[name]
    if mod == nil then
        local ok, m = pcall(require, name)
        mod = ok and type(m) == 'table' and type(m.open) == 'function' and m or false
        foreign[name] = mod
    end
    if not mod then return false end
    local ok, open = pcall(mod.open)
    return ok and open == true
end
function window.foreignScreen()
    return foreignOpen('akacross.omp_browser') or foreignOpen('akacross.urp_menu')
end

function Registry:visible(name)
    local e = self.entries[name]
    if not e or not e.open[0] then return false end
    if window.foreignScreen() then return false end
    local ok, result = pcall(e.conditions)
    if not ok then
        self.log(('akacross.window: %s conditions error: %s'):format(name, tostring(result)))
        return false
    end
    -- whileEditing: shown while editing even when it would be hidden (a feed
    -- with nothing in it, a gauge while on foot), so it can still be placed
    if not result and e.movable and e.whileEditing and window.editing() then
        local w = e.whileEditing
        if type(w) == 'function' then
            local okW, v = pcall(w)
            w = okW and v
        end
        if w then return true end
    end
    return result and true or false
end

--[[
    visibleThisTick(name): visible(name), worked out once per mimgui updater
    tick (imgui.tick). The cursor manager, needsFrame, canHold and pointerOver
    all ask in the same tick, and conditions can cost several natives. Render
    asks visible() itself, fresh. Without a tick (stock mimgui): visible().
]]
function Registry:visibleThisTick(name)
    local tick = rawget(self.imgui or imgui, 'tick')
    local e = self.entries[name]
    if tick == nil or not e then return self:visible(name) end
    if e._visibleTick ~= tick then
        e._visibleTick, e._visibleNow = tick, self:visible(name)
    end
    return e._visibleNow
end

--[[
    Escape acts on the interactive window ImGui reported focused last frame.
    A window takes Escape when `escape` says so (false, true, or a function
    asked each time), otherwise when it holds the cursor; role = 'overlay'
    never does.
]]
function Registry:_takesEscape(name)
    local e = self.entries[name]
    if e.role ~= window.ROLE_WINDOW then return false end
    local esc = e.escape
    if esc == nil then
        return (e.allowCursor and e.allowCursor[0]) and true or false
    end
    if type(esc) == 'function' then
        local ok, want = pcall(esc, name)
        if not ok then
            self.log(('akacross.window: %s escape error: %s'):format(name, tostring(want)))
            return false
        end
        return want and true or false
    end
    return esc and true or false
end

function Registry:escapeTarget()
    local name = self.focused
    if name and self:visible(name) and self:_takesEscape(name) then return name end
    return nil
end

-- Deferred like opening and dragging, so it is safe outside a frame; the next
-- render brings the window forward.
function Registry:focus(name)
    local e = self.entries[name]
    if not e or e.role ~= window.ROLE_WINDOW then return false end
    e._focusRequested = true
    return true
end

-- Close what Escape points at. A window's `onEscape` runs instead of clearing
-- `open`: true means the key was spent (an armed overlay disarming).
function Registry:closeEscapeTarget()
    local name = self:escapeTarget()
    if not name then return end
    local e = self.entries[name]
    if e.onEscape then
        local ok, handled = pcall(e.onEscape, name)
        if not ok then
            self.log(('akacross.window: %s onEscape error: %s'):format(name, tostring(handled)))
        elseif handled then
            return
        end
    end
    e.open[0] = false
end

-- buildSizes() -> registry: every sizer, then a reclamp. On load and from
-- scaleM.onRebuild.
function Registry:buildSizes()
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        -- titlebarHeight is a base height, scaled here: style.titleBar takes
        -- `scaledHeight` verbatim, and the same number is the drag zone. The
        -- base is kept apart so a rebuild never scales twice. Overlays pass -1.
        if scaleM and e.titlebarHeight and e.titlebarHeight[0] > 0 then
            e._baseTitlebar = e._baseTitlebar or e.titlebarHeight[0]
            e.titlebarHeight[0] = scaleM.i(e._baseTitlebar)
        end
        if e.sizer then
            local ok, err = pcall(e.sizer, e.size)
            if not ok then
                self.log(('akacross.window: %s sizer error: %s'):format(name, tostring(err)))
            end
        end
    end
    return self:clamp()
end

-- clamp() -> registry: keep saved anchors on screen (a position saved at a
-- larger resolution, or a window since grown). Same box math as the drag.
-- Clamps `out` (default: the entry's own pos) so the window's box is on screen.
local function clampEntry(sr, e, out)
    -- same rect the drag uses, so the two agree on an auto-resize window
    local pos, size, pivot = e.pos, dragRect(e), e.pivot
    if not (sr and pos and size and pivot) then return end
    out = out or pos
    local border = (e.borderSize and e.borderSize[0]) or 0
    local w = size.x > 0 and size.x or 0
    local h = size.y > 0 and size.y or 0
    local boxX = pos.x - w * pivot.x
    local boxY = pos.y - h * pivot.y
    local maxX = math.max(border / 2, sr.x - w - border / 2)
    local maxY = math.max(border / 2, sr.y - h - border / 2)
    if boxX < border / 2 then boxX = border / 2 elseif boxX > maxX then boxX = maxX end
    if boxY < border / 2 then boxY = border / 2 elseif boxY > maxY then boxY = maxY end
    out.x = boxX + w * pivot.x
    out.y = boxY + h * pivot.y
end

function Registry:clamp()
    for _, name in ipairs(self.order) do clampEntry(self.screenRes, self.entries[name]) end
    return self
end

-- Drag + place one window. Mirrors autobind's setupWindowDraggingAndSize.
function Registry:_placeWindow(name, e)
    local dragging = self:_draggable(e)
    local border = (e.borderSize and e.borderSize[0]) or 0
    local titlebar = (e.titlebarHeight and e.titlebarHeight[0]) or -1
    -- Clamped as drawn, every frame: an onOpen can restore a position after
    -- buildSizes. Only the drawn position is clamped, so a window that grows
    -- for a moment near an edge is not pushed for good; a drag saves where it
    -- ends.
    local shown = e._shownPos or imgui.ImVec2(0, 0)
    e._shownPos = shown   -- kept: _startDrag tests the box where it is drawn
    shown.x, shown.y = e.pos.x, e.pos.y
    clampEntry(self.screenRes, e, shown)
    local moved, posX, posY = imgui_funcs.handleWindowDragging(
        name, shown, dragRect(e), e.pivot, border,
        self.mousePos, self.screenRes, dragging, titlebar, false)
    if moved then
        e.pos.x, e.pos.y = posX, posY
        shown.x, shown.y = posX, posY
    end
    imgui.SetNextWindowPos(shown, imgui.Cond.Always, e.pivot)
    -- Size 0 is unmeasured (no sizer yet, or ImGui's auto-resize): leave the
    -- size to ImGui.
    if e.size.x > 0 or e.size.y > 0 then
        imgui.SetNextWindowSize(e.size, imgui.Cond.Always)
    end
end

-- Draggable right now? `dragging` is a bool cdata or a function asked each
-- frame (fastmap's minimap moves only while its menu is open). A throwing
-- function reads as no.
function Registry:_draggable(e)
    if e.movable then return window.editing() end
    local d = e.dragging
    if d == nil then return false end
    if type(d) == 'function' then
        local ok, value = pcall(d)
        return ok and value and true or false
    end
    return d[0] and true or false
end

--- Is the cursor on this overlay's own box, with nothing above it there?
--- Only consulted for windows that asked with `dragOverWindows`.
function Registry:_overlayGrabbable(name, e)
    local mp = self.mousePos
    if not mp then return false end
    local function covers(rect)
        return mp.x >= rect.x and mp.x < rect.x + rect.w
           and mp.y >= rect.y and mp.y < rect.y + rect.h
    end
    if not covers(self:_screenRect(e)) then return false end
    local mine = self:layerOf(e)
    for _, other in ipairs(self.drawOrder) do
        if other ~= name and self:visible(other) then
            local oe = self.entries[other]
            if self:layerOf(oe) > mine and covers(self:_screenRect(oe)) then
                return false
            end
        end
    end
    -- The point, not the box: occludedBy() would make the whole minimap
    -- ungrabbable under one HUD element over its corner. coveredAt is what
    -- mimgui's mouse filter asks too.
    return not self:coveredAt(mp.x, mp.y)
end

-- Inside Begin/End, after widgets claimed their clicks. ImGui's hover test
-- respects z-order, child windows, popups and active items, where a bare
-- rectangle test would accept a covered title bar.
function Registry:_startDrag(name, e)
    if not e.open[0] or not self:_draggable(e)
        or not imgui.IsMouseClicked(0) then return end
    local canStart
    if e.role == window.ROLE_OVERLAY and e.dragOverWindows then
        -- Grabbable on its own box even over a window (the full map is
        -- screen-sized, so "any window hovered" would always say no). The
        -- drag helper still refuses on a hovered or active item.
        canStart = self:_overlayGrabbable(name, e)
    elseif e.role == window.ROLE_OVERLAY then
        -- NoMouseInputs overlays are manually draggable only on bare space.
        canStart = not imgui.IsWindowHovered(imgui.HoveredFlags.AnyWindow)
    else
        canStart = imgui.IsWindowHovered(imgui.HoveredFlags.RootAndChildWindows)
    end
    if not canStart then return end
    local _, _, _, started = imgui_funcs.handleWindowDragging(
        name, e._shownPos or e.pos, dragRect(e), e.pivot, (e.borderSize and e.borderSize[0]) or 0,
        self.mousePos, self.screenRes, true,
        (e.titlebarHeight and e.titlebarHeight[0]) or -1, true)
    if started and e.role == window.ROLE_WINDOW then imgui.SetWindowFocus() end
end

-- A failing draw fails every frame: the first error is reported at once, then
-- repeats are counted and summarised instead of flooding the log.
function Registry:_reportDrawError(name, err)
    local key = name .. '\0' .. tostring(err)
    local record = self.errorSeen[key]
    if not record then
        self.errorSeen[key] = {count = 1, reported = 1}
        self.log(('akacross.window: %s draw error: %s'):format(name, tostring(err)))
        return
    end

    record.count = record.count + 1
    -- 1, 10, 100, 1000, ...
    if record.count >= record.reported * 10 then
        record.reported = record.count
        self.log(('akacross.window: %s draw error (x%d): %s')
            :format(name, record.count, tostring(err)))
    end
end

-- Forget suppressed errors, so a fixed-then-broken-again window reports afresh.
function Registry:clearErrors()
    self.errorSeen = {}
    return self
end

--[[
    render() -> drawnCount, escapeClosed
    From inside a mimgui OnFrame. A draw that throws still gets its End() and
    its style pops: ImGui state is global to the frame.
]]
local perfModule

function Registry:render()
    self._renderedAt = holdClock()
    self._renderTick = rawget(self.imgui or imgui, 'tick')
    -- /perf row ui:frame/windows: this call outside the windows' own draws
    if perfModule == nil then
        local ok, p = pcall(require, 'akacross.perf')
        perfModule = ok and type(p) == 'table' and p or false
    end
    local framePerf = perfModule and perfModule.on and perfModule
    local ft, fm, drawMs, drawKb = nil, nil, 0, 0
    if framePerf then ft, fm = framePerf.begin() end
    local drawn = 0
    local focusedThisFrame, clickedThisFrame, requestedThisFrame
    -- Any button, so a right-click on a menu raises it like a left-click does.
    local pressed = imgui.IsMouseClicked(0) or imgui.IsMouseClicked(1)
                 or imgui.IsMouseClicked(2)
    -- Submitted in layer order, lowest first; ImGui keeps the interactive
    -- windows' z-order among themselves from there.
    if self._dynamicLayers then self:_rebuildDrawOrder(true) end
    do
        local names = self.drawOrder
        for _, name in ipairs(names) do
            local e = self.entries[name]
            local isVisible = self:visible(name)

            -- Cross-script layering, when attachLayers said to: publishes the
            -- window's intent (its space) for as long as it is open, and its
            -- closing once (a call to the host each).
            if self.layerClient and (isVisible or not e._retired) then
                e._retired = not isVisible
                if e._streamPrefix ~= self.layerPrefix then
                    e._streamPrefix, e._stream = self.layerPrefix, self.layerPrefix .. ':' .. name
                end
                pcall(self.layerClient.declare, self.layerClient, e._stream, self:layerOf(e),
                      isVisible and self:_screenRect(e) or nil, isVisible)
            end

            -- Edge detection before anything draws, so onOpen can size or
            -- reset state that this very frame will read.
            if isVisible ~= (e._wasVisible or false) then
                e._wasVisible = isVisible
                if isVisible and e.role == window.ROLE_WINDOW then
                    -- A newly opened menu gets focus: above older menus,
                    -- passive overlays stay below.
                    e._focusRequested = true
                end
                -- not `isVisible and e.onOpen or e.onClose`: with no onOpen
                -- that ran onClose when the window OPENED
                local hook
                if isVisible then hook = e.onOpen else hook = e.onClose end
                if hook then
                    local ok, err = pcall(hook, name)
                    if not ok then
                        self.log(('akacross.window: %s %s hook error: %s')
                            :format(name, isVisible and 'onOpen' or 'onClose', tostring(err)))
                    end
                end
            end

            if isVisible then
                local pusher = self.pusher
                pusher.vars, pusher.colors, pusher.fonts = 0, 0, 0

                if e.style then
                    local ok, err = pcall(e.style, pusher)
                    if not ok then
                        self.log(('akacross.window: %s style error: %s'):format(name, tostring(err)))
                    end
                end

                self:_placeWindow(name, e)

                if e._focusRequested then
                    imgui.SetNextWindowFocus()
                    e._focusRequested = false
                    -- Opened or focused by code, not by a click: there is no
                    -- point for the host to arbitrate, it simply comes forward.
                    if e.role == window.ROLE_WINDOW then requestedThisFrame = name end
                end

                local flags = e.flags
                local editingThis = e.movable and window.editing()
                if editingThis and e.role == window.ROLE_WINDOW then
                    -- a window that ignores the mouse in play takes it while
                    -- editing, or it could not be grabbed
                    flags = bit.band(flags, bit.bnot(imgui.WindowFlags.NoMouseInputs or 0))
                end
                local opened = imgui.Begin(name, e.open, flags)

                -- Record what ImGui actually made this window, so an
                -- auto-resize window has a drag box next frame. Valid between
                -- Begin and End whether or not the window is collapsed.
                -- Width and height as numbers: GetWindowSize returned a new
                -- ImVec2 per window per frame.
                local actualW, actualH
                if imgui.GetWindowWidth and imgui.GetWindowHeight then
                    actualW, actualH = imgui.GetWindowWidth(), imgui.GetWindowHeight()
                else
                    local actual = imgui.GetWindowSize()
                    actualW, actualH = actual.x, actual.y
                end
                if not e.measured then
                    e.measured = imgui.ImVec2(actualW, actualH)
                else
                    e.measured.x, e.measured.y = actualW, actualH
                end

                if opened then
                    if e.overlay and not e.overlay[0] and self.onTitleBar then
                        local title = e.title and e.title() or name
                        pcall(self.onTitleBar, name, title)
                    end
                    if e.draw then
                        -- /perf: one row per window, nested under the frame's event
                        local perf, pt, pm = framePerf, nil, nil
                        if perf then pt, pm = perf.begin() end
                        local ok, err = pcall(e.draw)
                        if pt then
                            e._perfKey = e._perfKey or ('ui:' .. name)
                            perf.finish(e._perfKey, pt, pm, true)
                            local at, am = perf.begin()
                            if at then drawMs, drawKb = drawMs + (at - pt), drawKb + (am - pm) end
                        end
                        if not ok then
                            if self.onError then
                                pcall(self.onError, name, err)
                            else
                                self:_reportDrawError(name, err)
                            end
                        end
                    end
                    drawn = drawn + 1
                end
                if editingThis then self:_drawEditFrame(name, e) end
                self:_startDrag(name, e)
                if e.role == window.ROLE_WINDOW
                    and imgui.IsWindowFocused(imgui.FocusedFlags.RootAndChildWindows) then
                    focusedThisFrame = name
                end
                if e.role == window.ROLE_WINDOW and pressed
                    and imgui.IsWindowHovered(imgui.HoveredFlags.RootAndChildWindows) then
                    clickedThisFrame = name
                end
                imgui.End()
                pusher:_unwind()
            else
                imgui_funcs.resetCurrentWindowDragging(name)
            end
        end
    end
    --[[
        A click on one of this script's windows raises it among its layer only
        if the host agrees this script was the one clicked (overlapping menus
        both see the click). Asked on every click, not on focus changes: ImGui
        focus is per context and would not change while only one mod is
        clicked. Programmatic focus just raises; without a host, the change of
        focus raises.
    ]]
    local client = self.layerClient
    if client and client.focusAt and client.connected and client:connected() then
        if requestedThisFrame and client.raise then
            local assigned = client:raise(self.layerPrefix .. ':' .. requestedThisFrame)
            if assigned then self:_bumpFocus(assigned) end
        elseif clickedThisFrame then
            local mp = self.mousePos
            local assigned = client:focusAt(self.layerPrefix .. ':' .. clickedThisFrame,
                                            mp and mp.x or 0, mp and mp.y or 0)
            -- nil: another script's window was on top at that point.
            if assigned then self:_bumpFocus(assigned) end
        end
    elseif focusedThisFrame and focusedThisFrame ~= self.focused then
        self:_bumpFocus()
    end
    self.focused = focusedThisFrame
    self:_editWheel()
    self:_drawEditBar()
    self:_wireCompositor()
    -- Escape resolves after this frame's focus is known, so a click and an
    -- Escape in one frame never close the previously focused menu.
    local escapeClosed = window.escapeTick()
    window.publishTextInput()
    if ft then framePerf.finish('ui:frame/windows', ft + drawMs, fm + drawKb, true) end
    return drawn, escapeClosed
end

--[[
    Is an ImGui text field focused in ANY script? A letter hotkey must stand
    down while someone types, and each script has its own ImGui context. A
    script whose field is focused writes the tick into a process environment
    variable once per frame; a hotkey asks whether one was written within
    the last few frames. A crashed writer ages out. Without kernel32
    (moondev) it is this script's context only.
]]
local TEXT_INPUT_VAR = 'AKACROSS_TEXT_INPUT_TICK'
local TEXT_INPUT_MAX_AGE_MS = 250
local k32   -- ffi.C with the three calls declared, or false when unavailable
local tickBuf

local function kernel32()
    if k32 == nil then
        k32 = false
        local okFfi, ffi = pcall(require, 'ffi')
        if okFfi and ffi.os == 'Windows' then
            -- One pcall per declaration: another module may have declared it.
            pcall(ffi.cdef, 'int __stdcall SetEnvironmentVariableA(const char *name, const char *value);')
            pcall(ffi.cdef, 'unsigned long __stdcall GetEnvironmentVariableA(const char *name, char *buf, unsigned long size);')
            pcall(ffi.cdef, 'unsigned long __stdcall GetTickCount(void);')
            local ok = pcall(function()
                return ffi.C.SetEnvironmentVariableA and ffi.C.GetEnvironmentVariableA and ffi.C.GetTickCount
            end)
            if ok then
                k32 = ffi.C
                tickBuf = ffi.new('char[16]')
            end
        end
    end
    return k32 or nil
end

local function ownTextInput()
    local ok, io = pcall(imgui.GetIO)
    return ok and io ~= nil and io.WantTextInput == true
end

--- Called by render() once per frame. Writes only while a field is focused.
function window.publishTextInput()
    if not ownTextInput() then return end
    local c = kernel32()
    if c then c.SetEnvironmentVariableA(TEXT_INPUT_VAR, tostring(tonumber(c.GetTickCount()))) end
end

--- True while any script's ImGui text field has focus (see above). Cheap
--- enough for a keypress; do not poll it every frame for no reason.
-- One function for the module's life: a closure per call was garbage on
-- every frame a bind's key was held (the hotkeys poll asks here).
local function readTextInput()
    local c = kernel32()
    if not c then
        return ownTextInput()
    end
    local n = tonumber(c.GetEnvironmentVariableA(TEXT_INPUT_VAR, tickBuf, 16))
    if n == 0 or n >= 16 then return false end
    local t = tonumber(require('ffi').string(tickBuf, n))
    if not t then return false end
    -- GetTickCount wraps at 2^32 ms (49.7 days); age modulo that.
    local age = (tonumber(c.GetTickCount()) - t) % 4294967296
    return age < TEXT_INPUT_MAX_AGE_MS
end
function window.textInputActive()
    local ok, active = pcall(readTextInput)
    return not ok or active == true
end

--[[
    Layout edit: on-screen elements (windows added with `movable = true`, and
    editors declared with addEditable) move and resize only while the layout
    is edited - this mod's (its Interface tab) or every mod's (Edit all, the
    overlay host's /layout). The global switch is a process environment
    variable, like the text-input tick.

    While editing, a movable window takes the pointer, holds the player
    still, shows an outline and its name, drags from anywhere that is not a
    control, and resizes with the wheel when it has `resize`:

        resize = {get = function() return cdata end | cdata,   -- a float[1]
                  min = 0.5, max = 2.5, step = 0.05,
                  onChange = fn,     -- every notch (geometry)
                  onCommit = fn}     -- once the wheel rests (a font re-bake)

    `whileEditing = true` (or a function) shows it while editing even when its
    conditions say no, so it can be placed. Escape ends an edit before it
    closes any menu. A local edit draws a Done bar; a global one has the
    overlay host's banner alone.
]]
window.EDIT_VAR = 'AKACROSS_LAYOUT_EDIT'
local editLocal, editFallback = false, false
local editPolledAt, editPolled, editBuf = -1, false, nil
local EDIT_POLL = 0.1

local function readGlobalEdit()
    local c = kernel32()
    if not c then return editFallback end
    editBuf = editBuf or require('ffi').new('char[4]')
    local n = tonumber(c.GetEnvironmentVariableA(window.EDIT_VAR, editBuf, 4))
    return n == 1 and editBuf[0] == 49   -- "1"
end

--- Every mod's layout is being edited (polled at most ten times a second).
function window.globalEditing()
    local now = os.clock()
    if now - editPolledAt >= EDIT_POLL or now < editPolledAt then
        editPolledAt = now
        local ok, v = pcall(readGlobalEdit)
        editPolled = ok and v == true
    end
    return editPolled
end
function window.localEditing() return editLocal end
--- This mod's on-screen elements move and resize right now.
function window.editing() return editLocal or window.globalEditing() end
--- 'global', 'local' or nil.
function window.editScope()
    if window.globalEditing() then return 'global' end
    return editLocal and 'local' or nil
end

--- setEditing('local' | 'global', on). setEditing(nil, false) ends both.
function window.setEditing(scope, on)
    on = on and true or false
    if scope == nil or scope == 'local' then editLocal = scope == 'local' and on end
    if scope == nil or scope == 'global' then
        if scope == 'global' or window.globalEditing() then
            local c = kernel32()
            if c then pcall(c.SetEnvironmentVariableA, window.EDIT_VAR, on and '1' or '0') end
            editFallback = scope == 'global' and on
            editPolled, editPolledAt = scope == 'global' and on, os.clock()
        end
    end
end

--- An on-screen editor of the mod's own that follows the layout edit (hud's
--- text elements, autobind's boxes, the badge): counts as editable, so the
--- Interface tab offers the buttons, and keeps the pointer up while editing.
function window.addEditable()
    window._editables = (window._editables or 0) + 1
    window._customEditors = (window._customEditors or 0) + 1
end
function window.hasEditables() return (window._editables or 0) > 0 end

--- The Done bar shows in the mod that is editing alone. A global edit has
--- the overlay host's banner instead, however it was started.
function window.editBarVisible()
    return editLocal and not window.globalEditing()
end

editEscape = {
    armed = function() return window.editing() end,
    close = function() window.setEditing(nil, false) end,
}

-- The edit colours: one amber for every mod, so a global edit reads as one tool.
local EDIT_LINE, EDIT_FILL, EDIT_TAG, EDIT_INK = 0xFF2EB8F2, 0x182EB8F2, 0xE6141820, 0xFFFFFFFF
local ea, eb = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local function editRect(dl, x1, y1, x2, y2, col)
    ea.x, ea.y, eb.x, eb.y = x1, y1, x2, y2
    dl:AddRectFilled(ea, eb, col)
end

local function resizeVar(e)
    local r = e.resize
    if not r then return nil end
    local v = r.get
    if type(v) == 'function' then
        local ok, got = pcall(v)
        v = ok and got or nil
    end
    return v
end

--- Inside the window, after its content: the outline and the name tag.
function Registry:_drawEditFrame(name, e)
    local okDl, dl = pcall(imgui.GetForegroundDrawList)
    if not okDl or dl == nil then return end
    local p, sz = imgui.GetWindowPos(), imgui.GetWindowSize()
    local x1, y1, x2, y2 = p.x, p.y, p.x + sz.x, p.y + sz.y
    local t = math.max(1, math.floor((scaleM and scaleM.f(2) or 2) + 0.5))
    editRect(dl, x1, y1, x2, y2, EDIT_FILL)
    editRect(dl, x1, y1, x2, y1 + t, EDIT_LINE)
    editRect(dl, x1, y2 - t, x2, y2, EDIT_LINE)
    editRect(dl, x1, y1, x1 + t, y2, EDIT_LINE)
    editRect(dl, x2 - t, y1, x2, y2, EDIT_LINE)
    local label = e.label or name
    if window.globalEditing() and self.owner then label = self.owner .. '  ' .. label end
    local v = resizeVar(e)
    if v then label = ('%s  %d%%'):format(label, math.floor(v[0] * 100 + 0.5)) end
    local ts = imgui.CalcTextSize(label)
    local pad = t * 2
    -- above the box when there is room, inside its top edge when not
    local ty = y1 - ts.y - pad * 2
    if ty < 0 then ty = y1 + t end
    editRect(dl, x1, ty, x1 + ts.x + pad * 2, ty + ts.y + pad * 2, EDIT_TAG)
    ea.x, ea.y = x1 + pad, ty + pad
    dl:AddText(ea, EDIT_INK, label)
end

--- The wheel over a resizable element while editing: the topmost one under
--- the pointer, on this mod's side of anything another mod draws above it.
function Registry:_editWheel()
    local now = os.clock()
    -- a resize commits once the wheel has rested
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        if e._resizeAt and now - e._resizeAt > 0.35 then
            e._resizeAt = nil
            if e.resize.onCommit then pcall(e.resize.onCommit) end
        end
    end
    if not window.editing() then return end
    local okIo, io = pcall(imgui.GetIO)
    local wheel = okIo and io ~= nil and io.MouseWheel or 0
    if wheel == 0 then return end
    local mp = self.mousePos
    if not mp then return end
    local client = self.layerClient
    if client and client.coveredAt then
        local ok, covered = pcall(client.coveredAt, client, mp.x, mp.y)
        if ok and covered then return end
    end
    for i = #self.drawOrder, 1, -1 do
        local name = self.drawOrder[i]
        local e = self.entries[name]
        if e._wasVisible then
            local shown = e._shownPos or e.pos
            local size = dragRect(e)
            local x0, y0 = shown.x - size.x * e.pivot.x, shown.y - size.y * e.pivot.y
            if mp.x >= x0 and mp.x < x0 + size.x and mp.y >= y0 and mp.y < y0 + size.y then
                -- a menu of ours over it takes its own wheel (a list scrolls)
                if not e.movable then return end
                local v = resizeVar(e)
                if not v then return end
                local r = e.resize
                local step = r.step or 0.05
                local value = math.max(r.min or 0.5, math.min(r.max or 2.5, v[0] + (wheel > 0 and step or -step)))
                value = math.floor(value / step + 0.5) * step
                if value ~= v[0] then
                    v[0] = value
                    if r.onChange then pcall(r.onChange) end
                    e._resizeAt = now
                end
                return
            end
        end
    end
end

local barFlags
--- The Done bar, top centre, in the mod that is editing alone.
function Registry:_drawEditBar()
    if not window.editBarVisible() then return end
    local sr = self.screenRes
    local f = imgui.WindowFlags
    barFlags = barFlags or (f.NoTitleBar + f.NoResize + f.NoMove + f.NoCollapse + f.NoSavedSettings
        + f.AlwaysAutoResize + f.NoFocusOnAppearing + (f.NoNav or 0))
    ea.x, ea.y = sr.x / 2, (scaleM and scaleM.f(46) or 46)
    eb.x, eb.y = 0.5, 0
    imgui.SetNextWindowPos(ea, imgui.Cond.Always, eb)
    if imgui.Begin('##akacrossLayoutEdit', nil, barFlags) then
        imgui.Text(('Editing the layout of %s'):format(self.owner or 'this mod'))
        imgui.TextDisabled('Drag an outlined element to move it, scroll over it to resize. Escape also finishes.')
        if imgui.Button('Done##akacrossLayoutEdit') then window.setEditing(nil, false) end
    end
    imgui.End()
end

--[[
    attachCursor(cursorM, prefix) -> registry
    Every window becomes a cursor/input consumer with the render predicate as
    its condition. `input` defaults to true: dragging reads ImGui's mouse. A
    window giving look back to the game while open (sensitivity's test-look)
    sets `allowInput` to the same bool as `allowCursor`.
]]
function Registry:attachCursor(cursorM, prefix)
    if not cursorM then return self end
    self.cursorM = cursorM
    prefix = prefix or 'window'
    for _, name in ipairs(self.order) do
        local e = self.entries[name]
        local input = true
        if e.allowInput then
            input = function() return e.allowInput[0] and true or false end
        end
        cursorM.register(prefix .. ':' .. name, {
            condition = function() return self:visibleThisTick(name) end,
            quiet = true,   -- visible only once open: idle() sees it
            -- a movable window wants the pointer, and holds the player still
            -- (the wheel resizes instead of switching weapons), while editing
            cursor = function()
                if e.movable and window.editing() then return true end
                return e.allowCursor and e.allowCursor[0] or false
            end,
            input = input,
            lock = function()
                if e.movable and window.editing() then return true end
                return e.lockPlayer and e.lockPlayer[0] or false
            end,
        })
    end
    -- the Done bar, and editing with nothing of ours on screen (hud's editor)
    cursorM.register(prefix .. ':layoutEdit', {
        condition = function() return window.editBarVisible() or (window.editing() and (window._customEditors or 0) > 0) end,
        cursor = true, input = true, lock = true,
        quiet = true,   -- only while editing: idle() sees it
    })
    return self
end

return window
