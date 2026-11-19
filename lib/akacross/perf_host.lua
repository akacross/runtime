-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.perf_host - the one place every script's profile is read. A
    script of its own, loaded by import() from the first akacross.perf client
    to poll; clients report through EXPORTS.

        /perf          on or off, for every instrumented script at once -
                       SILENTLY: nothing is drawn
        /perf overlay  the on-screen table on or off (it costs frame time)
        /perf reset    start the numbers again (a new run)
        /perf report   the full table to logs\perf.log, the top of it to chat:
                       the WHOLE run, from /perf or /perf reset to now

    The overlay is off by default (~60 lines of D3DX text a frame); every
    report includes the frame from before the run, so /perf's own cost shows.
    The switch is a SAMPFUNCS global (0 off, else the run number), polled by
    clients twice a second. The frame is measured here, between this
    script's presents; whatever no instrumented script accounts for is the
    game, the driver and uninstrumented scripts. Drawn with the native
    renderer: no ImGui frame, no cursor.
]]
script_name('akacross.perf_host')
script_version('0.5.0')
script_properties('work-in-pause')
local _VERSION = '0.6.1'

local perf = require('akacross.perf')
local now = perf.now

local hostLog do
    local ok, logM = pcall(require, 'akacross.log')
    hostLog = (ok and type(logM) == 'table' and logM.setup) and logM.setup{name = 'perf'} or nil
end
local function log(level, fmt, ...)
    if hostLog and hostLog[level] then hostLog[level](fmt, ...)
    else print('[perf] ' .. fmt:format(...)) end   -- print: no akacross.log in this state
end

local cmdOk, cmdM = pcall(require, 'akacross.commands')
if not cmdOk then cmdM = nil end

local STALE_MS = 3000

local run = 0
local reports = {}      -- script name -> {at, span, heap, rows}: its last second (the overlay)
local totals = {}       -- script name -> {span, heap, rows = {key -> row}}: the whole run (reports)
local overlayOn = false
local OVERLAY_SCRIPTS = 8
local offFrame = nil    -- {ms, fps} from the second before this run started

local function setFlag(value)
    if type(setSampfuncsGlobalVar) == 'function' then pcall(setSampfuncsGlobalVar, perf.FLAG, value) end
end

-- ------------------------------------------------------------------ names
-- "event:onReceiveRpc#93 core.lua" -> "event:onReceiveRpc ClientMessage(93) core.lua"
local rpcNames, packetNames = {}, {}
do
    local ok, raknet = pcall(require, 'samp.raknet')
    if ok and type(raknet) == 'table' then
        local function title(s) return (s:lower():gsub('^%l', string.upper)) end
        for name, id in pairs(raknet.RPC or {}) do rpcNames[id] = title(name) end
        for name, id in pairs(raknet.PACKET or {}) do packetNames[id] = title(name) end
    end
end
local function label(key)
    key = key:gsub('##[^ ]*', '')   -- ImGui's ###id / ##id suffix on a window name
    -- only an RPC or packet event's id is a name: "text#18" is a command index
    return (key:gsub('(Rpc)#(%d+)', function(kind, id)
        local named = rpcNames[tonumber(id)]
        return named and ('%s %s(%s)'):format(kind, named, id) or (kind .. '#' .. id)
    end):gsub('(Packet)#(%d+)', function(kind, id)
        local named = packetNames[tonumber(id)]
        return named and ('%s %s(%s)'):format(kind, named, id) or (kind .. '#' .. id)
    end))
end

-- ------------------------------------------------------------------ frames
local frames = {count = 0, sumMs = 0, worst = 0, last = nil, windowAt = 0,
                fps = 0, avgMs = 0, worstMs = 0}

-- every frame presented since the run started (or was reset); worstAt is the
-- clock time of the worst one
local runFrames = {count = 0, sumMs = 0, worst = 0, startedAt = 0}
local function startRun()
    reports, totals = {}, {}
    runFrames.count, runFrames.sumMs, runFrames.worst, runFrames.startedAt = 0, 0, 0, now()
    runFrames.worstAt = nil
