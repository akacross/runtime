-- Loaded once by MoonLoader import(), not by require(). Each producer imports
-- this same script, whose EXPORTS functions execute in the owning Lua state.
script_name('akacross.overlay_host')
script_version('0.7.0')
script_properties('work-in-pause')

-- /perf (akacross.perf): first, so it sees this script's waits and handlers. Inert until /perf.
do local ok, perf = pcall(require, 'akacross.perf'); if ok then perf.setup{env = getfenv(1)} end end
local _VERSION = '0.10.4'
local imgui = require('akacross.mimgui')
local bit = require('bit')
local ffi = require('ffi')
local im = require('akacross.draw_imgui')
local queue = require('akacross.overlay_queue').new()
local windows = require('akacross.overlay_windows').new()
local toasts = require('akacross.overlay_toasts').new()
-- One number space and one override table for text and windows, so
-- /overlaylayer and the saved config reach both.
windows.priorities = queue.priorities
local painter = require('akacross.overlay_painter').new(im, imgui)
local memory = require('memory')
local stopped, prepared = false, {}
-- stream ("<owner>:<name>") -> {tag -> width drawn}, from the last prepare
local measuredWidths = {}
local configPath = getWorkingDirectory() .. '\\config\\akacross\\overlay_layers.json'
-- This script's own logger (a separate Lua state), or print without the module.
local hostLog do
    local ok, logM = pcall(require, 'akacross.log')
    hostLog = (ok and type(logM) == 'table' and logM.setup) and logM.setup{name = 'overlay_host'} or nil
end
local function log(err)
    -- every call is a failure path (a caught error), whatever its words say
    if hostLog then hostLog.error('%s', tostring(err)) else print('[overlays] ' .. tostring(err)) end
end
-- live(id, path): whether that script still runs. script.get makes a new
-- object a call and this is asked per stream and frame, so a confirmed script
-- is trusted for LIVE_FOR seconds; onScriptTerminate forgets it at once.
local LIVE_FOR = 1
local livePath, liveUntil = {}, {}
local function live(id, path)
    local now = os.clock()
    if livePath[id] == path and now < liveUntil[id] then return true end
    local s = script.get(id)
    if s ~= nil and s.path == path then
        livePath[id], liveUntil[id] = path, now + LIVE_FOR
        return true
    end
    livePath[id] = nil
    return false
end

-- Defined above every caller, being a local.
local function currentFrame() return memory.getuint32(0xB7CB4C) end

EXPORTS = {}
-- A packet is JSON from an older client, else overlay_queue's flat format,
-- which the queue parses itself.
local function packet(data)
    local first = type(data) == 'string' and data:byte(1)
    if first == 91 or first == 123 or type(data) ~= 'string' then return decodeJson(data) end
    return data
end

-- submit(..., data[, seq]): `seq` numbers the packet so the next one can be
-- sent as a patch of it (an older client sends none).
function EXPORTS.submit(id, path, name, frame, priority, backend, data, seq)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(packet, data)
    if ok then ok, result = pcall(queue.submit, queue, id, path, name, frame, priority, backend, result, seq) end
    if not ok then log(result) end
    return ok and result == true
end

--- patch(id, path, name, frame, priority, backend, base, seq, data) -> true
--- when packet `base` is still the stream's last: `data` holds only the
--- changed commands, the rest is kept. False: submit.
function EXPORTS.patch(id, path, name, frame, priority, backend, base, seq, data)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(packet, data)
    if ok then ok, result = pcall(queue.patch, queue, id, path, name, frame, priority, backend, base, seq, result) end
    if not ok then log(result) end
    return ok and result == true
end

--- keep(id, path, name, frame) -> true when the stream's last packet stands for
--- `frame` too (a producer whose commands did not change sends this instead
--- of a submit). False: submit in full.
function EXPORTS.keep(id, path, name, frame)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(queue.keep, queue, id, path, name, frame)
    if not ok then log(result) end
    return ok and result == true
end

--- stickStream(id, path, name) -> true when the stream's last packet stands
--- until releaseStream(), newer packets replacing it (mimgui SLEEP: kept once,
--- not per frame). False: keep() per frame as before.
function EXPORTS.stickStream(id, path, name)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(queue.stick, queue, id, path, name)
    if not ok then log(result) end
    return ok and result == true
end

--- releaseStream(id, path, name): nothing to draw; the stream goes now.
function EXPORTS.releaseStream(id, path, name)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(queue.release, queue, id, path, name)
    if not ok then log(result) end
    return ok and result == true
end

-- The window protocol (see akacross.overlay_windows): say where you are and
-- what layer you claim, then ask what is on top of you. Numbers and strings
-- only, which is what crosses Lua states; visible = 0 retires a window at once.
function EXPORTS.declare(id, path, stream, frame, layer, x, y, w, h, visible)
    if stopped or not live(id, path) then return false end
    local ok, err = pcall(function()
        local rect = visible ~= 0 and {x = x, y = y, w = w, h = h} or nil
        return windows:declare(id, path, stream, frame, layer, rect, visible ~= 0)
    end)
    if not ok then log(err) end
    return ok and true or false
end

--- The stream covering this window, or '' when it is clear to draw (only the
--- topmost is named).
function EXPORTS.occluder(id, stream, frame)
    if stopped then return '' end
    local ok, result = pcall(function()
        local hit = windows:occluders(id, stream, frame, live)
        return hit[1] and hit[1].stream or ''
    end)
    if not ok then log(result); return '' end
    return result
