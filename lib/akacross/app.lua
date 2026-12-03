--[[
    akacross.app - the UI half of a mod's entry. The entry declares what is
    its own (accent, windows, extra font faces, hooks) and this does the rest,
    in one order:

        OnInitialize   IniFilename = nil; scale.recompute(uiScale); setDpi;
                       atlas seed; FontGlobalScale = 1; pick the font; REBUILD
                       (so the menu face is Fonts[0] at boot, exactly as after
                       every Apply); theme; onInit; buildSizes
        commitScale    recompute -> rebuild -> theme -> onScale -> buildSizes,
                       only from the BEFORE-frame hook (a rebuild inside the
                       draw callback faults cimguidx9.dll)
        frame          cond = alive() and active() and needsFrame(); before: the
                       pending scale commit, beforeFrame; draw: mouse position,
                       prepare (false skips), toasts, windows, afterWindows,
                       modals, afterModals
        wiring         cursor.setup{guards}, attach the frame, attachCursor,
                       attachLayers (the overlay host's z-order and click
                       arbitration), notification.AttachCursor

        local app = appM.new{
            imgui = imgui, scale = scaleM, style = styleM, window = windowM,
            cursor = cursorM, notification = notification,
            fontAtlas = fontAtlasM, icons = uiM, imguiF = imguiF,
            name = scriptName, label = shortName:upper(), log = log,
            alive = function() return not terminating end,
            accent = ACCENT, accentDim = ACCENT_DIM,
            uiScale = Settings.uiScale,
        }
        local windows = app.windows
        windows:add('Settings', {...})
        app:start()
        -- on Apply: app:requestScale()

    OPTIONS (beyond the modules above; all optional)
        screenRes, mousePos   ImVec2s the mod already shares (else made here)
        titlebarFill          ImVec4 for the shared title bar (default #1A2029)
        titleBar              false = the registry's default bar, or a function
                              (name, title) replacing the shared one
        fonts                 {faces = {{name, size = px|fn, path = fn, icons =
                              bool}, ...}, paths = {...}} - the first face is
                              the menu face (Fonts[0]). Default: one `menu`
                              face at MENU_FONT_PX with icons. {build =
                              fn(fonts, app)} adds the faces itself (glyph
                              ranges, embedded fonts - radio); the order of the
                              boot and every re-bake stays this module's.
                              false: no atlas (the fonts are not this state's to
                              re-bake - hud)
        applyStyle            fn(app) replacing styleM.apply(accent, accentDim)
        uiScale               float[1], or fn -> float[1] when the config swaps it
        guards, cursorLog     for cursor.setup
        windowLog             the registry's log option
        deferCursor           wire the cursor at OnInitialize, not in start()
                              (hud: its host tests have no lua_thread)
        notificationActive    the condition handed to notification.AttachCursor
        active                fn: an extra frame condition
        alwaysFrame           true: build a frame every frame even with
                              nothing to draw
        onInit(app), onScale(app), beforeFrame(app), prepare(player) -> false
        skips the frame, afterWindows(...windows:render() results),
        afterModals(), onWire(app) - after the cursor wiring
]]

-- No frame is built with nothing to draw or finish (windows:needsFrame(): a
-- visible window, a pending close edge, a toast, addContent content) unless
-- cursor.wanted() (the pointer is shown through this frame). Always until
-- mimgui has initialized once. mimgui feeds input only to an active frame,
-- so nothing queues while idle.
local M = { _VERSION = '0.4.1' }

M.MENU_FONT_PX = 14.0
-- The longest mimgui SLEEP with a frame held: how late a held overlay can
-- change (about one 60 Hz frame).
M.SLEEP_MS = 16
-- The sleep with nothing to show (no window visible, no toast, no pointer):
-- how late a menu can open or an overlay's conditions can turn true. Each
-- tick costs about the same however little it does.
M.IDLE_MS = 33

-- fonts = false: the menu draws in mimgui's own face (Fonts[0]), scaled by
-- FontGlobalScale. That face is baked at 14 px times the DPI scale (mimgui's
-- scaling mode 3; mode 4 scales every AddFont alike; modes 0-2 bake at 14),
-- never at the UI scale, so FontGlobalScale carries the UI scale from the
-- first frame.
local function faceBake(imgui)
    local okMode, mode = pcall(function() return imgui.GetDpiScalingMode() end)
    if not okMode or type(mode) ~= 'number' then mode = 3 end
    local okDpi, dpi = pcall(function() return imgui.GetDpiScale() end)
    if not okDpi or type(dpi) ~= 'number' or dpi <= 0 then dpi = 1.0 end
    if mode == 3 or mode == 4 then
        return math.floor(dpi * M.MENU_FONT_PX) / M.MENU_FONT_PX, mode   -- mimgui floors the pixel size
    end
    return 1.0, mode
end

local function defaultFontPaths()
    local wd = type(getWorkingDirectory) == 'function' and getWorkingDirectory() or '.'
    local fontsDir = type(getFolderPath) == 'function' and getFolderPath(0x14) or ''
    return {
        wd .. '\\resource\\fonts\\SamsungSans-Medium.ttf',
        fontsDir .. '\\trebucbd.ttf',   -- CSIDL_FONTS, autobind's fallback
    }
end

local App = {}
App.__index = App

-- uiScale is a float[1], or a function returning one (radio's config load
-- replaces the cdata).
local function scaleOf(o)
    local v = o.uiScale
    if type(v) == 'function' then v = v() end
    return v and v[0] or 1.0
end

local function say(app, level, fmt, ...)
    local log = app.o.log
    if log and log[level] then log[level](fmt, ...) end
end

function M.new(o)
    assert(type(o) == 'table', 'akacross.app: options required')
    for _, key in ipairs({'imgui', 'scale', 'style', 'window', 'cursor', 'name', 'alive'}) do
        assert(o[key] ~= nil, 'akacross.app: ' .. key .. ' is required')
    end
    local imgui = o.imgui
    local app = setmetatable({o = o, imgui = imgui, scaleDirty = false}, App)

    app.mousePos = o.mousePos or imgui.ImVec2(0, 0)
    if o.screenRes then
        app.screenRes = o.screenRes
    else
        local w, h = getScreenResolution()
        app.screenRes = imgui.ImVec2(w, h)
    end
    app.titlebarFill = o.titlebarFill or imgui.ImVec4(0x1A / 255, 0x20 / 255, 0x29 / 255, 1.0)

    -- ------------------------------------------------------------------ fonts
    app.fonts = {}
    if o.fonts ~= false and o.fontAtlas then
        local spec = o.fonts or {}
        local faces = spec.faces or {{name = 'menu', icons = true}}
        app.faceOrder = {}
        for i, face in ipairs(faces) do
            local f = {name = face.name, size = imgui.new.float(0), ptr = nil,
                       px = face.size or M.MENU_FONT_PX, path = face.path, icons = face.icons}
            app.fonts[face.name] = f
            app.faceOrder[i] = f
        end
        app.fontPaths = spec.paths or defaultFontPaths()
        local function sizeOf(f)
            if type(f.px) == 'function' then return f.px() end
            return o.scale.font(f.px)
        end
        -- Dynamic fonts (1.92+): a scale change sets each face's size in
        -- place; PushFont(face) draws at LegacySize. A custom build re-bakes.
        local resize = not spec.build and function()
            for i, f in ipairs(app.faceOrder) do
                f.size[0] = sizeOf(f)
                if f.ptr ~= nil then
                    f.ptr.LegacySize = f.size[0]
                    -- text outside any PushFont uses the default (first) face's size
                    if i == 1 then imgui.GetStyle().FontSizeBase = f.size[0] end
                end
            end
        end or nil
        app.atlas = o.fontAtlas.new{
            imgui = imgui,
            scale = o.scale,
            label = o.label or o.name,
            resize = resize,
            build = function(fonts)
                if spec.build then return spec.build(fonts, app) end
                local icons = o.icons
                for _, f in ipairs(app.faceOrder) do
                    f.size[0] = sizeOf(f)
                    local path = (f.path and f.path()) or app.fontPath
                    f.ptr = path and fonts:AddFontFromFileTTF(path, f.size[0]) or fonts:AddFontDefault()
                    if f.icons and icons and icons.available and o.imguiF then
                        o.imguiF.loadFontIcons(true, f.size[0], icons.minRange, icons.maxRange, icons.iconFont)
                    end
                end
            end,
        }
    end

    -- --------------------------------------------------------------- registry
    local onTitleBar
    if type(o.titleBar) == 'function' then
        onTitleBar = o.titleBar
    elseif o.titleBar ~= false then
        -- One options table and close callback per window, refreshed each
        -- frame (a table and a closure per open window per frame before).
        local titleOpts = setmetatable({}, {__mode = 'k'})
        onTitleBar = function(name, title)
            local e = app.windows and app.windows:get(name)
            if not e then return end
            local h = e.titlebarHeight and e.titlebarHeight[0]
            local t = titleOpts[e]
            if not t then
                t = {onClose = function() e.open[0] = false end}
                titleOpts[e] = t
            end
            t.title = title
            t.color = app.titlebarFill
            -- the drag zone's height too: one rectangle
            t.scaledHeight = (h and h > 0) and h or nil
            o.style.titleBar(t)
        end
    end
    app.windows = o.window.new{screenRes = app.screenRes, mousePos = app.mousePos, onTitleBar = onTitleBar,
                               log = o.windowLog, owner = o.label or o.name}

    -- ----------------------------------------------------------- OnInitialize
    imgui.OnInitialize(function()
        app.initialized = true   -- from here an idle frame may be skipped
        imgui.GetIO().IniFilename = nil
        -- This is the bake a load-time requestScale() asked for; another on
        -- the first frame would re-apply the theme after mimgui's init floored
        -- it (ScaleAllSizes) and shift every layout.
        app.scaleDirty = false
        -- Scale, then DPI, then bake (the bake reads the factor after the DPI
        -- fold).
        o.scale.recompute(scaleOf(o))
        local okDpi, d = pcall(function() return imgui.GetDpiScale() end)
        o.scale.setDpi(okDpi and d or 1.0)
        if app.atlas then
            app.atlas:seed()
            imgui.GetIO().FontGlobalScale = 1.0
            app.fontPath = o.fontAtlas.firstExisting(app.fontPaths)
            if not app.fontPath then say(app, 'warn', 'no usable font found; menus draw with the default face') end
            -- A rebuild, not an append: mimgui already added its own face as
            -- Fonts[0].
            app.atlas:rebuild()
            if o.icons and not o.icons.available then
                say(app, 'warn', 'icons unavailable - %s',
                    (o.icons.unavailableReason and o.icons.unavailableReason()) or 'unknown reason')
            end
        else
            -- no atlas of ours: scale mimgui's face from what it was baked at
            app.bakedFactor, app.faceMode = faceBake(imgui)
            imgui.GetIO().FontGlobalScale = app:faceScale()
        end
        app:applyStyle()
        if o.onInit then o.onInit(app) end
        -- setDpi sized before the bake and theme: measure again.
        app.windows:buildSizes()
        if o.deferCursor then app:wire() end
    end)

    return app
end

function App:applyStyle()
    if self.o.applyStyle then
        local ok, err = pcall(self.o.applyStyle, self)
        if not ok then say(self, 'error', 'style: %s', tostring(err)) end
    else
        pcall(self.o.style.apply, self.o.accent, self.o.accentDim)
    end
end

--- Re-bake at the current factor. Render thread only (start()'s before-frame
--- hook, on requestScale()).
function App:commitScale()
    local o = self.o
    o.scale.recompute(scaleOf(o))
    if self.atlas then
        self.atlas:rebuild()
    else
        self.imgui.GetIO().FontGlobalScale = self:faceScale()
    end
    self:applyStyle()
    if o.onScale then o.onScale(self) end
    self.windows:buildSizes()
end

--- fonts = false: the FontGlobalScale that shows mimgui's face at the menu
--- size for the current factor (with scale.font's readability floor).
function App:faceScale()
    local px = self.o.scale.font(M.MENU_FONT_PX)
    return px / (M.MENU_FONT_PX * (self.bakedFactor or 1.0))
end

--- fonts = false: the pixel size to pass AddFont* so a face merged into
--- mimgui's own (hud's icons) is baked at that face's size, and scales with it.
function App:facePx(px)
    if self.faceMode == 4 then return px end   -- mode 4's AddFont hook applies the DPI itself
    return px * (self.bakedFactor or 1.0)
end

--- The Interface tab's Apply: commit on the next frame, before it is built.
function App:requestScale() self.scaleDirty = true end

--- The font a face baked (an ImFont*), for PushFont.
function App:font(name)
    local f = self.fonts[name]
    return f and f.ptr or nil
end

--- The pixel size a face draws at now, for PushFont(font, size).
function App:fontSize(name)
    local f = self.fonts[name]
    return f and f.size[0] > 0 and f.size[0] or nil
end

function App:wire()
    if self.wired then return end
    if not self.frame then self.wireOnStart = true; return end   -- start() not yet run
    self.wired = true
    local o = self.o
    o.cursor.setup{guards = o.guards or {spawned = false}, log = o.cursorLog}
    o.cursor.attach(self.frame)
    for _, extra in ipairs(self.extraFrames or {}) do o.cursor.attach(extra) end
    self.windows:attachCursor(o.cursor, o.name)
    self.windows:attachLayers(o.name)
    if o.notification then o.notification.AttachCursor(o.cursor, o.name, o.notificationActive) end
    if o.onWire then o.onWire(self) end
end

--- Another OnFrame of the mod's: the cursor manager folds HideCursor over
--- every subscription, so each one must be attached.
function App:attach(frame)
    if self.wired then
        self.o.cursor.attach(frame)
    else
        self.extraFrames = self.extraFrames or {}
        self.extraFrames[#self.extraFrames + 1] = frame
    end
    return frame
end

--- Size the windows, start the frame and wire it, once, after the windows are
--- added. `hooks` may supply frame hooks (prepare, beforeFrame, afterWindows,
--- afterModals, active) that close over later locals. -> the subscription
-- /perf: why mimgui's updater stayed awake, one row per reason (calls a
-- second, no time); returns 0 for Sleep to pass on.
local perfModule
local awakeKeys = {}
local function awake(reason)
    if perfModule == nil then
        local ok, p = pcall(require, 'akacross.perf')
        perfModule = ok and type(p) == 'table' and type(p.begin) == 'function' and p or false
    end
    if perfModule and perfModule.on then
        local key = awakeKeys[reason]
        if not key then key = 'thread:mimgui/awake: ' .. reason; awakeKeys[reason] = key end
        local t, m = perfModule.begin()
        perfModule.finish(key, t, m, true)
    end
    return 0
end

function App:start(hooks)
    local o, imgui, windows = self.o, self.imgui, self.windows
    for k, v in pairs(hooks or {}) do o[k] = v end
    windows:buildSizes()
    o.scale.onRebuild(function() windows:buildSizes() end)
    local app = self
    self.frame = imgui.OnFrame(
        function()
            return o.alive() and (not o.active or o.active())
                -- a registry older than window 0.8.0 has no needsFrame: frame as before
                and (o.alwaysFrame or not app.initialized or not windows.needsFrame or windows:needsFrame()
                    -- the cursor manager shows the pointer through this frame
                    or (o.cursor and o.cursor.wanted and o.cursor.wanted()))
                and true or false
        end,
        function()
            if app.scaleDirty then
                app.scaleDirty = false
                app:commitScale()
            end
            if o.beforeFrame then o.beforeFrame(app) end
        end,
        function(player)
            -- player.HideCursor / LockPlayer are the cursor manager's.
            app.mousePos.x, app.mousePos.y = getCursorPos()
            if o.prepare and o.prepare(player) == false then return end
            if o.notification then o.notification.RenderNotifications() end
            if o.afterWindows then
                o.afterWindows(windows:render())
            else
                windows:render()
            end
            if o.notification then o.notification.RenderModalNotifications() end
            if o.afterModals then o.afterModals() end
        end)
    --[[
        mimgui HOLD: while every visible window is a passive overlay with a
        refresh and nothing wants the cursor, no frame is rendered between
        refreshes and the overlay host repaints the last one; a refused hold
        forces a real frame.

        With our pointer (an open menu): hold at its idle rate only once no
        input arrived for IDLE_AFTER seconds (cursor.lastInput; without it,
        never). With somebody else's (chat, a dialog): hold unless it is over
        one of our windows. A pointer appearing or leaving gets one fresh
        frame.
    ]]
    local lastWanted = false
    local IDLE_AFTER = 0.5
    local function pointerAt()
        if type(getCursorPos) ~= 'function' then return nil end
        local ok, x, y = pcall(getCursorPos)
        if ok and type(x) == 'number' and type(y) == 'number' then return x, y end
    end
    self.frame.CanHold = function()
        if app.forceFrame then app.forceFrame = false; return false end
        if o.alwaysFrame or not windows.canHold then return false end
        local c = o.cursor
        if c and c.wanted then
            local wanted = c.wanted() and true or false
            if wanted ~= lastWanted then lastWanted = wanted; return false end
            if wanted then
                if not c.ownWanted then return false end
                if c.ownWanted() then
                    -- a layout edit raises every mod's pointer; only the one under it is busy
                    if not (windows.editAway and windows:editAway())
                       and (not c.lastInput or os.clock() - c.lastInput() < IDLE_AFTER) then
                        return false
                    end
                else
                    if not windows.pointerOver then return false end
                    local x, y = pointerAt()
                    if not x or windows:pointerOver(x, y, 16) then return false end
                end
            end
        end
        return windows:canHold() and true or false
    end
    self.frame.OnHold = function()
        if not windows:hold() then app.forceFrame = true end
    end
    -- mimgui IDLE: nothing open, pending or asking for the pointer, so the
    -- tick's cursor update, Condition and hold would repeat the last answer.
    -- A forced frame or a scale commit waits for the next real frame.
    self.frame.Idle = function()
        if o.alwaysFrame or not app.initialized then return false end
        local c = o.cursor
        if c and not (c.quiet and c.quiet()) then return false end
        local idle = windows.idle ~= nil and windows:idle()
        -- Sleep is asked next in the same tick and would only find the same
        app.idleTick = idle and rawget(imgui, 'tick') or nil
        return idle
    end
    --[[
        mimgui SLEEP: with no pointer wanted, or somebody else's away from our
        windows (chat, a dialog), the updater need not run every frame.
        Nothing to show: look again in IDLE_MS. Overlays held: sleep until
        the first refresh is due (at most SLEEP_MS), the host painting the
        stuck frame meanwhile. A window opening, its conditions changing or
        the pointer reaching a window is seen on the next wake.
    ]]
    self.frame.Sleep = function()
        if o.alwaysFrame then return awake('frame') end
        -- whether wait(ms) counts on in the pause menu is unproven: every frame there
        if type(isPauseMenuActive) == 'function' and isPauseMenuActive() then return awake('pause') end
        if app.idleTick ~= nil and app.idleTick == rawget(imgui, 'tick') then return M.IDLE_MS end
        local c = o.cursor
        if c and c.wanted and c.wanted() then
            if not c.ownWanted or c.ownWanted() then return awake('own pointer') end
            local x, y = pointerAt()
            if not (x and windows.pointerOver) or windows:pointerOver(x, y, 16) then
                return awake('foreign pointer')
            end
        end
        if not (windows.needsFrame and windows.sleepFor) then return awake('old registry') end
        if not windows:needsFrame() then return M.IDLE_MS end
        -- a refused hold or a scale commit is owed a real frame
        if app.forceFrame or app.scaleDirty then return awake('frame') end
        local ms, why = windows:sleepFor(nil, M.SLEEP_MS)
        if ms > 0 then return ms end
        return awake(why or 'no hold')
    end
    self.frame.OnSleep = function() return windows.stick ~= nil and windows:stick() end
    self.frame.OnStop = function() if windows.release then windows:release() end end
    if not o.deferCursor or self.wireOnStart then self:wire() end
    return self.frame
end

return M
