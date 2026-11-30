--[[
    akacross.errors - error capture for every akacross mod: local crash logs
    always, and reports to akacross.com only for players who opt in.

      - safeCall/wrap/safeThread: the full traceback goes to
        logs/<mod>/errors-YYYY-MM-DD.log; repeats are counted, not re-sent.
      - Reporting is OFF until the player turns it on (/ab errors on, or
        errors.setReporting(true) from any mod). The choice is one file for all
        mods: config/akacross/errors.json { "report": false, "installId": "..." }.
      - Reports are JSON POSTs to https://akacross.com/api/errors, through
        akacross.net (net.dll, else LuaSocket in a lane), polled from the main
        loop so the game never waits on the network. The site groups them and
        the akacross Discord bot posts them to a private forum.
      - What is sent: the mod, its version and branch, the error line and its
        traceback with the game folder and Windows user folder replaced
        (<game>, <user>) and the player's own nickname replaced (<player>),
        MoonLoader and SA-MP versions, the SA-MP server name, the build's
        integrity state and edited files, uptime, and a random install id.
        No nickname, no IP address is stored (the site keeps a keyed hash).
      - Legacy: a Sentry-compatible DSN in the mod's config/<mod>/errors.json
        (with "enabled": true) sends Sentry envelopes there instead.
      - Unsent reports persist to config/<mod>/errors_pending.json and go at
        the next start; init scans moonloader.log for this script's hard crash.

    Per mod:
        local errors = require('akacross.errors')
        errors.init{mod = 'hud', version = scriptVersion, scriptName = 'hud',
                    shortName = 'hud', branch = 'main'}  -- see M.init
        main loop:           errors.update()
        onScriptTerminate:   errors.shutdown()
        after handlers:      errors.wrapSampEvents()
        /<cmd> errors ...:   errors.command(params, print)
]]

local M = { _VERSION = '1.0.1' }

M.ENDPOINT = 'https://akacross.com/api/errors'
M.MAX_TRACEBACK = 8000

local o = nil            -- init options
local cfg = {            -- this mod's config/<mod>/errors.json
    enabled = true,      -- legacy Sentry switch (opt-in for akacross.com is `report` below)
    dsn = "",
    includeNickname = false,
    maxPerSession = 20,
    reportModified = false,
    lastCrashHash = ""
}
local shared = { report = false, installId = "", endpoint = "" } -- config/akacross/errors.json
local sharedReadAt = -1e9

local sessionStart = os.clock()
local seen = {}          -- dedup: key -> count
local queue = {}         -- {mode = 'akacross'|'sentry', event = {...}}
local inFlight = {}      -- id -> queue item
local requests = {}      -- id -> akacross.net request
local sentCount = 0
local nextPump = 0
local pausedUntil = 0    -- after a 429
local lastResult = nil
local dsnInfo = nil
local net = nil

local function settingsDir() return o.settingsDir end
local function configPath()  return settingsDir() .. "errors.json" end
local function pendingPath() return settingsDir() .. "errors_pending.json" end
local function sharedPath()  return o.sharedDir .. "errors.json" end

-- ---------------------------------------------------------------- utility

local function readFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    return content
end

local function writeFile(path, content)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(content)
    f:close()
    return true
end

local function jsonDecode(text)
    -- CJSON logs an "(exception) ... T_END" line for empty input even under pcall.
    if type(text) ~= "string" or text:match("^%s*$") then return nil end
    local ok, decoded = pcall(decodeJson, text)
    if ok and type(decoded) == "table" then return decoded end
    return nil
end

local function jsonEncode(tbl)
    local ok, encoded = pcall(encodeJson, tbl)
    if ok and type(encoded) == "string" then return encoded end
    return nil
end

local function ensureDir(path)
    if type(doesDirectoryExist) == "function" and doesDirectoryExist(path) then return end
    if type(createDirectory) == "function" then pcall(createDirectory, path) end
end

local function saveConfig()
    local encoded = jsonEncode(cfg)
    if encoded then writeFile(configPath(), encoded) end
end