end

--[[
    Window compositing: a producer hands over its finished ImGui frame
    (mimgui.DeferPresent) and this script draws every producer's in layer
    order after its own present - cross-mod z-order, which load order would
    otherwise decide. This script always presents last (import() runs from
    main()). A script's frame carries the highest layer its visible windows
    claim, and sorting by (layer, seq) puts the last-grabbed menu forward
    among equals. The pointer is valid only until the producer's next
    NewFrame: use now, never keep.

    `seqOf` (the raise order) is owned here, from one counter: per-script
    counters all start at zero and would collapse into script id.
]]
local seqOf, nextSeq = {}, 0
-- Each script's last presented frame: id -> {path, layer, ptr, at, sticky},
-- painted while `at` (the game frame it was presented or held in) is this
-- frame or the one before: onD3DPresent order is not fixed, and a producer
-- rendering at its refresh rate may present after this paint. A sticky frame
-- (stick) is painted until the next present or release.
local lastFrame = {}
local FRAME_MOD = 4294967296
local function current(f) return f.at and ((currentFrame() - f.at) % FRAME_MOD) <= 1 end
-- The layer each script's frame was last painted at (kept apart from `frames`,
-- which every paint empties; hit tests run between paints).
local paintedLayer = {}
local function seqOfOwner(o) return seqOf[o] or 0 end
local function layerOfOwner(o) return paintedLayer[o] end

function EXPORTS.present(id, path, layer, ptr, imguiVersion)
    if stopped or not live(id, path) then return false end
    -- Draw-data layouts differ across ImGui versions: refuse the pointer so
    -- the producer draws locally.
    if (imguiVersion or '1.72') ~= (imgui._IMGUI_VERSION or '1.72')
       or type(imgui.RenderForeign) ~= 'function' then return false end
    local at = currentFrame()
    -- The entry is reused (a table per present per script was garbage every
    -- frame); a present replaces a sticky frame, as a new entry did.
    local entry = lastFrame[id]
    if entry then
        entry.path, entry.layer, entry.ptr, entry.at, entry.sticky = path, layer, ptr, at, nil
    else
        lastFrame[id] = {path = path, layer = layer, ptr = ptr, at = at}
    end
    paintedLayer[id] = layer
    -- painted, so its windows are still where it declared them
    windows:touch(id, at)
    return true
end

--- A present renews the script's declarations: a client declares a window
--- only when something about it changed (asked through client:supports).
function EXPORTS.presentRenews() return true end

-- akacross.host_protocol: the current and oldest protocol this host answers
function EXPORTS.protocol() return 1, 1 end

-- hold(id, path) -> true when this script's last frame is painted again this
-- frame (mimgui HOLD: the producer built no frame, so its draw data is still
-- valid). False: nothing to hold; the producer renders next frame.
function EXPORTS.hold(id, path)
    if stopped or not live(id, path) then return false end
    local entry = lastFrame[id]
    if not entry or entry.path ~= path then return false end
    entry.at = currentFrame()
    paintedLayer[id] = entry.layer
    -- still on screen, so still there for clicks and cover (overlay_windows)
    windows:touch(id, entry.at)
    return true
end

-- stick(id, path) -> true when this script's last frame is painted on every
-- frame from now until it presents again or releases: a producer that sleeps
-- between redraws (mimgui SLEEP) holds once, not on every frame.
function EXPORTS.stick(id, path)
    if not EXPORTS.hold(id, path) then return false end
    lastFrame[id].sticky = true
    return true
end

-- release(id, path): this script has nothing to show; stop painting its last
-- frame now (a sticky one would stay).
function EXPORTS.release(id, path)
    if stopped or not live(id, path) then return false end
    local entry = lastFrame[id]
    if entry and entry.path == path then lastFrame[id] = nil end
    return true
end

-- Did this script's window get clicked? Overlapping menus all see the click in
-- their own contexts; only this script knows the stacking, so it answers true
-- for the window on top at that point. The winner raises itself.
-- The protected bodies are plain functions given their arguments (a closure
-- per call was garbage on every frame a pointer was up).
local function focusAtBody(id, stream, x, y)
    local owner, won = windows:pointOwner(currentFrame(), live, x, y,
                                          seqOfOwner, layerOfOwner)
    if owner ~= id or won ~= stream then return 0 end
    nextSeq = nextSeq + 1
    seqOf[id] = nextSeq
    return nextSeq
end
function EXPORTS.focusAt(id, path, stream, x, y)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(focusAtBody, id, stream, x, y)
    if not ok then log(result); return 0 end
    return result or 0
end

--- Raise without arbitration (a window opened or focused by code).
function EXPORTS.raise(id, path, stream)
    if stopped or not live(id, path) then return 0 end
    nextSeq = nextSeq + 1
    seqOf[id] = nextSeq
    return nextSeq
end

-- Is another script's window on top at this point? What akacross.mimgui.gate
-- asks before letting mouse input into a context, answered with the
-- compositor's own ranking.
local function coveredAtBody(id, x, y)
    local owner = windows:pointOwner(currentFrame(), live, x, y,
                                     seqOfOwner, layerOfOwner)
    return owner ~= nil and owner ~= id
