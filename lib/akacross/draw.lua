--[[
    akacross.draw - the screen-drawing surface. mimgui draws everything: the
    ImDrawList backend (akacross.draw_imgui: antialiasing, rounding, one
    batched draw list) is loaded here and is the only one. A consumer draws
    through CONTRACT below. Without mimgui nothing is drawn and the error is
    logged once.

    text() takes an optional align (0 left, 0.5 centred, 1 right of x). In a
    central pass the host aligns it with its own measurement; locally x moves
    by the measured width. Not in the contract: flag/tag parsing (render.flags,
    the {RRGGBB} grammar); they stay in akacross.render.

    The backend appends inside imgui's own frame, so the consumer hands over
    its pass once (attach); present() is kept for consumers that still call it
    from onD3DPresent. `visible` is a predicate that mimgui polls from a worker
    thread: derive it once per present and let the predicate read the result.

    Capabilities: a backend declares `caps` and a consumer asks can('rounding')
    before offering a control.

    Colour is always ARGB (0xAARRGGBB); the backend swizzles to ImU32 inside.
    Handles belong to the backend that made them: a holder compares
    generation() and reacquires when it changed.
]]

local M = { _VERSION = '0.7.0' }

-- ---------------------------------------------------------------------------
-- Test seams
-- ---------------------------------------------------------------------------
-- There are no natives to bind: mimgui is the only renderer. Kept so callers
-- of the old seams keep working.
function M.rebind() return M end
function M.setup() return M end