end

local function onPresentTick()
    local t = now()
    if frames.last then
        local dt = t - frames.last
        frames.count = frames.count + 1
        frames.sumMs = frames.sumMs + dt
        if dt > frames.worst then frames.worst = dt end
        if run ~= 0 then
            runFrames.count = runFrames.count + 1
            runFrames.sumMs = runFrames.sumMs + dt
            if dt > runFrames.worst then runFrames.worst, runFrames.worstAt = dt, os.date('%H:%M:%S') end
        end
    end
    frames.last = t
    if t - frames.windowAt >= 1000 then
        if frames.count > 0 then
            frames.fps = frames.count * 1000 / (t - frames.windowAt)
            frames.avgMs = frames.sumMs / frames.count
            frames.worstMs = frames.worst
        end
        frames.count, frames.sumMs, frames.worst, frames.windowAt = 0, 0, 0, t
    end
end

-- ----------------------------------------------------------------- the table
-- One row per script: its top-level time (threads and events; ui rows nest in
-- onD3DPresent), per frame and as a share of it, its worst call, allocation per
-- second and heap; `sections` are every row by time. whole = true: the run so
-- far (a script that stopped still counts); else the last second (overlay).
local function runFrame()
    if runFrames.count == 0 or runFrames.sumMs <= 0 then return nil end
    return {fps = runFrames.count * 1000 / runFrames.sumMs, ms = runFrames.sumMs / runFrames.count,
        worst = runFrames.worst, worstAt = runFrames.worstAt, seconds = (now() - runFrames.startedAt) / 1000}
end