end
function EXPORTS.coveredAt(id, path, x, y)
    if stopped or not live(id, path) then return false end
    local ok, result = pcall(coveredAtBody, id, x, y)
    if not ok then log(result); return false end
    return result
end

-- One toast stack for every mod: each reports its toasts' heights per frame and
-- gets back their offsets from the corner (akacross.overlay_toasts).
local function toastsBody(id, path, corner, report)
    return toasts:report(id, path, currentFrame(), corner, report, live)
end
function EXPORTS.toasts(id, path, corner, report)
    if stopped or not live(id, path) then return nil end
    local ok, result = pcall(toastsBody, id, path, corner, report)
    if not ok then log(result); return nil end
    return result
end

-- What a producer's tagged text measured when this host drew it with ImGui, as
-- "tag:width,...", for drag boxes and edge clamps (overlay_painter). One frame
-- behind.
function EXPORTS.widths(id, path, stream)
    if stopped or not live(id, path) then return '' end
    local w = measuredWidths[id .. ':' .. tostring(stream)]
    if not w then return '' end
    local out = {}
    for tag, width in pairs(w) do out[#out + 1] = ('%s:%.1f'):format(tag, width) end
    return table.concat(out, ',')
end

--[[
    The composite: every producer's last frame in layer order, drawn as ONE
    ImDrawData holding all their lists in paint order (1.72 draw lists are
    self-contained; one RenderForeign each cost a state capture, buffer
    upload and setup per producer). 1.92.8 and 1.93.1 lists are too: their
    CmdLists is an ImVector, and each frame's Textures (its atlas pages, which
    the backend creates or updates before drawing) go into one merged list.
    Frames that disagree on the display draw one by one.
]]
local V172 = (imgui._IMGUI_VERSION or '1.72') == '1.72'
local MERGE = pcall(ffi.typeof, 'ImDrawData') and (V172 or pcall(ffi.typeof, 'ImVector_ImTextureDataPtr'))
local HAS_COUNT = MERGE and (V172 or ffi.offsetof('ImDrawData', 'CmdListsCount') ~= nil)
local mergedBox = MERGE and ffi.new('ImDrawData[1]') or nil   -- RenderForeign takes a pointer
local merged = mergedBox and mergedBox[0] or nil
local mergedLists, mergedCap = nil, 0
local texBox = (MERGE and not V172) and ffi.new('ImVector_ImTextureDataPtr[1]') or nil
local texArr, texCap = nil, 0
-- the lists of a frame, either layout
local function listCount(d) if V172 then return d.CmdListsCount end return d.CmdLists.Size end
local function listsOf(d) if V172 then return d.CmdLists end return d.CmdLists.Data end
local order, orderN = {}, 0