local function saveShared()
    ensureDir(o.sharedDir)
    local encoded = jsonEncode(shared)
    if encoded then writeFile(sharedPath(), encoded) end
end

-- Ids come from this module's own generator: reseeding math.random would
-- change the sequence every other module in the script draws from.
local idState = nil
local function nextRandom()
    if not idState then
        local seed = os.time() * 1000 + math.floor(os.clock() * 1000)
        for c in tostring({}):gmatch("%x") do seed = (seed * 16 + tonumber(c, 16)) % 2147483647 end
        idState = seed % 2147483646 + 1
    end
    idState = (idState * 48271) % 2147483647   -- Park-Miller minimal standard
    return idState
end

local function newHexId()
    local parts = {}
    for i = 1, 4 do parts[i] = string.format("%08x", nextRandom() % 4294967296) end
    return table.concat(parts)
end

-- Another mod may have changed the choice; re-read at most every 10 s.
local function loadShared(force)
    local now = os.clock()
    if not force and now - sharedReadAt < 10 then return end
    sharedReadAt = now
    local saved = jsonDecode(readFile(sharedPath()))
    if saved then
        shared.report = saved.report == true
        shared.installId = type(saved.installId) == "string" and saved.installId:match("^%x+$") and #saved.installId == 32
            and saved.installId:lower() or shared.installId
        shared.endpoint = type(saved.endpoint) == "string" and saved.endpoint or ""
    end
end