local function summarize(whole)
    local t = now()
    local wholeRun = whole and runFrame() or nil
    local fps = wholeRun and wholeRun.fps or (frames.fps > 0 and frames.fps or 60)
    local out = {mods = {}, totalMsPerFrame = 0, totalKbPerSec = 0}
    for name, r in pairs(wholeRun and totals or reports) do
        if (wholeRun or t - r.at <= STALE_MS) and r.span > 0 then
            local perSec = 1000 / r.span
            local ms, kb, worst, rows = 0, 0, 0, {}
            for _, row in ipairs(wholeRun and r.list or r.rows) do
                local key, rms, calls, rmax, rkb, nested = row[1], row[2], row[3], row[4], row[5], row[6] == 1
                if not nested then
                    ms, kb = ms + rms, kb + rkb
                    if rmax > worst then worst = rmax end
                end
                rows[#rows + 1] = {key = label(tostring(key)), msPerFrame = rms * perSec / fps,
                    calls = calls * perSec, max = rmax, kbPerSec = rkb * perSec, nested = nested,
                    maxAt = wholeRun and row[7] or nil}
            end
            table.sort(rows, function(a, b) return a.msPerFrame > b.msPerFrame end)
            local mod = {name = name, msPerFrame = ms * perSec / fps, worst = worst,
                kbPerSec = kb * perSec, heapKB = r.heap, sections = rows}
            out.mods[#out.mods + 1] = mod
            out.totalMsPerFrame = out.totalMsPerFrame + mod.msPerFrame
            out.totalKbPerSec = out.totalKbPerSec + mod.kbPerSec
        end
    end
    table.sort(out.mods, function(a, b) return a.msPerFrame > b.msPerFrame end)
    if wholeRun then
        out.fps, out.frameMs, out.worstFrameMs, out.seconds = wholeRun.fps, wholeRun.ms, wholeRun.worst, wholeRun.seconds
        out.worstFrameAt = wholeRun.worstAt
        out.lastFps, out.lastMs = frames.fps, frames.avgMs
    else
        out.fps, out.frameMs, out.worstFrameMs = frames.fps, frames.avgMs, frames.worstMs
    end
    return out
end

local function share(ms, frameMs) return frameMs > 0 and ms / frameMs * 100 or 0 end

-- A call at least this long is a visible hitch: the report says when it was.
local HITCH_MS = 5

-- The overlay host's rows say which way it drew: the composite row only means
-- the render with the frame layer off.
local function frameLayerLine(s)
    local on, off = 0, 0
    for _, m in ipairs(s.mods) do
        for _, r in ipairs(m.sections) do
            if r.key == 'ui:overlay/changed frame layer on' then on = r.calls
            elseif r.key == 'ui:overlay/changed frame layer off' then off = r.calls end
        end
    end
    if on + off <= 0 then return nil end
    local part = on / (on + off)
    if part >= 0.995 then return 'overlay frame layer: on - the composite row is only the submit, the render is in no row' end
    if part <= 0.005 then return 'overlay frame layer: off - the composite row includes the render' end
    return ('overlay frame layer: on for %d%% of the run - its composite row mixes both'):format(part * 100 + 0.5)
end

local function reportLines(s, sectionsPerMod, maxMods)
    local lines = {}
    lines[#lines + 1] = ('frame %.2f ms avg, %.2f ms worst%s, %.0f fps | instrumented %.2f ms/frame (%.1f%%), %.0f KB/s allocated')
        :format(s.frameMs, s.worstFrameMs, s.worstFrameAt and (' at ' .. s.worstFrameAt) or '', s.fps,
            s.totalMsPerFrame, share(s.totalMsPerFrame, s.frameMs), s.totalKbPerSec)
    if s.seconds then
        lines[#lines + 1] = ('the whole run: %.1f s (the last second alone: %.2f ms, %.0f fps)')
            :format(s.seconds, s.lastMs or 0, s.lastFps or 0)
    end
    if offFrame then
        lines[#lines + 1] = ('before /perf: %.2f ms, %.0f fps - so the profiler adds ~%.2f ms (overlay %s)')
            :format(offFrame.ms, offFrame.fps, s.frameMs - offFrame.ms, overlayOn and 'on' or 'off')
    end
    local frameLayer = s.seconds and frameLayerLine(s)
    if frameLayer then lines[#lines + 1] = frameLayer end
    lines[#lines + 1] = ('%-16s %8s %6s %8s %9s %9s'):format('script', 'ms/frame', '%', 'worst', 'KB/s', 'heap KB')
    for n, m in ipairs(s.mods) do
        if maxMods and n > maxMods then break end
        lines[#lines + 1] = ('%-16s %8.3f %6.1f %8.2f %9.1f %9.0f'):format(m.name:sub(1, 16), m.msPerFrame,
            share(m.msPerFrame, s.frameMs), m.worst, m.kbPerSec, m.heapKB)
        local shown, idle = 0, 0
        for _, r in ipairs(m.sections) do
            -- Rows that cost nothing measurable are counted, not listed;
            -- "/changed ..." and "/awake: ..." rows are counts and always listed.
            if r.msPerFrame < 0.0005 and r.kbPerSec < 0.05 and not r.key:find('/changed ', 1, true)
               and not r.key:find('/awake: ', 1, true) then
                idle = idle + 1
            elseif shown < sectionsPerMod then
                shown = shown + 1
                lines[#lines + 1] = ('  %s%-46s %8.3f ms/f %7.2f worst %8.1f KB/s %7.1f/s%s')
                    :format(r.nested and '. ' or '', r.key:sub(1, r.nested and 44 or 46), r.msPerFrame, r.max, r.kbPerSec, r.calls,
                        r.maxAt and r.max >= HITCH_MS and ('  worst at ' .. r.maxAt) or '')
            end
        end
        if idle > 0 and sectionsPerMod == math.huge then
            lines[#lines + 1] = ('  (+%d rows under 0.0005 ms/frame)'):format(idle)
        end
    end
    return lines
end

local function writeReport()
    local s = summarize(true)
    local dir = getWorkingDirectory() .. '\\logs'
    if type(createDirectory) == 'function' then pcall(createDirectory, dir) end
    local path = dir .. '\\perf.log'
    local f = io.open(path, 'a')
    if not f then return nil, s end
    f:write(('==== %s  run %d  (%d scripts reporting)\n'):format(os.date('%Y-%m-%d %H:%M:%S'), run, #s.mods))
    for _, line in ipairs(reportLines(s, math.huge)) do f:write(line, '\n') end
    f:write('\n')
    f:close()
    return path, s
end

-- ----------------------------------------------------------------- exports
EXPORTS = {}

-- Add one second's rows to the run: times, calls and allocation sum; the worst
-- call is the worst of any second, [7] the clock time that second came in.
local function accumulate(name, span, heap, rows)
    local tot = totals[name]
    if not tot then tot = {span = 0, heap = 0, byKey = {}, list = {}}; totals[name] = tot end
    tot.span, tot.heap = tot.span + span, heap
    for _, row in ipairs(rows) do
        local key = tostring(row[1])
        local acc = tot.byKey[key]
        if not acc then
            acc = {key, 0, 0, 0, 0, row[6]}
            tot.byKey[key] = acc
            tot.list[#tot.list + 1] = acc
        end
        acc[2] = acc[2] + (tonumber(row[2]) or 0)
        acc[3] = acc[3] + (tonumber(row[3]) or 0)
        local rmax = tonumber(row[4]) or 0
        if rmax > acc[4] then acc[4], acc[7] = rmax, os.date('%H:%M:%S') end
        acc[5] = acc[5] + (tonumber(row[5]) or 0)
    end
end

--- report(name, run, json): one client's last second, kept for the overlay and
--- added to the run. A report for another run is dropped.
function EXPORTS.report(name, clientRun, json)
    if run == 0 or tonumber(clientRun) ~= run then return false end
    local ok, data = pcall(decodeJson, json)
    if not ok or type(data) ~= 'table' or type(data.rows) ~= 'table' then return false end
    local span, heap = tonumber(data.span) or 0, tonumber(data.heap) or 0
    name = tostring(name)
    reports[name] = {at = now(), span = span, heap = heap, rows = data.rows}
    if span > 0 then accumulate(name, span, heap, data.rows) end
    return true
end

function EXPORTS.running() return run end

-- akacross.host_protocol: the current and oldest protocol this host answers
function EXPORTS.protocol() return 1, 1 end

-- ------------------------------------------------------------------ drawing
local font
local OVERLAY_X, OVERLAY_Y = 12, 240
local COLOR_TEXT, COLOR_DIM, COLOR_BG = 0xFFE0E0E0, 0xFF9A9A9A, 0xB0101010

-- Drawn by mimgui (akacross.draw), in this script's own frame.
local drawOk, drawM = pcall(require, 'akacross.draw')
if not drawOk then log('error', 'overlay unavailable: %s', tostring(drawM)); drawM = nil end

local function drawOverlay()
    if run == 0 or not overlayOn or not font then return end
    local ok, err = pcall(function()
        local s = summarize()
        local lines = reportLines(s, 1, OVERLAY_SCRIPTS)
        local lineH = drawM.height(font) + 1
        local width = 0
        for _, line in ipairs(lines) do
            local w = drawM.measure(font, line)
            if w > width then width = w end
        end
        drawM.box(OVERLAY_X - 6, OVERLAY_Y - 4, width + 12, #lines * lineH + 8, COLOR_BG)
        for i, line in ipairs(lines) do
            local dim = line:sub(1, 2) == '  '
            drawM.text(font, line, OVERLAY_X, OVERLAY_Y + (i - 1) * lineH, dim and COLOR_DIM or COLOR_TEXT)
        end
    end)
    if not ok then
        log('error', 'overlay: %s', tostring(err))
        run = 0
        setFlag(0)
    end
end

function onD3DPresent()
    onPresentTick()
end

-- ----------------------------------------------------------------- command
local function say(text)
    if type(sampAddChatMessage) == 'function' then sampAddChatMessage('{6AB7FF}[perf]{FFFFFF} ' .. text, -1) end
end

local function command(params)
    local arg = tostring(params or ''):lower():match('^%s*(%S*)')
    if arg == 'report' then
        if run == 0 then say('Not running - /perf to start.') return end
        local path, s = writeReport()
        say(('Run of %.0f s: %.2f ms/frame instrumented of %.2f (%.0f fps). Top scripts:')
            :format(s.seconds or 0, s.totalMsPerFrame, s.frameMs, s.fps))
        for i = 1, math.min(5, #s.mods) do
            local m = s.mods[i]
            local top = m.sections[1]
            say(('%d. %s %.3f ms/f, %.0f KB/s%s'):format(i, m.name, m.msPerFrame, m.kbPerSec,
                top and (' - ' .. top.key) or ''))
        end
        say(path and ('Full table: ' .. path) or 'Could not write logs\\perf.log.')
    elseif arg == 'reset' then
        if run == 0 then say('Not running - /perf to start.') return end
        run = run + 1
        startRun()
        setFlag(run)
        say('Numbers reset.')
    elseif arg == 'overlay' then
        overlayOn = not overlayOn
        say(overlayOn and 'Overlay on (it costs frame time; /perf overlay to hide).' or 'Overlay off.')
    elseif arg == '' then
        if run == 0 then
            run = math.max(1, (tonumber(os.time()) or 1) % 100000)
            startRun()
            -- the frame as it was without the profiler, for every report
            offFrame = frames.avgMs > 0 and {ms = frames.avgMs, fps = frames.fps} or nil
            setFlag(run)
            say('Collecting silently for every script that loads akacross.perf. /perf report for the table, /perf overlay to see it on screen, /perf to stop.')
            log('info', 'run %d started', run)
        else
            run = 0
            reports, totals = {}, {}
            setFlag(0)
            say('Off.')
        end
    else
        say('/perf - on/off (silent); /perf overlay - on-screen table; /perf report - full table to logs\\perf.log; /perf reset')
    end
end

-- Errors that outlive the session: MoonLoader and SAMPFUNCS start their logs
-- over every launch, so every few seconds this appends each new `(error)` in
-- moonloader.log to logs\errors.log, dated, with the lines before it and its
-- traceback. Rolls over to errors.log.1 past 1 MB.
local CONTEXT_LINES, ARCHIVE_MAX = 12, 1024 * 1024
-- One pass: what `source` gained since st.offset, errors appended to `target`.
local function archivePass(st, source, target)
    local out
    local function emit(line)
        if not out then
            local f = io.open(target, 'rb')
            local size = f and f:seek('end') or 0
            if f then f:close() end
            if size > ARCHIVE_MAX then os.remove(target .. '.1'); os.rename(target, target .. '.1') end
            out = io.open(target, 'ab')
            if not out then return end
        end
        out:write(line, '\r\n')
    end
    local f = io.open(source, 'rb')
    if not f then return end
    local size = f:seek('end') or 0
    if size < st.offset then st.offset, st.recent, st.capturing = 0, {}, false end   -- a new session started it over
    if size > st.offset then
        f:seek('set', st.offset)
        local chunk = f:read(size - st.offset) or ''
        local whole = chunk:match('^.*\n') or ''   -- complete lines only; the rest next time
        st.offset = st.offset + #whole
        for line in whole:gmatch('([^\n]*)\n') do
            line = line:gsub('\r$', '')
            local stamped = line:sub(1, 1) == '['
            if stamped and line:find('(error)', 1, true) then
                if not st.capturing then
                    emit(('==== %s  error in moonloader.log ===='):format(os.date('%Y-%m-%d')))
                    for _, r in ipairs(st.recent) do emit('  ' .. r) end
                end
                emit('> ' .. line)
                st.capturing = true
            elseif st.capturing and not stamped then
                emit('> ' .. line)   -- the traceback
            else
                if st.capturing then emit(''); st.capturing = false end
                st.recent[#st.recent + 1] = line
                if #st.recent > CONTEXT_LINES then table.remove(st.recent, 1) end
            end
        end
    end
    f:close()
    if out then out:close() end
end
_archivePass = archivePass   -- test seams (this script's own globals)
_command, _summarize, _reportLines, _onPresent = command, summarize, reportLines, onPresentTick

-- lua_thread.create keeps the calling coroutine's lua_State and unrefs through
-- it when the thread is collected; the body holds the creator so it outlives it
local function thread(fn, ...)
    local creator = coroutine.running()
    return lua_thread.create(function(...)
        local _ = creator
        return fn(...)
    end, ...)
end

local function archiveErrors()
    local dir = getWorkingDirectory()
    local st = {offset = 0, recent = {}, capturing = false}
    while true do
        wait(3000)
        archivePass(st, dir .. '\\moonloader.log', dir .. '\\logs\\errors.log')
    end
end

function main()
    setFlag(0)   -- a fresh host is a fresh session: nothing collects until /perf
    thread(function()
        local ok, err = pcall(archiveErrors)
        if not ok then log('warn', 'error archive stopped: %s', tostring(err)) end
    end)
    if not isSampLoaded() then return end
    while not isSampAvailable() do wait(100) end
    if drawM then
        font = drawM.acquireFont('Consolas', 8, 4)   -- 4 = BORDER
        drawM.attach(drawOverlay, function() return run ~= 0 and overlayOn end)
    end
    local register = cmdM and cmdM.register or sampRegisterChatCommand
    register('perf', function(params)
        local ok, err = pcall(command, params)
        if not ok then log('error', '/perf: %s', tostring(err)) end
    end)
    log('info', 'ready - /perf, /perf report, /perf reset')
    wait(-1)
end

-- "cannot resume non-suspended coroutine": MoonLoader kills the script from C
-- (no pcall in it can catch that), with nothing wrong in the script itself.
-- Such a death is loaded again, at most RESTART_MAX times per script per session.
local RESTART_MAX, RESTART_DELAY_MS = 3, 500
local restarts = {}   -- script name -> times loaded again

-- Whether moonloader.log's last lines say `name` died that way.
local function diedResuming(name)
    local f = io.open(getWorkingDirectory() .. '\\moonloader.log', 'rb')
    if not f then return false end
    local size = f:seek('end') or 0
    f:seek('set', math.max(0, size - 16384))
    local tail = f:read('*a') or ''
    f:close()
    local needle = '\t' .. name .. ': cannot resume non-suspended coroutine'   -- (error)<TAB>name
    local at = tail:find(needle, 1, true)
    if not at then return false end
    -- the newest such line, and only if it is among the last few
    local last = at
    while true do
        local nextAt = tail:find(needle, last + 1, true)
        if not nextAt then break end
        last = nextAt
    end
    local _, lines = tail:sub(last):gsub('\n', '')
    return lines <= 40
end
_diedResuming = diedResuming   -- test seam

local function restartIfResumeDeath(name, path)
    wait(RESTART_DELAY_MS)   -- the death's log lines are written by now
    if not diedResuming(name) then return end
    if (restarts[name] or 0) >= RESTART_MAX then
        log('warn', '%s died again resuming its coroutine; not loaded again (%d restarts this session)', name, RESTART_MAX)
        return
    end
    restarts[name] = (restarts[name] or 0) + 1
    local ok, err = pcall(script.load, path)
    log('warn', '%s was killed by MoonLoader (cannot resume non-suspended coroutine); %s (%d of %d)',
        name, ok and err and 'loaded it again' or ('could not load it again: ' .. tostring(err)),
        restarts[name], RESTART_MAX)
end

function onScriptTerminate(scr, quitGame)
    if scr ~= thisScript() then
        if quitGame then return end
        local okName, name = pcall(function() return scr.name end)
        local okPath, path = pcall(function() return scr.path end)
        if okName and okPath and type(name) == 'string' and type(path) == 'string' then
            thread(restartIfResumeDeath, name, path)
        end
        return
    end
    setFlag(0)   -- clients stop collecting within half a second
    if cmdM then pcall(cmdM.release, quitGame) end
    if drawM then
        pcall(drawM.detach)
        if font and not quitGame then pcall(drawM.releaseFont, font) end
        font = nil
    end
end