--[[
    The native core (akacross.core, lib/akacross/core.dll) checks and merges
    the frames, and with /overlayframe on it copies them and draws them at the
    end of GTA's next frame instead of at Present: under every Present hook
    (SA-MP's dialogs, URP's ESC menu, open.mp's browser) and in screenshots,
    one frame late. Without the DLL (moondev, the host tests) the Lua merge
    below does the same at Present. 1.72 frames go through AkMerge and
    AkFrame_Submit, 1.92.8 and 1.93.1 frames through AkMerge192 and
    AkFrame_Submit192.
]]
local coreLib = nil   -- false: not available
local function nativeCore()
    if coreLib == nil then
        local ok, coreM = pcall(require, 'akacross.core')
        local lib = ok and coreM.load() or nil
        coreLib = (lib and MERGE) and lib or false
    end
    return coreLib or nil
end
local frameWanted, frameInstalled = false, false
local frameQueued = false   -- the last composite went to the frame layer
local framePath = getWorkingDirectory() .. '\\config\\akacross\\overlay_frame.txt'
local function frameReady()
    if not frameWanted then return false end
    if frameInstalled then return true end
    local lib = nativeCore()
    if not lib then frameWanted = false; log('frame layer: lib/akacross/core.dll is not loaded'); return false end
    local t = type(imgui.ForeignTarget) == 'function' and imgui.ForeignTarget() or nil
    if not t then return false end
    local function p(a) return ffi.cast('void*', a) end
    local r
    if V172 then
        r = lib.AkFrame_Install(0, p(t.render), p(t.getctx), p(t.setctx), p(t.d3dctx), p(t.hostctx))
    else
        local ok, install = pcall(function() return lib.AkFrame_Install192 end)
        if not ok or not install then
            frameWanted = false
            log('frame layer: lib/akacross/core.dll is too old for ImGui ' .. tostring(imgui._IMGUI_VERSION))
            return false
        end
        r = install(0, p(t.render), p(t.getctx), p(t.setctx), p(t.hostctx))
    end
    if r ~= 0 then frameWanted = false; log('frame layer: could not hook the end of the frame (' .. tonumber(r) .. ')'); return false end
    frameInstalled = true
    return true
end
local function frameClear() if frameInstalled then coreLib.AkFrame_Clear() end end
local function frameOff()
    if frameInstalled then coreLib.AkFrame_Uninstall() end
    frameInstalled = false
end

-- A frame's pointer as cdata, cast once per pointer value and kept on its
-- entry: producers present the same ImDrawData every frame, and a cast with a
-- string ctype parsed the type and boxed a new pointer per call.
local VOIDP, DRAWDATAP = ffi.typeof('void*'), nil
local function voidOf(f)
    if f.voidFor ~= f.ptr then f.void, f.voidFor = ffi.cast(VOIDP, f.ptr), f.ptr end
    return f.void
end
local function dataOf(f)
    if f.dataFor ~= f.ptr then
        DRAWDATAP = DRAWDATAP or ffi.typeof('ImDrawData*')
        f.data, f.dataFor = ffi.cast(DRAWDATAP, f.ptr), f.ptr
    end
    return f.data
end

local function byPaint(a, b)
    local fa, fb = lastFrame[a], lastFrame[b]
    if fa.layer ~= fb.layer then return fa.layer < fb.layer end
    local sa, sb = seqOf[a] or 0, seqOf[b] or 0
    if sa ~= sb then return sa < sb end
    return a < b
end

-- The host's own frame (the primitive streams), deferred to here and drawn
-- first, under every producer's windows. Valid until this context's next
-- NewFrame; forgotten on device loss.
local ownData = nil

-- A 1.72 frame is checked before rendering: lists holding more than its
-- TotalVtxCount/TotalIdxCount (draw data of a destroyed context, overwritten
-- memory) would write past the locked buffer into DXVK's heap. A failing frame
-- is skipped and said once per script.
local MAX_LISTS, MAX_ITEMS = 4096, 4 * 1024 * 1024
local refused = {}
local function counted(d)
    local n = listCount(d)
    local lists = listsOf(d)
    if n < 0 or n > MAX_LISTS or (n > 0 and lists == nil) then return nil end
    local vtx, idx = 0, 0
    for j = 0, n - 1 do
        local l = lists[j]
        if l == nil then return nil end
        local v, i = l.VtxBuffer.Size, l.IdxBuffer.Size
        if v < 0 or i < 0 or v > MAX_ITEMS or i > MAX_ITEMS then return nil end
        vtx, idx = vtx + v, idx + i
    end
    if vtx ~= d.TotalVtxCount or idx ~= d.TotalIdxCount then return nil end
    return vtx, idx
end
local function refuse(id, why)
    lastFrame[id] = nil
    if not refused[id] then
        refused[id] = true
        local s = script.get(id)
        log(('skipped a frame from %s: %s'):format(s and s.name or tostring(id), why))
    end
end

-- Every ImGui backend draw, timed on its own row so /perf splits the composite
-- into our Lua and the backend (ImGui_ImplDX9_RenderDrawData: texture updates,
-- a D3DSBT_ALL state block, buffer locks and the draws). renderCalls: how many
-- this present (one when merged).
local perfR do
    local ok, m = pcall(require, 'akacross.perf')
    perfR = ok and type(m) == 'table' and m or nil
end
local renderTimed = perfR and perfR.timed or function(_, fn, ...) return fn(...) end
local renderCalls = 0
local function drawForeign(d)
    renderCalls = renderCalls + 1
    local ok, err = pcall(renderTimed, 'ui:overlay/render: backend', imgui.RenderForeign, d)
    if not ok then log(err) end
end

local function renderOneByOne()
    if ownData ~= nil then
        drawForeign(ownData)
    end
    for i = 1, orderN do
        local id = order[i]
        local f = lastFrame[id]
        if f then
            if MERGE and not counted(dataOf(f)) then
                refuse(id, 'its lists disagree with its totals')
            else
                drawForeign(voidOf(f))
            end
        end
    end
end

-- The native path: ownData, then every current frame in paint order, merged
-- (and with the frame layer on, queued) in core.dll. A frame on another
-- display is drawn on its own at Present. false: no DLL, do it in Lua.
local nativeFrames, nativeRefused, nativeCap = nil, nil, 0
-- AkMerge's answer read as an address and cast once per address: a returned
-- pointer boxed a new cdata on every present with the frame layer off.
local mergeAddr, mergeAt, mergeVoid = nil, nil, nil
local function mergeNative(lib, n)
    if mergeAddr == nil then
        local ok, fn = pcall(function() return lib.AkMerge_addr end)
        mergeAddr = ok and fn or false
    end
    if not mergeAddr then return lib.AkMerge(nativeFrames, n, nativeRefused) end
    local a = mergeAddr(nativeFrames, n, nativeRefused)
    if a == 0 then return nil end
    if a ~= mergeAt then mergeAt, mergeVoid = a, ffi.cast(VOIDP, a) end
    return mergeVoid
end
-- The merge drawn by core.dll's AkRender: ImGui 1.72's DX9 draw on our backend's
-- buffers, without the D3DSBT_ALL state block ImGui_ImplDX9_RenderDrawData makes
-- and applies on every call (that block copied and re-set the whole device each
-- present: most of this row). A decline (0 a draw callback, -1 no backend,
-- -2 the device neither records state blocks nor reports its states), an older
-- core.dll without it, or a lost device: ImGui's own, as before. Each way is
-- said once in akacross.log.
local akRender, akRenderFor, akReset = nil, nil, nil
local renderedNative = false   -- /perf: the last merge went through AkRender
local renderSaid = {}
local RENDER_WHY = {[0] = 'a draw callback', [-1] = 'no backend or draw data',
    [-2] = 'the device neither records a state block nor reports its states'}
local function sayOnce(key, text, level)
    if renderSaid[key] then return end
    renderSaid[key] = true
    local say = hostLog and hostLog[level or 'warn']
    if type(say) == 'function' then say('%s', text) else print('[overlays] ' .. text) end
end
local function drawMerged(lib, m)
    if akRenderFor ~= lib then
        local ok, fn = pcall(function() return lib.AkRender end)
        akRender, akRenderFor = ok and fn or false, lib
        local okR, reset = pcall(function() return lib.AkRender_Reset end)
        akReset = okR and reset or nil
        if not ok then sayOnce('missing', 'render: ImGui (core.dll has no AkRender: ' .. tostring(fn) .. ')') end
    end
    local r = akRender and type(imgui.GetRenderer) == 'function' and imgui.GetRenderer() or nil
    local ctx = r and not r.lost and r.d3dcontext or nil
    local answer = ctx ~= nil and akRender(ctx, m) or nil
    renderedNative = answer ~= nil and answer > 0
    if renderedNative then
        sayOnce('native', 'render: core.dll AkRender', 'info')
        return
    end
    if answer ~= nil then
        sayOnce(answer, 'render: ImGui (AkRender declined: ' .. (RENDER_WHY[answer] or tostring(answer)) .. ')')
    elseif akRender then
        sayOnce('noctx', 'render: ImGui (no renderer context for AkRender)')
    end
    drawForeign(m)
end
-- ownData, then every current frame in paint order, for core.dll
local function fillNative()
    local n = orderN + 1
    if n > nativeCap then
        nativeCap = math.max(n, nativeCap * 2, 16)
        nativeFrames = ffi.new('void*[?]', nativeCap)
        nativeRefused = ffi.new('int[?]', nativeCap)
    end
    nativeFrames[0] = ownData ~= nil and ownData or nil
    for i = 1, orderN do nativeFrames[i] = voidOf(lastFrame[order[i]]) end
    return n
end
-- core.dll's verdicts: 1 refused, 2 another display (drawn on its own)
local function settleNative()
    for i = 0, orderN do
        local r = nativeRefused[i]
        if r == 1 then
            if i == 0 then ownData = nil; log('skipped our own frame: its lists disagree with its totals')
            else refuse(order[i], 'its lists disagree with its totals') end
        elseif r == 2 then
            drawForeign(nativeFrames[i])
        end
    end
end
local function paintNative()
    local lib = V172 and nativeCore()
    if not lib then return false end
    local n = fillNative()
    local queued = frameReady() and lib.AkFrame_Submit(nativeFrames, n, nativeRefused) >= 0
    frameQueued = queued
    renderedNative = false
    if not queued then
        local m = mergeNative(lib, n)
        if m ~= nil then drawMerged(lib, m) end
    end
    settleNative()
    return true
end

--[[
    1.92.8 and 1.93.1 frames merged by core.dll's AkMerge192: lists and
    textures copied in C, the merged ImDrawData's address read as a number.
    The Lua merge reads each list and texture pointer, and every pointer read
    is a new cdata unless the trace sinks it. false: no DLL or an older one.
    With the frame layer on, AkFrame_Submit192 queues them instead (an empty
    submit stops the last copy); -2, a draw callback: drawn at Present.
]]
local merge192 = nil
local COUNT_AT_4 = HAS_COUNT and 1 or 0   -- 1.92.8: the int after Valid is CmdListsCount
local merge192At, merge192Void = nil, nil
local function paint192()
    if merge192 == nil then
        merge192 = false
        if MERGE and not V172 then
            local ok, coreM = pcall(require, 'akacross.core')
            local lib = ok and coreM.load() or nil
            if lib then
                local okF, fn = pcall(function() return lib.AkMerge192 end)
                if okF then merge192 = fn end
            end
        end
    end
    if not merge192 then return false end
    local framed = frameReady()
    if orderN == 0 and ownData == nil and not framed then frameQueued = false; return true end
    local n = fillNative()   -- may grow nativeFrames: before reading it
    local queued = framed and coreLib.AkFrame_Submit192(nativeFrames, n, nativeRefused, COUNT_AT_4) >= 0
    frameQueued = queued
    if not queued then
        local a = merge192(nativeFrames, n, nativeRefused, COUNT_AT_4)
        if a ~= 0 then
            if a ~= merge192At then merge192At, merge192Void = a, ffi.cast(VOIDP, a) end
            drawForeign(merge192Void)
        end
    end
    settleNative()
    return true
end

local function paintForeign()
    local now = currentFrame()
    for i = orderN, 1, -1 do order[i] = nil end
    orderN = 0
    for id, f in pairs(lastFrame) do
        if not live(id, f.path) then lastFrame[id] = nil
        elseif f.sticky or (f.at and ((now - f.at) % FRAME_MOD) <= 1) then
            -- a sticky frame is renewed by its paint, as a hold would
            if f.sticky and f.at ~= now then f.at = now; windows:touch(id, now) end
            orderN = orderN + 1; order[orderN] = id
        end
    end
    if orderN > 1 then table.sort(order, byPaint) end
    renderCalls = 0
    if paintNative() or paint192() then return end
    if orderN == 0 and ownData == nil then return end
    if not merged or orderN + (ownData ~= nil and 1 or 0) == 1 then return renderOneByOne() end

    local count, idx, vtx, first, texN = 0, 0, 0, nil, 0
    local skip = nil   -- [i] = true: refused below, left out of the merge
    for i = 0, orderN do
        local d = i == 0 and ownData or (i > 0 and dataOf(lastFrame[order[i]])) or nil
        if d ~= nil and d.Valid and listCount(d) > 0 then
            local v, x = counted(d)
            if not v then
                skip = skip or {}
                skip[i] = true
                if i == 0 then ownData = nil; log('skipped our own frame: its lists disagree with its totals')
                else refuse(order[i], 'its lists disagree with its totals') end
            else
                if not first then first = d
                elseif d.DisplayPos.x ~= first.DisplayPos.x or d.DisplayPos.y ~= first.DisplayPos.y
                    or d.DisplaySize.x ~= first.DisplaySize.x or d.DisplaySize.y ~= first.DisplaySize.y then
                    return renderOneByOne()
                end
                -- the totals the renderer sizes its buffers by: what was counted
                count, idx, vtx = count + listCount(d), idx + x, vtx + v
            end
        end
        -- the textures the copy below takes: every kept frame's, listless too
        if texBox and d ~= nil and d.Valid and not (skip and skip[i]) and d.Textures ~= nil then
            texN = texN + d.Textures.Size
        end
    end
    if count == 0 then return end
    if count > mergedCap then
        mergedCap = math.max(count, mergedCap * 2, 16)
        mergedLists = ffi.new('ImDrawList*[?]', mergedCap)
    end
    local n = 0
    for i = 0, orderN do
        local f = i > 0 and lastFrame[order[i]] or nil
        local d = i == 0 and ownData or (f and dataOf(f)) or nil
        if d ~= nil and d.Valid and not (skip and skip[i]) then
            local lists = listsOf(d)
            for j = 0, listCount(d) - 1 do mergedLists[n] = lists[j]; n = n + 1 end
        end
    end
    if V172 then
        merged.Valid, merged.CmdLists, merged.CmdListsCount = true, mergedLists, n
    else
        merged.Valid = true
        merged.CmdLists.Data, merged.CmdLists.Size, merged.CmdLists.Capacity = mergedLists, n, mergedCap
        if HAS_COUNT then merged.CmdListsCount = n end
        -- every frame's texture list, so the backend still creates and updates
        -- each context's atlas pages before drawing
        if texN > texCap then
            texCap = math.max(texN, texCap * 2, 8)
            texArr = ffi.new('ImTextureData*[?]', texCap)
        end
        local t = 0
        for i = 0, orderN do
            local f = i > 0 and lastFrame[order[i]] or nil
            local d = i == 0 and ownData or (f and dataOf(f)) or nil
            if d ~= nil and d.Valid and not (skip and skip[i]) and d.Textures ~= nil then
                local tv = d.Textures
                for k = 0, tv.Size - 1 do
                    if t < texCap then texArr[t] = tv.Data[k]; t = t + 1 end
                end
            end
        end
        texBox[0].Data, texBox[0].Size, texBox[0].Capacity = texArr, t, texCap
        merged.Textures = t > 0 and texBox or nil
    end
    merged.TotalIdxCount, merged.TotalVtxCount = idx, vtx
    merged.DisplayPos, merged.DisplaySize, merged.FramebufferScale = first.DisplayPos, first.DisplaySize, first.FramebufferScale
    drawForeign(mergedBox)
end

-- Passive renderer: never claim mouse, keyboard, cursor, or player controls.
imgui.DisableInput = true
imgui.OnInitialize(function()
    imgui.GetIO().IniFilename = nil

    local io = imgui.GetIO()
    -- Win32 NewFrame calls SetCursor even with nothing to draw: opt out before
    -- the first NewFrame so SA-MP keeps the cursor.
    io.ConfigFlags = bit.bor(io.ConfigFlags, imgui.ConfigFlags.NoMouseCursorChange)
    io.MouseDrawCursor = false
    -- our own frame is drawn by the composite, with every producer's
    if type(imgui.DeferPresent) == 'function' then
        imgui.DeferPresent(function(drawData) ownData = ffi.cast('ImDrawData*', drawData) end)
    end
end)
-- /perf rows for this frame's steps (akacross.perf.timed); a plain call while off.
local perfOk, perfM = pcall(require, 'akacross.perf')
local timed = (perfOk and type(perfM) == 'table' and perfM.timed) or function(_, fn, ...) return fn(...) end
local missKeys = {}
local function collectNow()
    local result = queue:collect(memory.getuint32(0xB7CB4C), live)
    -- /perf: how often the sorted list is reused, and why it was rebuilt
    if perfOk and perfM.on then
        local why = queue.lastMiss
        local key = why and missKeys[why]
        if why and not key then key = 'ui:overlay/changed collect: ' .. why; missKeys[why] = key end
        local t0, m0 = perfM.begin()
        perfM.finish(key or 'ui:overlay/changed collect: reused', t0, m0, true)
    end
    return result
end
local layoutOk, layoutM = pcall(require, 'akacross.window')
if not layoutOk or type(layoutM) ~= 'table' or not layoutM.globalEditing then layoutM = nil end
-- The /layout banner, over every window. bannerShown is what the last built
-- frame drew, so a held frame never keeps a stale banner.
local bannerFont, bannerShown = nil, false
local BANNER = 'EDITING LAYOUT  -  drag to move, scroll to resize  -  Escape or /layout to finish'
local function bannerWanted() return layoutM ~= nil and layoutM.globalEditing() == true end
local function paintBanner()
    bannerShown = bannerWanted()
    if not bannerShown then return end
    bannerFont = bannerFont or im.acquireFont('Arial', 10, 5)   -- 5 = BOLD + BORDER
    local w, h = im.measure(bannerFont, BANNER), im.height(bannerFont)
    if h <= 0 then return end
    local x, y = math.floor((getScreenResolution() - w) / 2), 10
    im.withDrawList(imgui.GetForegroundDrawList(), function()
        im.box(x - 12, y - 6, w + 24, h + 12, 0xE0141820)
        im.box(x - 12, y + h + 6, w + 24, 2, 0xFFF2B82E)
        im.text(bannerFont, BANNER, x, y, 0xFFF2B82E)
    end)
end

local function prepareNow(commands) return painter:prepare(commands) end
local function paintNow()
    painter:paint(prepared)
    paintBanner()
end

local EMPTY = {}
-- open.mp's in-game server browser (akacross.omp_browser) takes the screen like
-- the pause menu. false = not installed.
local ompBrowser
local function ompBrowserOpen()
    if ompBrowser == nil then
        local ok, mod = pcall(require, 'akacross.omp_browser')
        ompBrowser = ok and type(mod) == 'table' and type(mod.open) == 'function' and mod or false
    end
    if not ompBrowser then return false end
    local ok, open = pcall(ompBrowser.open)
    return ok and open == true
end
-- Unity RP's ESC menu (akacross.urp_menu) stands in for GTA's pause menu.
-- false = not installed.
local urpMenu
local function urpMenuOpen()
    if urpMenu == nil then
        local ok, mod = pcall(require, 'akacross.urp_menu')
        urpMenu = ok and type(mod) == 'table' and type(mod.open) == 'function' and mod or false
    end
    if not urpMenu then return false end
    local ok, open = pcall(urpMenu.open)
    return ok and open == true
end
local function frameCommands()
    local commands = timed('ui:overlay/collect', collectNow)
    -- On pause, suppress buffered HUD data now, not a frame later.
    if isPauseMenuActive() or urpMenuOpen() or ompBrowserOpen() or (isSampAvailable() and
        (sampIsScoreboardOpen() or sampGetChatDisplayMode() == 0 or isKeyDown(0x79))) then
        commands = EMPTY
    end
    return commands
end

-- HOLD for our own frame: the streams are collected in CanHold, and when the
-- list is the one painted last frame (overlay_queue returns the same table)
-- nothing is built and the composite redraws the last data. Never while a
-- glyph waits for the atlas, or before our frame was
-- deferred once.
local pending, pendingFrame, paintedCommands, paintedHoldable = nil, nil, nil, false
local function atlasPending() return type(im.pending) == 'function' and im.pending() end

local subscription = imgui.OnFrame(function() return not stopped end, function()
    local commands = pending
    if commands == nil or pendingFrame ~= currentFrame() then commands = frameCommands() end
    pending = nil
    local ok, result, widths = pcall(timed, 'ui:overlay/prepare', prepareNow, commands)
    prepared = ok and result or {}
    if not ok then log(result) end
    measuredWidths = ok and widths or measuredWidths
    paintedCommands = commands
    paintedHoldable = ok
end, function()
    local ok, err = pcall(timed, 'ui:overlay/paint', paintNow)
    if not ok then log(err) end
end)
subscription.HideCursor = true
subscription.LockPlayer = false
subscription.CanHold = function()
    if stopped or ownData == nil then return false end
    pending, pendingFrame = frameCommands(), currentFrame()
    return pending == paintedCommands and paintedHoldable and not atlasPending()
        and bannerWanted() == bannerShown
end
subscription.OnHold = function() pending = nil end

-- Registered after mimgui's handler, so producers' windows land above our text
-- streams. A lost or reset device released every script's ImGui textures,
-- which stored draw data still points at: forget them all (painting one
-- crashed d3d9.dll on alt-tab).
local function forgetFrames()
    lastFrame = {}; ownData = nil; frameClear()
    -- AkRender's state block holds what it captured: let it go before Reset
    if akReset then akReset() end
end
addEventHandler('onD3DDeviceLost', forgetFrames)
addEventHandler('onD3DDeviceReset', forgetFrames)

local callsRows = {}
local function callsRow(n)
    local key = callsRows[n]
    if not key then
        key = n == 1 and 'ui:overlay/changed render: 1 call (merged)'
            or ('ui:overlay/changed render: %d calls'):format(n)
        callsRows[n] = key
    end
    return key
end
addEventHandler('onD3DPresent', function()
    if stopped then return end
    local ok, err = pcall(timed, 'ui:overlay/composite', paintForeign)
    if not ok then log(err) end
    -- /perf: which way it went (with the frame layer the render is in no row)
    if perfOk and perfM.on then
        local t0, m0 = perfM.begin()
        perfM.finish(frameQueued and 'ui:overlay/changed frame layer on' or 'ui:overlay/changed frame layer off', t0, m0, true)
        if not frameQueued then
            t0, m0 = perfM.begin()
            perfM.finish(renderedNative and 'ui:overlay/changed render: core.dll' or 'ui:overlay/changed render: imgui', t0, m0, true)
            t0, m0 = perfM.begin()
            perfM.finish(callsRow(renderCalls), t0, m0, true)
        end
    end
end)

local function message(text)
    sampAddChatMessage('[overlays] ' .. text, -1)
end
local function save()
    local dir = getWorkingDirectory() .. '\\config\\akacross'
    if not doesDirectoryExist(dir) then createDirectory(dir) end
    local f, err = io.open(configPath, 'w')
    if not f then message('Could not save layers: ' .. tostring(err)); return end
    f:write(encodeJson(queue.priorities)); f:close()
end
-- A stream's layer: its override if any, else what its script submitted.

--- Every stream the command can act on, text and window alike, as a set.
local function allStreams()
    local names = {}
    for _, s in pairs(queue.streams) do names[s.name] = true end
    for _, e in ipairs(windows:active(currentFrame(), live)) do names[e.stream] = true end
    return names
end

local function effective(stream)
    if queue.priorities[stream] then return queue.priorities[stream] end
    for _, s in pairs(queue.streams) do
        if s.name == stream then
            for _, packet in pairs(s.frames) do return packet.priority end
        end
    end
    for _, e in ipairs(windows:active(currentFrame(), live)) do
        if e.stream == stream then return e.layer end
    end
end

-- Two streams on one layer fall back to stream name, which looks like the
-- setting being ignored: say so when it is set.
local function reportTies(name, number)
    local tied = {}
    for stream in pairs(allStreams()) do
        if stream ~= name and effective(stream) == number then tied[stream] = true end
    end
    for stream in pairs(tied) do
        local top = stream > name and stream or name
        message(('%s is also on layer %s; equal layers order by name, so %s draws on top')
            :format(stream, number, top))
    end
end

local function command(text)
    local name, value = text:match('^%s*(%S+)%s+(%S+)%s*$')
    local number = tonumber(value)
    if name and value == 'reset' then
        queue.priorities[name] = nil
        save(); message(name .. ': using its default priority')
    elseif name and number and number == number and math.abs(number) < math.huge then
        queue.priorities[name] = number
        save(); message(name .. ': layer ' .. number .. ' (higher draws on top)')
        reportTies(name, number)
    else
        message('/overlaylayer <stream> <number|reset>. Higher layers draw on top.')
        local names = allStreams()
        local sorted = {}
        for stream in pairs(names) do sorted[#sorted + 1] = stream end
        table.sort(sorted)
        for _, stream in ipairs(sorted) do
            message(('%s: layer %s (%s)'):format(stream, tostring(effective(stream) or '?'),
                queue.priorities[stream] and 'set here' or 'script default'))
        end
    end
end

function main()
    local f = io.open(configPath, 'r')
    if f then
        local text = f:read('*a'); f:close()
        local ok, data = pcall(decodeJson, text)
        if ok and type(data) == 'table' then
            for name, value in pairs(data) do
                if type(name) == 'string' and type(value) == 'number'
                    and value == value and math.abs(value) < math.huge then
                    queue.priorities[name] = value
                end
            end
        end
    end
    while not isSampAvailable() do wait(100) end
    sampRegisterChatCommand('overlaylayer', command)
    do
        local ff = io.open(framePath, 'r')
        if ff then frameWanted = ff:read('*l') == 'on'; ff:close() end
    end
    -- /overlayframe: mods drawn inside GTA's frame (under every Present hook) or at Present
    sampRegisterChatCommand('overlayframe', function()
        frameWanted = not frameWanted
        if not frameWanted then frameOff() end
        local dir = getWorkingDirectory() .. '\\config\\akacross'
        if not doesDirectoryExist(dir) then createDirectory(dir) end
        local ff = io.open(framePath, 'w')
        if ff then ff:write(frameWanted and 'on' or 'off'); ff:close() end
        if frameWanted and not frameReady() then
            message('frame layer could not start (see logs/akacross.log); mods still draw at Present')
        else
            message(frameWanted and 'mods now draw inside the game frame: under SA-MP, URP and open.mp menus, and in screenshots'
                or 'mods draw at Present again')
        end
    end)
    -- /layout: every mod's on-screen elements move and resize at once (the
    -- global layout edit). This host flips the switch and draws the banner;
    -- Escape, /layout or a mod's Done button end it.
    sampRegisterChatCommand('layout', function()
        if not layoutM then message('the layout edit needs akacross.window'); return end
        local on = not layoutM.globalEditing()
        layoutM.setEditing('global', on)
        message(on and 'Editing every mod\'s layout: drag to move, scroll to resize. Escape or /layout finishes.'
            or 'Layout edit finished.')
    end)
    wait(-1)
end

function onScriptTerminate(scr, quitGame)
    -- Another script's stop keeps the frame layer's references: its copy
    -- does not point into the stopped script, and another script's held
    -- frame may name a texture only those references keep alive.
    if scr == thisScript() then frameOff() end
    livePath[scr.id] = nil
    queue:remove(scr.id)
    windows:remove(scr.id)
    toasts:remove(scr.id)
    lastFrame[scr.id] = nil
    seqOf[scr.id] = nil
    paintedLayer[scr.id] = nil
    if scr == thisScript() then
        stopped = true
        -- D3D may be gone on process exit; on a reload release what we own.
        if not quitGame and imgui.IsInitialized() then
            local previous = imgui.GetCurrentContext()
            imgui.SwitchContext()
            local ok, err = pcall(function()
                painter:release()
                if bannerFont then im.releaseFont(bannerFont); bannerFont = nil end
            end)
            imgui.SetCurrentContext(previous)
            if not ok then log(err) end
        end
    end
end