-- ---------------------------------------------------------------------------
-- The contract
-- ---------------------------------------------------------------------------
--[[
    Every function a backend provides; register() names what is missing.

      box(x, y, w, h, argb, rounding)
      boxBorder(x, y, w, h, argb, borderSize, borderArgb, rounding)
      texture(tex, x, y, w, h, angle, argb)
      line(x1, y1, x2, y2, thickness, argb)
      circle(x, y, radius, segments, argb)       filled

      loadTexture(path)  -> tex or nil        releaseTexture(tex)
      acquireFont(name, size, flags) -> font or nil
      swapFont(old, name, size, flags) -> the handle to hold from now on
      releaseFont(font)

      measure(font, text) -> pixel width      height(font) -> line height
      text(font, str, x, y, argb) -> drew?

      attach(drawPass, visible)               detach()
      present()

    A rect with zero width or height draws nothing (an empty bar's fill).
    measure and text take the raw string with its {RRGGBB} tags, so a width
    always matches what is drawn.
]]
M.CONTRACT = {
    'box', 'boxBorder', 'texture', 'line', 'circle',
    'loadTexture', 'releaseTexture',
    'acquireFont', 'swapFont', 'releaseFont',
    'measure', 'height', 'text',
    'attach', 'detach', 'present',
}

-- ---------------------------------------------------------------------------
-- No renderer
-- ---------------------------------------------------------------------------
-- Stands in while mimgui is unavailable: nothing is drawn, nothing raises.
local function none() end
local noneBackend = {caps = {}}
for _, key in ipairs(M.CONTRACT) do noneBackend[key] = none end
function noneBackend.measure() return 0 end
function noneBackend.height() return 0 end
function noneBackend.text() return false end
function noneBackend.textureUV() return false end

-- ---------------------------------------------------------------------------
-- The registry
-- ---------------------------------------------------------------------------
local backends = {}
local activeName = 'none'
local active = noneBackend
local generation = 0
-- The consumer's pass is kept here, so a backend switch hands it over without
-- a re-attach.
local attachedPass, attachedVisible = nil, nil
local central, recording, itemLayer = nil, nil, 0
-- attach{refresh}: how often a central pass is recorded (Hz, or a function
-- returning Hz or nil for every frame). In between, the host keeps the last
-- commands. lastRecord is os.clock() of the last accepted recording;
-- forceRecord asks for the next frame after a keep the host refused.
local refreshOf, lastRecord, recordedOnce, forceRecord = nil, 0, false, false
-- streamStuck: the host paints the last commands until released (SLEEP), so a
-- pass that is not due needs no keep.
local streamStuck = false
local texturePaths = {}

-- Opt-in per producer: backends keep measurement and resources; only the final
-- primitives go to the central owner.
function M.central(name, priority)
    central = require('akacross.overlay_client').new(name, priority)
end

--- Whether passes go to the overlay host now (it holds its own fonts and textures).
function M.centralReady()
    return central ~= nil and central:ready() == true
end

function M.layer(priority)
    assert(type(priority) == 'number' and priority == priority and math.abs(priority) < math.huge)
    itemLayer = priority
end

-- A pass records into command tables reused from pass to pass: two lists, and
-- never the one the client still compares against (client:last()). A client
-- without last() may keep what it is sent, so it gets new tables every pass.
-- `handle` is what a replay draws with when args[1] went to the host as a
-- texture path or font description.
local lists, pools = {{}, {}}, {{}, {}}
local pool, count = nil, 0

-- slot(op, n, handle) -> args, command: the next command, its args cut to n.
local function slot(op, n, handle)
    count = count + 1
    local c = pool and pool[count]
    if not c then
        c = {op = op, args = {}, layer = 0, handle = false}
        if pool then pool[count] = c end
    end
    c.op, c.layer, c.handle = op, itemLayer, handle or false
    local a = c.args
    for k = #a, n + 1, -1 do a[k] = nil end
    recording[count] = c
    return a, c
end

-- The frame goes to the host through client:send(): commands equal to the
-- last accepted ones become a keep(), anything else a submit (see
-- akacross.overlay_client). A client without send() submits.
local function refreshHz()
    local r = refreshOf
    if type(r) == 'function' then
        local ok, value = pcall(r)
        r = ok and value or nil
    end
    r = tonumber(r)
    return r and r > 0 and r or nil
end

-- Whether a central pass has to be recorded at `now` rather than kept.
local function recordDue(now)
    if forceRecord or not recordedOnce then return true end
    local hz = refreshHz()
    return not hz or now - lastRecord >= 1 / hz or now < lastRecord
end

local function dispatchPass()
    if not central or not central:ready() then return attachedPass() end
    local now = os.clock()
    -- Not due: the host paints the last commands again.
    if not recordDue(now) and (streamStuck or central:keep(true)) then return end
    local commands
    if central.last then
        local i = central:last() == lists[1] and 2 or 1
        commands, pool = lists[i], pools[i]
    else
        commands, pool = {}, nil
    end
    recording, count, itemLayer = commands, 0, 0
    local ok, err = pcall(attachedPass)
    recording = nil
    for k = #commands, count + 1, -1 do commands[k] = nil end
    if not ok then error(err, 0) end
    local accepted
    if central.send then accepted = central:send(activeName, commands)
    else accepted = central:submit(activeName, commands) end
    lastRecord, recordedOnce, forceRecord = now, accepted and true or false, false
    if not accepted then
        -- On a host failure replay the computed pass locally; calling the
        -- producer twice would apply dragging and game logic twice.
        for i = 1, #commands do
            local c = commands[i]
            if c.handle then active[c.op](c.handle, unpack(c.args, 2))
            else active[c.op](unpack(c.args)) end
        end
    end
end

-- The imgui backend's frame need not be built while the pass is not due:
-- mimgui HOLD skips NewFrame/Render when every rendering subscription of the
-- script can hold, and OnHold keeps the central commands. A refused keep
-- records next frame.
-- holdChecked: canHold found the host this tick, so onHold need not look again.
local holdChecked = false
local function canHold()
    holdChecked = central ~= nil and refreshOf ~= nil and central:ready()
    return holdChecked and not recordDue(os.clock())
end
local function onHold()
    local checked = holdChecked
    holdChecked = false
    if streamStuck then return end
    if not (central and central:keep(checked)) then forceRecord = true end
end

-- mimgui SLEEP for the pass: between recordings the updater may wait until
-- the next one is due (at most SLEEP_MS), the host painting the stuck stream
-- meanwhile. Not in the pause menu (wait(ms) there is unproven).
M.SLEEP_MS = 16
local function sleepMs()
    if not (central and refreshOf) or forceRecord or not recordedOnce then return 0 end
    if type(isPauseMenuActive) == 'function' and isPauseMenuActive() then return 0 end
    local hz = refreshHz()
    if not hz then return 0 end
    local left = 1 / hz - (os.clock() - lastRecord)
    if left < 0.001 then return 0 end
    return math.min(math.floor(left * 1000), M.SLEEP_MS)
end
local function onSleep()
    streamStuck = central ~= nil and central.stickStream ~= nil and central:stickStream()
    return streamStuck
end
-- Nothing to draw, or the pass is let go: a stuck stream must not stay.
local function releaseStream()
    if not streamStuck then return end
    streamStuck = false
    if central and central.releaseStream then central:releaseStream() end
end

local function attachActive()
    active.attach(dispatchPass, attachedVisible)
    if active.hold then active.hold(canHold, onHold) end
    if active.sleep then active.sleep(sleepMs, onSleep, releaseStream) end
end

-- register(name, impl) -> true, or nil and a message naming what is missing
-- (a forgotten function would otherwise be a nil call inside a draw pass).
function M.register(name, impl)
    if type(name) ~= 'string' or name == '' then
        return nil, 'draw.register: a backend needs a name'
    end
    if type(impl) ~= 'table' then
        return nil, ('draw.register: %s is not a table'):format(name)
    end
    local missing = {}
    for i = 1, #M.CONTRACT do
        local key = M.CONTRACT[i]
        if type(impl[key]) ~= 'function' then missing[#missing + 1] = key end
    end
    if #missing > 0 then
        return nil, ('draw.register: backend %q is missing %s')
            :format(name, table.concat(missing, ', '))
    end
    backends[name] = impl
    -- The mimgui backend is the renderer as soon as it exists.
    if name == 'imgui' and active == noneBackend then
        activeName, active = name, impl
        if attachedPass then attachActive() end
    end
    return true
end

--- Every registered backend name, sorted.
function M.list()
    local names = {}
    for name in pairs(backends) do names[#names + 1] = name end
    table.sort(names)
    return names
end

function M.available(name) return backends[name] ~= nil end

--- The active backend's name.
function M.backend() return activeName end

-- can('rounding') -> whether the active backend can do it. Unknown names and
-- missing `caps` are false.
function M.can(what)
    local caps = active.caps
    if type(caps) ~= 'table' then return false end
    return caps[what] and true or false
end

-- Counts backend switches (and invalidations): a holder of font or texture
-- handles reacquires when it no longer matches.
function M.generation() return generation end

-- invalidate() -> the new generation. For a backend whose handed-out handles
-- changed meaning (the imgui atlas rebuilt: cached widths are wrong).
function M.invalidate()
    generation = generation + 1
    return generation
end

-- use(name) -> ok, changed. `ok` false: no such backend and nothing changed.
function M.use(name)
    local impl = backends[name]
    if not impl then return false, false end
    if impl == active then return true, false end

    -- The old backend lets go of the pass before the new one takes it.
    if attachedPass then active.detach(); releaseStream() end
    activeName, active = name, impl
    generation = generation + 1
    if attachedPass then attachActive() end
    forceRecord = true
    return true, true
end

-- ---------------------------------------------------------------------------
-- The frame
-- ---------------------------------------------------------------------------
--[[
    attach(drawPass, visible[, {refresh = hz}]) -> true, or false if there is
    nothing to attach.

    `drawPass` runs once per frame the HUD is shown, when the backend decides.
    `visible` is an optional predicate (polled from mimgui's worker thread).
    refresh (a number, or a function returning one or nil) applies to a
    central pass: recorded at most that often, the host repainting the last
    commands in between. The pass must be a pure picture of state kept
    elsewhere; return nil while something needs every frame (dragging).
]]
function M.attach(drawPass, visible, opts)
    if type(drawPass) ~= 'function' then return false end
    if attachedPass then active.detach(); releaseStream() end
    attachedPass, attachedVisible = drawPass, visible
    refreshOf = type(opts) == 'table' and opts.refresh or nil
    forceRecord = true
    attachActive()
    return true
end

--- Stop drawing. The backend tears down whatever it registered.
function M.detach()
    if not attachedPass then return false end
    active.detach()
    releaseStream()
    attachedPass, attachedVisible = nil, nil
    return true
end

--- One present, offered to the backend: call from onD3DPresent on every
--- present, whichever backend is active.
function M.present()
    return active.present()
end

-- Lines describing what is drawing and what it can do, plus the active
-- backend's own `report`.
function M.report()
    local lines = {
        ('renderer: %s   (available: %s)')
            :format(activeName, table.concat(M.list(), ', ')),
        ('generation: %d   rounding: %s   pass: %s')
            :format(generation, tostring(M.can('rounding')),
                    attachedPass and 'attached' or 'NONE'),
    }
    if type(active.report) == 'function' then
        local ok, extra = pcall(active.report)
        if ok and type(extra) == 'table' then
            for i = 1, #extra do lines[#lines + 1] = extra[i] end
        end
    end
    return lines
end

-- ---------------------------------------------------------------------------
-- The surface
-- ---------------------------------------------------------------------------
-- One forwarder per function, not the backend's functions copied onto M: a
-- caller that hoisted `local box = draw.box` keeps following switches, and the
-- export audit (test/exports.lua) reads assignments statically.
function M.box(x, y, w, h, color, rounding)
    if recording then
        local a = slot('box', 6)
        a[1], a[2], a[3], a[4], a[5], a[6] = x, y, w, h, color or -1, rounding or 0
        return true
    end
    return active.box(x, y, w, h, color, rounding)
end

function M.boxBorder(x, y, w, h, color, bsize, bcolor, rounding)
    if recording then
        local a = slot('boxBorder', 8)
        a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8] =
            x, y, w, h, color or -1, bsize or 0, bcolor or -1, rounding or 0
        return true
    end
    return active.boxBorder(x, y, w, h, color, bsize, bcolor, rounding)
end

function M.texture(tex, x, y, w, h, angle, color)
    if recording then
        if tex == nil then return end
        local path = texturePaths[tex]
        assert(path, 'central overlay texture must be loaded through akacross.draw')
        local a = slot('texture', 7, tex)
        a[1], a[2], a[3], a[4], a[5], a[6], a[7] = path, x, y, w, h, angle or 0, color or -1
        return true
    end
    return active.texture(tex, x, y, w, h, angle, color)
end

function M.line(x1, y1, x2, y2, thickness, color)
    if recording then
        local a = slot('line', 6)
        a[1], a[2], a[3], a[4], a[5], a[6] = x1, y1, x2, y2, thickness or 1, color or -1
        return true
    end
    return active.line(x1, y1, x2, y2, thickness, color)
end

-- circle(x, y, radius, segments, color): filled; segments 0 lets imgui choose.
function M.circle(x, y, radius, segments, color)
    if recording then
        local a = slot('circle', 5)
        a[1], a[2], a[3], a[4], a[5] = x, y, radius, segments or 0, color or -1
        return true
    end
    return active.circle(x, y, radius, segments, color)
end

-- textureUV(tex, x, y, w, h, angle, color, u0, v0, u1, v1) -> drew? One cell of
-- an atlas. Ask draw.can('atlas') first.
function M.textureUV(tex, x, y, w, h, angle, color, u0, v0, u1, v1)
    if recording then
        if not M.can('atlas') or tex == nil then return false end
        local path = texturePaths[tex]
        assert(path, 'central overlay texture must be loaded through akacross.draw')
        local a = slot('textureUV', 11, tex)
        a[1], a[2], a[3], a[4], a[5], a[6], a[7] = path, x, y, w, h, angle or 0, color or -1
        a[8], a[9], a[10], a[11] = u0 or 0, v0 or 0, u1 or 1, v1 or 1
        return true
    end
    if not active.textureUV then return false end
    return active.textureUV(tex, x, y, w, h, angle, color, u0, v0, u1, v1)
end

function M.loadTexture(path)
    local tex = active.loadTexture(path)
    if tex ~= nil then texturePaths[tex] = path end
    return tex
end

function M.releaseTexture(tex)
    if tex ~= nil then texturePaths[tex] = nil end
    return active.releaseTexture(tex)
end

function M.acquireFont(name, size, flags)
    return active.acquireFont(name, size, flags)
end

function M.swapFont(old, name, size, flags)
    return active.swapFont(old, name, size, flags)
end

function M.releaseFont(font)
    return active.releaseFont(font)
end

function M.measure(font, text)
    return active.measure(font, text)
end

-- describeFont(font[, into]) -> {name, size, flags}: what a font handle was
-- acquired as, for a command sent to the overlay host.
function M.describeFont(font, into)
    return active.describeFont and active.describeFont(font, into) or nil
end

function M.height(font)
    return active.height(font)
end

--- Fonts the backend has yet to bake (imgui: before its next built frame).
function M.pending()
    return active.pending ~= nil and active.pending() == true
end

function M.text(font, str, x, y, color, align)
    if align ~= nil and (type(align) ~= 'number' or align ~= align or align < 0 or align > 1) then align = nil end
    if recording then
        if font == nil or type(str) ~= 'string' or str == '' then return false end
        local a, c = slot('text', 5, font)
        c.align = align
        -- described into the command's own table, kept with it
        local spec = active.describeFont and active.describeFont(font, c.spec)
        assert(spec, 'central overlay font has no description')
        c.spec = spec
        a[1], a[2], a[3], a[4], a[5] = spec, str, x, y, color or -1
        return true
    end
    if align and align > 0 then x = x - (active.measure(font, str) or 0) * align end
    return active.text(font, str, x, y, color)
end

-- ---------------------------------------------------------------------------
-- The renderer
-- ---------------------------------------------------------------------------
-- draw_imgui registers itself here (register() selects it), so it must find
-- this module; one that is loading already (it loaded this) is not required.
package.loaded['akacross.draw'] = M
if package.loaded['akacross.draw_imgui'] == nil then
    local ok, err = pcall(require, 'akacross.draw_imgui')
    if not (ok and backends.imgui) then
        local msg = '[akacross.draw] mimgui is unavailable, so nothing is drawn: ' .. tostring(err)
        local okLog, logM = pcall(require, 'akacross.log')
        if okLog and type(logM) == 'table' and logM.scope then logM.scope('draw').error('%s', msg)
        else print(msg) end
    end
end

return M