local function savePending()
    local capped = {}
    for _, item in pairs(inFlight) do
        if #capped >= 20 then break end
        capped[#capped + 1] = item
    end
    for i = 1, #queue do
        if #capped >= 20 then break end
        capped[#capped + 1] = queue[i]
    end
    if #capped == 0 then
        os.remove(pendingPath())
        return
    end
    local encoded = jsonEncode(capped)
    if encoded then writeFile(pendingPath(), encoded) end
end

-- djb2; stable across sessions (dedup and the crash-scan marker)
local function hash(text)
    local h = 5381
    for i = 1, #text do h = (h * 33 + text:byte(i)) % 4294967296 end
    return string.format("%08x", h)
end

local function parseDsn(dsn)
    if type(dsn) ~= "string" or dsn == "" then return nil end
    local scheme, key, host, rest = dsn:match("^(https?)://([^:@]+):?[^@]*@([^/]+)/(.+)$")
    if not scheme then return nil end
    local prefix, project = rest:match("^(.+)/([^/]+)$")
    if not project then prefix, project = nil, rest end
    local base = scheme .. "://" .. host .. "/" .. (prefix and (prefix .. "/") or "")
    return {
        envelopeUrl = base .. "api/" .. project .. "/envelope/",
        auth = ("Sentry sentry_version=7, sentry_client=%s/%s, sentry_key=%s")
            :format(o.legacyClient or (o.mod .. "-lua"), M._VERSION, key)
    }
end

local function buildEnvelope(event, eventJson)
    local header = jsonEncode({ event_id = event.event_id, sent_at = os.date("!%Y-%m-%dT%H:%M:%SZ") })
    local itemHeader = jsonEncode({ type = "event", length = #eventJson })
    if not header or not itemHeader then return nil end
    return header .. "\n" .. itemHeader .. "\n" .. eventJson
end

-- ------------------------------------------------------------- scrubbing

-- plain, case-insensitive replace (no pattern characters from paths or names)
local function replacePlain(text, needle, with)
    if not needle or #needle < 2 then return text end
    local lower, lneedle = text:lower(), needle:lower()
    local out, pos = {}, 1
    while true do
        local s, e = lower:find(lneedle, pos, true)
        if not s then break end
        out[#out + 1] = text:sub(pos, s - 1)
        out[#out + 1] = with
        pos = e + 1
    end
    out[#out + 1] = text:sub(pos)
    return table.concat(out)
end

local function playerName()
    local ok, name = pcall(function()
        local _, id = sampGetPlayerIdByCharHandle(PLAYER_PED)
        return sampGetPlayerNickname(id)
    end)
    if ok and type(name) == "string" and name ~= "" then return name end
    return nil
end

-- The nickname is looked up at most every 30 s: a reconnect can change it.
local nameCache, nameReadAt = nil, -1e9
--- The game folder, the Windows user folder and the player's own nickname out.
function M.scrub(text)
    if type(text) ~= "string" then return text end
    local dir = o and o.workingDir
    if dir and dir ~= "" then
        text = replacePlain(text, dir, "<game>\\moonloader")
        text = replacePlain(text, (dir:gsub("\\", "/")), "<game>/moonloader")
    end
    text = text:gsub("([\\/])[Uu][Ss][Ee][Rr][Ss]([\\/])[^\\/\r\n\"']+", "%1Users%2<user>")
    text = text:gsub("([\\/])home([\\/])[^\\/\r\n\"']+", "%1home%2<user>")
    if os.clock() - nameReadAt >= 30 then
        nameCache = playerName() or nameCache
        nameReadAt = os.clock()
    end
    if nameCache and #nameCache >= 3 then text = replacePlain(text, nameCache, "<player>") end
    return text
end

-- ------------------------------------------------------------- local log

local function logError(component, message, traceback)
    local file = io.open(o.logsDir .. "errors-" .. os.date("%Y-%m-%d") .. ".log", "a")
    if not file then return end
    file:write(string.format("[%s] [%s] %s\n", os.date("%Y-%m-%d %H:%M:%S"), component, message))
    if traceback and traceback:sub(1, #message) ~= message then
        file:write(traceback .. "\n")
    elseif traceback then
        local rest = traceback:match("\n(.*)$")
        if rest then file:write(rest .. "\n") end
    end
    file:write("----\n")
    file:close()
end

-- ------------------------------------------------------------- integrity

--[[
    A modified build does not report: integrity() compares the install with
    its release manifest, and "modified" means a released file with different
    bytes, so its tracebacks describe unpublished code. "unverified" (a working
    copy, or a mod without a manifest check) reports. reportModified = true in
    config/<mod>/errors.json reports anyway; the report is tagged either way.
]]
local integrity
local function integrityState()
    if not integrity then
        local ok, result = pcall(function() return o.integrity and o.integrity() end)
        integrity = (ok and type(result) == "table") and result or {state = "unverified", own = {}, runtime = {}}
    end
    return integrity
end

local function integrityTag()
    local r = integrityState()
    if r.state ~= "modified" then return r.state end
    local parts = {}
    if #(r.own or {}) > 0 then parts[#parts + 1] = "own" end
    if #(r.runtime or {}) > 0 then parts[#parts + 1] = "runtime" end
    return table.concat(parts, "+")
end

local function branch()
    local b = o.branch
    if type(b) == "function" then
        local ok, v = pcall(b)
        b = ok and v or nil
    end
    return type(b) == "string" and b ~= "" and b or "unknown"
end

local function gameTags()
    local tags = {
        moonloader = tostring(getMoonloaderVersion and getMoonloaderVersion() or "?"),
        integrity = integrityTag(),
    }
    local okAvail, avail = pcall(isSampAvailable)
    if okAvail and avail then
        local okVer, ver = pcall(getSampVersion)
        if okVer then tags.samp = tostring(ver) end
        local okName, server = pcall(sampGetCurrentServerName)
        if okName and type(server) == "string" and server ~= "" then tags.server = server end
    end
    return tags
end

-- ------------------------------------------------------------ the modes

local function sentryReady() return cfg.enabled == true and dsnInfo ~= nil end

--- 'sentry' (a DSN is configured), 'akacross' (the player opted in) or nil.
local function mode()
    if not cfg.reportModified and integrityState().state == "modified" then return nil end
    if sentryReady() then return "sentry" end
    loadShared()
    if shared.report and shared.installId ~= "" then return "akacross" end
    return nil
end

local function endpoint()
    return shared.endpoint ~= "" and shared.endpoint or M.ENDPOINT
end

local function parseFrames(traceback)
    local frames = {}
    for line in traceback:gmatch("[^\n]+") do
        local src, lineno, where = line:match("^%s*(.-):(%d+): in (.+)$")
        if src and not src:find("^%[C%]") then
            frames[#frames + 1] = {file = src, line = tonumber(lineno), fn = where}
        end
        if #frames >= 40 then break end
    end
    return frames
end

local function buildReport(component, message, traceback, level)
    message = M.scrub(message)
    traceback = traceback and M.scrub(traceback):sub(1, M.MAX_TRACEBACK) or nil
    local report = {
        v = 1,
        event_id = newHexId(),
        install_id = shared.installId,
        mod = o.mod,
        version = tostring(o.version or "?"),
        branch = branch(),
        component = component,
        level = level or "error",
        message = message:sub(1, 600),
        traceback = traceback,
        uptime = math.floor(os.clock() - sessionStart),
        tags = gameTags(),
    }
    if traceback then
        local frames = parseFrames(traceback)
        if #frames > 0 then report.frames = frames end
    end
    local edited = integrityState()
    if edited.state == "modified" then
        local files = {}
        for _, f in ipairs(edited.own or {}) do files[#files + 1] = tostring(f) end
        for _, f in ipairs(edited.runtime or {}) do files[#files + 1] = tostring(f) end
        if #files > 0 then report.modified = files end
    end
    return report
end

-- The Sentry event the earlier autobind.errors sent (legacy fallback).
local function buildSentryEvent(component, message, traceback, level)
    local frames
    if traceback then
        frames = {}
        for _, f in ipairs(parseFrames(traceback)) do
            table.insert(frames, 1, {filename = f.file:match("([^\\/]+)$") or f.file, abs_path = f.file,
                lineno = f.line, ["function"] = f.fn})
        end
        if #frames == 0 then frames = nil end
    end
    local tags = gameTags()
    tags.branch = branch()
    local event = {
        event_id = newHexId(),
        timestamp = os.date("!%Y-%m-%dT%H:%M:%S"),
        platform = "other",
        level = level or "error",
        logger = component,
        release = ("%s@%s"):format(o.mod, tostring(o.version or "?")),
        environment = branch(),
        tags = tags,
        extra = { uptime_seconds = math.floor(os.clock() - sessionStart), raw_traceback = traceback },
        exception = { values = { { type = "LuaError", value = message,
            stacktrace = frames and { frames = frames } or nil } } }
    }
    if cfg.includeNickname then
        local name = playerName()
        if name then event.user = { username = name } end
    end
    return event
end

local function enqueue(component, message, traceback, level)
    local m = mode()
    if not m then return false end
    if m == "sentry" then
        queue[#queue + 1] = {mode = "sentry", event = buildSentryEvent(component, message, traceback, level)}
    else
        queue[#queue + 1] = {mode = "akacross", event = buildReport(component, message, traceback, level)}
    end
    savePending()
    return true
end

local function transport()
    if net == nil then
        local ok, mod = pcall(require, 'akacross.net')
        net = (ok and type(mod) == 'table' and type(mod.request) == 'function') and mod or false
    end
    return net or nil
end

-- ---------------------------------------------------------------- capture

-- Never throws: it runs inside error handlers.
local function captureError(err, context)
    pcall(function()
        context = type(context) == "table" and context or { component = tostring(context or "unknown") }
        local component = context.component or "unknown"
        local message = tostring(err):gsub("^%s+", ""):match("^[^\n]*") or tostring(err)
        local traceback = context.traceback

        logError(component, message, traceback)

        local key = component .. "|" .. hash(message:gsub("%d+", "#"))
        if seen[key] then
            seen[key] = seen[key] + 1
            return
        end
        seen[key] = 1

        local okLog, logM = pcall(require, 'akacross.log')
        if okLog and logM.get then
            local logger = logM.get()
            if logger.record then
                logger.record('error', 'errors', '%s: %s (traceback in logs\\%s\\errors-%s.log)',
                    component, message, o.logLabel, os.date("%Y-%m-%d"))
            end
        end

        if (sentCount + #queue) >= cfg.maxPerSession then return end
        enqueue(component, message, traceback, context.level)
    end)
end

local handlerCache = {}
local function handlerFor(component)
    local handler = handlerCache[component]
    if not handler then
        handler = function(err)
            captureError(err, { component = component, traceback = debug.traceback(tostring(err), 2) })
            return tostring(err)
        end
        handlerCache[component] = handler
    end
    return handler
end

--- pcall-compatible: ok, err (the traceback goes to the log and the report).
local function safeCall(component, fn, ...)
    return xpcall(fn, handlerFor(component), ...)
end

--- lua_thread.create with a protected body; holds the creating coroutine
--- (MoonLoader unrefs through its lua_State when the thread is collected).
local function safeThread(component, fn, ...)
    local creator = coroutine.running()
    return lua_thread.create(function(...)
        local _ = creator
        safeCall(component, fn, ...)
    end, ...)
end

function M.wrap(component, fn)
    local function passthrough(ok, ...)
        if ok then return ... end
    end
    return function(...) return passthrough(safeCall(component, fn, ...)) end
end

function M.wrapSampEvents()
    local ok, sampev = pcall(require, 'samp.events')
    if not ok then return end
    for name, fn in pairs(sampev) do
        if type(fn) == "function" and name:find("^on") then
            sampev[name] = M.wrap("sampev." .. name, fn)
        end
    end
end

-- ------------------------------------------------------------- crash scan

local function scanMoonloaderLog()
    local f = io.open(o.workingDir .. "\\moonloader.log", "r")
    if not f then return end
    local size = f:seek("end")
    f:seek("set", math.max(0, size - 262144))
    local content = f:read("*a")
    f:close()
    if not content then return end
    local lastBlock = nil
    local needle = o.scriptName:gsub("%p", "%%%0") .. "%.lua"
    for line in content:gmatch("[^\n]+") do
        if line:find(needle) and line:lower():find("error") then
            lastBlock = (lastBlock and lastBlock .. "\n" or "") .. line
        elseif lastBlock and line:find("^%s") then
            lastBlock = lastBlock .. "\n" .. line
        end
    end
    if not lastBlock then return end
    local crashHash = hash(lastBlock:gsub("%d+", "#"))
    if crashHash == cfg.lastCrashHash then return end
    cfg.lastCrashHash = crashHash
    saveConfig()
    captureError(lastBlock:match("^[^\n]*"), { component = "hard-crash", traceback = lastBlock, level = "fatal" })
end

-- ------------------------------------------------------------------ pump

local function finish(id, code, err, body)
    local item = inFlight[id]
    inFlight[id] = nil
    lastResult = { code = code, err = err, when = os.date("%H:%M:%S") }
    local detail = err or body or ""
    logError("delivery", string.format("report %s -> %s%s", tostring(id):sub(1, 8),
        code == -1 and ("FAILED: " .. tostring(err)) or ("HTTP " .. code),
        (code >= 300 and detail ~= "") and (" | " .. detail) or ""))
    if not item then return end
    if code == 429 then
        -- the site is shedding load: keep it for the next session, stop for 10 min
        table.insert(queue, 1, item)
        pausedUntil = os.clock() + 600
    elseif code < 200 or code >= 500 then
        table.insert(queue, item)   -- network error or 5xx: retried
    end                             -- 2xx delivered; other 4xx refused: dropped
end

-- Called from the entry main loop; throttles itself.
function M.update()
    if not o then return end
    local now = os.clock()
    if now < nextPump then return end
    nextPump = now + 1

    integrityState() -- the first tick pays for the hashing

    for id, req in pairs(requests) do
        local state, info = req:poll()
        if state ~= 'pending' then
            requests[id] = nil
            info = info or {}
            local code = (state == 'done' and tonumber(info.code)) or -1
            finish(id, code, state ~= 'done' and tostring(info.error or 'failed') or nil, (req.body or ''):sub(1, 300))
            savePending()
        end
    end

    if #queue == 0 or now < pausedUntil or sentCount >= cfg.maxPerSession then return end
    local http = transport()
    if not http then return end
    local item = table.remove(queue, 1)
    local event = item.event
    local opts
    if item.mode == "sentry" then
        if not sentryReady() then savePending() return end  -- DSN removed since: dropped
        local eventJson = jsonEncode(event)
        local body = eventJson and buildEnvelope(event, eventJson)
        if not body then savePending() return end
        opts = { url = dsnInfo.envelopeUrl, method = "POST", body = body,
                 headers = { ["Content-Type"] = "application/x-sentry-envelope", ["X-Sentry-Auth"] = dsnInfo.auth } }
    else
        loadShared()
        if not shared.report then savePending() return end  -- opted out since: dropped
        local body = jsonEncode(event)
        if not body then savePending() return end
        opts = { url = endpoint(), method = "POST", body = body,
                 headers = { ["Content-Type"] = "application/json" } }
    end
    opts.userAgent = ("akacross-errors/%s (%s/%s)"):format(M._VERSION, o.mod, tostring(o.version or "?"))
    opts.timeout, opts.maxRetries, opts.anyStatus = 10, 1, true
    local ok, req = pcall(http.request, opts)
    if ok and req then
        inFlight[event.event_id] = item
        requests[event.event_id] = req
        sentCount = sentCount + 1
    else
        table.insert(queue, 1, item) -- no transport now; kept for next session
    end
    savePending()
end

--- In-flight reports stay in errors_pending.json and go again next session
--- (the site and Sentry both drop a repeated event id).
function M.shutdown()
    if not o then return end
    savePending()
    for id, req in pairs(requests) do
        pcall(req.cancel, req)
        requests[id] = nil
    end
end

-- ------------------------------------------------------------------ setup

--- The player's choice, for every akacross mod at once.
function M.setReporting(on)
    loadShared(true)
    shared.report = on and true or false
    if shared.report and shared.installId == "" then shared.installId = newHexId() end
    saveShared()
    if not shared.report then
        -- nothing already queued for akacross.com leaves after opting out
        local kept = {}
        for _, item in ipairs(queue) do if item.mode ~= "akacross" then kept[#kept + 1] = item end end
        queue = kept
        savePending()
    end
end

function M.isReporting()
    loadShared()
    return shared.report == true
end

--- Legacy Sentry switch (config/<mod>/errors.json "enabled"); kept for old callers.
function M.setEnabled(state)
    cfg.enabled = state and true or false
    saveConfig()
end

function M.getStats()
    local unique, total = 0, 0
    for _, count in pairs(seen) do
        unique = unique + 1
        total = total + count
    end
    local edited = integrityState()
    local m = mode()
    return {
        enabled = cfg.enabled,
        reporting = M.isReporting(),
        mode = m,
        remote = m ~= nil,
        destination = m == "sentry" and "Sentry DSN" or (m == "akacross" and "akacross.com" or nil),
        unique = unique,
        total = total,
        queued = #queue,
        sent = sentCount,
        lastResult = lastResult,
        integrity = edited.state,
        heldBack = edited.state == "modified" and not cfg.reportModified,
        modifiedCount = #(edited.own or {}) + #(edited.runtime or {})
    }
end

--- Queues a test report (bypasses dedup), sent on the next pump.
function M.sendTest()
    local m = mode()
    if not m then
        if integrityState().state == "modified" and not cfg.reportModified then
            return false, "this build's code has been edited locally - reports are held back"
        end
        return false, "error reporting is off - turn it on first"
    end
    enqueue("test", ("test report from /%s errors test (%s)"):format(o.shortName, os.date("%Y-%m-%d %H:%M:%S")), nil, "info")
    nextPump = 0
    return true
end

--- /<cmd> errors [on|off|toggle|test]; say(text) prints a line (chat or console).
function M.command(params, say, prefix)
    params = (params or ""):lower():match("^%s*(.-)%s*$")
    prefix = prefix or ("/" .. o.shortName .. " errors")
    if params == "toggle" then params = M.isReporting() and "off" or "on" end
    if params == "on" then
        M.setReporting(true)
        say("Error reports are ON for all akacross mods. Errors go to akacross.com with the mod version, "
            .. "the traceback (game folder, Windows user name and your nickname removed) and the SA-MP server name. "
            .. prefix .. " off stops it.")
    elseif params == "off" then
        M.setReporting(false)
        say("Error reports are OFF. Errors are still written to logs\\" .. o.logLabel .. "\\ on this PC.")
    elseif params == "test" then
        local ok, reason = M.sendTest()
        say(ok and ("Test report queued - '" .. prefix .. "' in a few seconds shows the result.") or ("Cannot send a test: " .. reason))
    elseif params == "" then
        local s = M.getStats()
        say(string.format("Errors this session: %d unique (%d total) | queued: %d, sent: %d | reports: %s",
            s.unique, s.total, s.queued, s.sent,
            s.destination and ("on (" .. s.destination .. ")")
            or (s.heldBack and s.reporting and "held back (edited build)" or ("off - " .. prefix .. " on to share them"))))
        if s.lastResult then
            local r = s.lastResult
            say(string.format("Last delivery (%s): %s", r.when,
                r.code == -1 and ("FAILED - " .. tostring(r.err))
                or (r.code >= 200 and r.code < 300) and ("HTTP " .. r.code .. " (accepted)")
                or ("HTTP " .. r.code)))
        end
    else
        say("USAGE: " .. prefix .. " [on|off|test]")
    end
end

--[[
    init{
        mod          the site's name for it ('autobind', 'hud', ...) - required
        version      the mod's version string
        branch       'main' / 'beta', or a function returning it
        scriptName   the entry file without .lua (moonloader.log crash scan)
        shortName    the chat command (/<shortName> errors)
        workingDir   getWorkingDirectory() by default
        settingsDir  config/<mod>/ by default (trailing slash)
        logsDir      logs/<mod>/ by default (trailing slash)
        sharedDir    config/akacross/ by default (the opt-in for every mod)
        integrity    fn -> {state = 'clean'|'modified'|'unverified', own = {}, runtime = {}}
        globals      true: also set the safeCall/captureError/safeThread globals
        legacyClient sentry_client name for the Sentry fallback
    }
]]
function M.init(opts)
    assert(type(opts) == "table" and type(opts.mod) == "string", "akacross.errors.init: mod required")
    o = {}
    for k, v in pairs(opts) do o[k] = v end
    o.workingDir = o.workingDir or (getWorkingDirectory and getWorkingDirectory()) or "."
    o.scriptName = o.scriptName or o.mod
    o.shortName = o.shortName or o.mod
    o.settingsDir = o.settingsDir or (o.workingDir .. "\\config\\" .. o.mod .. "\\")
    o.logsDir = o.logsDir or (o.workingDir .. "\\logs\\" .. o.mod .. "\\")
    o.sharedDir = o.sharedDir or (o.workingDir .. "\\config\\akacross\\")
    o.logLabel = o.logLabel or o.mod
    ensureDir(o.settingsDir)
    ensureDir(o.logsDir)

    local saved = jsonDecode(readFile(configPath()))
    if saved then
        for key, value in pairs(saved) do
            if cfg[key] ~= nil then cfg[key] = value end
        end
    else
        saveConfig()
    end
    dsnInfo = parseDsn(cfg.dsn)

    loadShared(true)

    -- reports that never made it out last session; the earlier autobind.errors
    -- saved bare Sentry events, which only go anywhere if a DSN is still set
    local pending = jsonDecode(readFile(pendingPath()))
    if pending then
        for _, item in ipairs(pending) do
            if type(item) == "table" then
                if item.mode == "akacross" or item.mode == "sentry" then
                    queue[#queue + 1] = item
                elseif item.event_id and item.exception then
                    queue[#queue + 1] = {mode = "sentry", event = item}
                end
            end
        end
    end

    if o.globals then
        _G.captureError, _G.safeCall, _G.safeThread = captureError, safeCall, safeThread
    end
    pcall(scanMoonloaderLog)
    return M
end

M.captureError = captureError
M.safeCall = safeCall
M.safeThread = safeThread

return M
