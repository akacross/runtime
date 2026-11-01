--[[
    akacross.log - leveled logging with a chat, a console and a file sink.

        off < error < warn < info < debug < trace

    The player picks one level for chat. The console (print, which MoonLoader
    writes to moonloader.log) takes the same, never less than warn. The file,
    logs/akacross.log, takes the console's lines plus info, each with the
    time, script and area; every script appends to it, flushed per line.

    One game session per file: the first script to open it in a new session
    moves the previous one to logs/akacross/<start time>.log (the newest
    KEEP_SESSIONS are kept) and writes a header; each script adds a START
    line with its version. Past SESSION_MAX the file takes only warnings and
    errors, past twice that nothing. A session is os.time() - os.clock(): the
    C runtime's clock() counts from the game's start in every Lua state.

    Lines are cleaned on the way in: CP1251 bytes become UTF-8, other control
    characters are dropped, a traceback's later lines are indented.

    An area ('capture', 'vest') raises one part of a mod without the rest;
    areas only make things louder, `off` clears them. Formatting is lazy
    (a disabled level costs one comparison), the same line from the same
    place within `repeatWindow` is counted instead of repeated, and until
    load() messages are buffered (BUFFER_MAX) and replayed against the saved
    levels.

    The entry makes the logger with `shared = true`; a module takes
    require('akacross.log').scope('capture'), which finds the shared logger
    when called (load order does not matter), or a console logger when there
    is none. Pure Lua: the sinks are injected.
]]

local M = { _VERSION = '0.4.0' }

-- ---------------------------------------------------------------------------
-- Levels
-- ---------------------------------------------------------------------------
M.OFF = 0
M.ERROR = 1
M.WARN = 2
M.INFO = 3
M.DEBUG = 4
M.TRACE = 5
M.NAMES = {[0] = 'off', 'error', 'warn', 'info', 'debug', 'trace'}

-- chat colours, one per level
M.COLORS = {
    [1] = 0xE05555, -- error
    [2] = 0xE0A040, -- warn
    [3] = 0xFFFFFF, -- info
    [4] = 0x8FD18F, -- debug
    [5] = 0x9A9A9A, -- trace
}

local ALIASES = {
    off = 0, none = 0, ['0'] = 0,
    error = 1, err = 1, ['1'] = 1,
    warn = 2, warning = 2, ['2'] = 2,
    info = 3, ['3'] = 3,
    debug = 4, ['4'] = 4,
    trace = 5, all = 5, ['5'] = 5,
}

--- A level from a name or a number; nil when it is neither.
function M.level(v)
    if type(v) == 'number' then
        v = math.floor(v)
        if v >= 0 and v <= 5 then return v end
        return nil
    end
    if type(v) ~= 'string' then return nil end
    return ALIASES[v:lower()]
end

function M.name(level) return M.NAMES[level] or tostring(level) end

-- ---------------------------------------------------------------------------
-- Areas, as the one-line string a config stores them in
-- ---------------------------------------------------------------------------
--- {capture = 4, vest = 5} -> "capture=debug,vest=trace", sorted so the
--- saved value does not churn with hash order.
function M.encodeAreas(t)
    local keys = {}
    for k in pairs(t or {}) do keys[#keys + 1] = k end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = k .. '=' .. M.name(t[k]) end
    return table.concat(parts, ',')
end

--- The inverse. Entries that do not parse are dropped (a hand-edited config
--- must not stop a mod logging).
function M.decodeAreas(s)
    local t = {}
    if type(s) ~= 'string' then return t end
    for name, lvl in s:gmatch('([%w_%.%-]+)%s*=%s*([%w]+)') do
        local level = M.level(lvl)
        if level then t[name:lower()] = level end
    end
    return t
end

-- guess(text) -> level, for a line that arrives finished (a library's `log =
-- function(msg)` hook): errors and warnings must not drop to info, and the
-- words are all there is to go on.
local ERROR_WORDS = {'error', 'failed', 'fail:', 'cannot', 'could not', 'unreadable', 'crash',
                     'attempt to', 'stack traceback'}
local WARN_WORDS = {'warn', 'missing', 'unavailable', 'not available', 'invalid', 'unknown',
                    'skipp', 'refus', 'stale', 'unverified', 'timed out', 'retry',
                    'not supported', 'did not', 'note:', 'disabled'}
function M.guess(text)
    local t = tostring(text):lower()
    for _, w in ipairs(ERROR_WORDS) do if t:find(w, 1, true) then return M.ERROR end end
    for _, w in ipairs(WARN_WORDS) do if t:find(w, 1, true) then return M.WARN end end
    return M.INFO
end

local function stripTags(s)
    if not s:find('{', 1, true) then return s end
    return (s:gsub('{%x%x%x%x%x%x}', ''))
end

-- ---------------------------------------------------------------------------
-- Text for the file: UTF-8, no stray control characters
-- ---------------------------------------------------------------------------
local function utf8char(cp)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64) end
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

-- CP1251 0x80-0xBF; 0xC0-0xFF is U+0410-U+044F in order. 0x98 is unassigned.
local CP1251 = {}
do
    local high = {
        0x0402, 0x0403, 0x201A, 0x0453, 0x201E, 0x2026, 0x2020, 0x2021,
        0x20AC, 0x2030, 0x0409, 0x2039, 0x040A, 0x040C, 0x040B, 0x040F,
        0x0452, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0xFFFD, 0x2122, 0x0459, 0x203A, 0x045A, 0x045C, 0x045B, 0x045F,
        0x00A0, 0x040E, 0x045E, 0x0408, 0x00A4, 0x0490, 0x00A6, 0x00A7,
        0x0401, 0x00A9, 0x0404, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x0407,
        0x00B0, 0x00B1, 0x0406, 0x0456, 0x0491, 0x00B5, 0x00B6, 0x00B7,
        0x0451, 0x2116, 0x0454, 0x00BB, 0x0458, 0x0405, 0x0455, 0x0457,
    }
    for i, cp in ipairs(high) do CP1251[0x7F + i] = utf8char(cp) end
    for b = 0xC0, 0xFF do CP1251[b] = utf8char(0x0410 + b - 0xC0) end
end

-- SA-MP text is CP1251; the file is UTF-8. Walked a sequence at a time (one
-- line can mix both): valid UTF-8 is kept, any other high byte is CP1251.
local function toUtf8(s)
    if not s:find('[\128-\255]') then return s end
    local out, i, n, run = {}, 1, #s, 1
    while i <= n do
        local c = s:byte(i)
        if c < 0x80 then
            i = i + 1
        else
            local len = (c >= 0xC2 and c < 0xE0) and 2 or (c >= 0xE0 and c < 0xF0) and 3
                     or (c >= 0xF0 and c < 0xF5) and 4 or 0
            local valid = len > 0 and i + len - 1 <= n
            for j = i + 1, valid and (i + len - 1) or 0 do
                local b = s:byte(j)
                if b < 0x80 or b > 0xBF then valid = false; break end
            end
            if valid then
                i = i + len
            else
                out[#out + 1] = s:sub(run, i - 1)
                out[#out + 1] = CP1251[c]
                i = i + 1
                run = i
            end
        end
    end
    out[#out + 1] = s:sub(run)
    return table.concat(out)
end

--- A message as the file keeps it: UTF-8, newlines as \n (no trailing
--- ones), every other control character but tab dropped.
function M.clean(s)
    s = toUtf8(tostring(s))
    if s:find('%c') then
        s = s:gsub('\r\n?', '\n'):gsub('[%z\1-\8\11-\31\127]', ''):gsub('%s+$', '')
    end
    return s
end

-- ---------------------------------------------------------------------------
-- Logger
-- ---------------------------------------------------------------------------
local BUFFER_MAX = 200
local REPEAT_KEYS_MAX = 256
M.FILE_NAME = 'akacross.log'
M.KEEP_SESSIONS = 30               -- earlier sessions kept in logs\akacross\
M.SESSION_MAX = 8 * 1024 * 1024    -- warnings and errors only past this; nothing past twice it
local SESSION_SLACK = 3            -- seconds two scripts' idea of the start may differ by
local SIZE_CHECK_EVERY = 64        -- lines a logger writes between looks at the file's size
local NAME_WIDTH = 12              -- the script column; longer names push the line over

-- Natives as ordinary globals, not rawget(_G, ...): moondev hands scripts
-- their API through the chunk's environment.
local function native(name)
    if name == 'getWorkingDirectory' then return getWorkingDirectory end
    if name == 'thisScript' then return thisScript end
    if name == 'createDirectory' then return createDirectory end
end

--- Where the shared file goes in MoonLoader, or nil outside it.
function M.defaultFilePath()
    local wd = native('getWorkingDirectory')
    if type(wd) ~= 'function' then return nil end
    local ok, dir = pcall(wd)
    if not ok or type(dir) ~= 'string' then return nil end
    return dir .. '\\logs\\' .. M.FILE_NAME
end

-- Per path, for this script: the file checked to be this session's, and the
-- START line written (the fallback and the shared logger may both open it).
local sessionChecked, announced = {}, {}

-- A field of thisScript(), a userdata in MoonLoader: indexed under pcall.
local function scriptField(key)
    local ts = native('thisScript')
    if type(ts) ~= 'function' then return nil end
    local ok, v = pcall(function() return ts()[key] end)
    if ok and type(v) == 'string' and v ~= '' then return v end
    return nil
end

local function scriptName() return scriptField('name') end

-- ---------------------------------------------------------------------------
-- The session: this game's file, and the earlier ones in logs\akacross\
-- ---------------------------------------------------------------------------
--- When this game started, the same in every script's Lua state (see the
--- header).
function M.sessionId()
    return math.floor(os.time() - os.clock())
end

-- exists, first line ('' for an empty file)
local function readFirst(open, path)
    local f = open(path, 'rb')
    if not f then return false end
    local ok, line = pcall(f.read, f, '*l')
    pcall(f.close, f)
    return true, ok and line or ''
end

-- "2026-10-08 22:30:23" anywhere in a header as "2026-10-08_22-30-23", the
-- name its session is kept under.
local function stampOf(line)
    local y, mo, d, h, mi, s = tostring(line or ''):match('(%d%d%d%d)%-(%d%d)%-(%d%d)[ _T](%d%d)[:%-](%d%d)[:%-](%d%d)')
    if y then return ('%s-%s-%s_%s-%s-%s'):format(y, mo, d, h, mi, s) end
end
local STAMPED = '^%d%d%d%d%-%d%d%-%d%d_%d%d%-%d%d%-%d%d.*%.log$'

-- Moved aside whole. Windows will not rename a file another handle has open,
-- so a failed rename is a copy and the caller starts the original over.
local function moveAside(fs, open, from, to)
    if fs.rename(from, to) then return true end
    local src = open(from, 'rb')
    if not src then return false end
    local ok, data = pcall(src.read, src, '*a')
    pcall(src.close, src)
    if not ok or not data then return false end
    local dst = open(to, 'wb')
    if not dst then return false end
    local wrote = pcall(dst.write, dst, data)
    pcall(dst.close, dst)
    return wrote
end

local function freeName(open, dir, sep, stamp)
    local target, n = dir .. sep .. stamp .. '.log', 1
    while true do
        local f = open(target, 'rb')
        if not f then return target end
        pcall(f.close, f)
        n = n + 1
        target = ('%s%s%s_%d.log'):format(dir, sep, stamp, n)
    end
end

local function prune(fs, dir, sep, keep)
    local names = {}
    for _, name in ipairs(fs.list(dir) or {}) do
        if name:match(STAMPED) then names[#names + 1] = name end
    end
    table.sort(names)   -- the stamp sorts by time
    for i = 1, #names - keep do fs.remove(dir .. sep .. names[i]) end
end

-- `name`: the file's, without .log ('akacross'); `kept`: earlier sessions are
local function header(id, name, kept)
    -- the legend lines up with fileLine's columns
    return ('==== %s log - game session started %s (session %d) ====\r\n%s\r\n\r\n'
        .. '%-8s  %-' .. NAME_WIDTH .. 's  %-5s  %s\r\n')
        :format(name, os.date('%Y-%m-%d %H:%M:%S', id), id,
            kept and ('One file per game session; earlier sessions are in logs\\%s\\.'):format(name)
                or 'One file per game session; it starts over at every launch.',
            'time', 'script', 'level', 'area: message')
end

-- Make `path` this session's file. A header already naming this session means
-- nothing to do; otherwise the previous session (and an akacross.old.log) is
-- moved to <dir>/<its start>.log, the header written, and sessions past
-- `keep` removed; `keep` 0 keeps none and makes no folder. Returns a warning
-- to show, or nil.
local function beginSession(path, o)
    local id = o.session or M.sessionId()
    local exists, first = readFirst(o.open, path)
    local was = exists and tonumber(first:match('%(session (%d+)%)'))
    if was and math.abs(was - id) <= SESSION_SLACK then return nil end

    local sep = path:match('[/\\]') or '\\'
    local dir = path:gsub('%.log$', '')
    local name = dir:match('([^/\\]+)$') or 'akacross'
    if o.keep == 0 then
        local f = o.open(path, 'wb')
        if f then
            pcall(f.write, f, header(id, name, false))
            pcall(f.close, f)
        end
        return nil
    end
    pcall(o.fs.mkdir, dir)
    local warning
    if exists and first ~= '' then
        local to = freeName(o.open, dir, sep, stampOf(first) or (os.date('%Y-%m-%d_%H-%M-%S') .. '_unknown'))
        if not moveAside(o.fs, o.open, path, to) then
            warning = ('log: could not keep the last session\'s log as %s; starting over'):format(to)
        end
    end
    local legacy = dir .. '.old.log'
    local hadLegacy, legacyFirst = readFirst(o.open, legacy)
    if hadLegacy then
        local to = freeName(o.open, dir, sep, stampOf(legacyFirst) or 'old')
        if moveAside(o.fs, o.open, legacy, to) then pcall(o.fs.remove, legacy) end
    end

    local f = o.open(path, 'wb')
    if f then
        pcall(f.write, f, header(id, name, true))
        pcall(f.close, f)
    end
    pcall(prune, o.fs, dir, sep, o.keep or M.KEEP_SESSIONS)
    return warning
end

-- The real filesystem, for a logger not handed one. createDirectory only
-- inside MoonLoader: the tests never touch the disk by accident.
local function listDir(dir)
    local ok, lfs = pcall(require, 'lfs')
    if not ok or type(lfs) ~= 'table' then return nil end
    local names = {}
    local listed = pcall(function() for name in lfs.dir(dir) do names[#names + 1] = name end end)
    return listed and names or nil
end
local REAL_FS = {
    rename = function(a, b) return os.rename(a, b) end,
    remove = function(p) return os.remove(p) end,
    mkdir = function(dir)
        local mk = native('createDirectory')
        if type(mk) == 'function' then mk(dir) end
    end,
    list = listDir,
}

--[[
    new{...}

      chat(text, level)   the chat sink; nil means no chat
      console(text)       the console sink; defaults to print
      level               default M.OFF - nothing in chat until asked for
      consoleFloor        default M.WARN - the console always takes this much
      onChange(logger)    called after set/setArea/toggle/off/command, so the
                          mod can save state()
      now()               clock for repeat folding; defaults to os.clock
      repeatWindow        seconds; default 5, 0 disables folding
      buffer              default true - hold messages until load()
      shared              make this THE logger of the script, the one
                          M.scope() and M.get() hand out
      file                path of the log file; true for logs/akacross.log,
                          false for none. Default: on for a shared logger
                          inside MoonLoader, off otherwise
      fileFloor           default M.INFO - the file always takes this much
      name                script name on each file line; default thisScript()
      version             on the START line; default thisScript().version
      openFile(path, mode) defaults to io.open; the tests inject one
      fs                  {rename, remove, mkdir, list} for the session files;
                          the tests inject one
      session             this game session's id; default M.sessionId()
      keepSessions, sessionMax   default M.KEEP_SESSIONS, M.SESSION_MAX
]]
local pendingAreas = {}   -- scopes made through M.scope before any logger

function M.new(opts)
    opts = opts or {}
    local self = {
        level = M.level(opts.level) or M.OFF,
        areas = {},          -- area name -> level it is raised to
        known = {},          -- name -> true, every scope ever made
    }
    local floor = M.level(opts.consoleFloor) or M.WARN

    -- A local, not a field: function fields are wrapped for colon calls, and
    -- the wrapper would drop the logger.
    local onChange = opts.onChange
    local chatSink = opts.chat
    -- print looked up when used, so a later replacement still hears it.
    local consoleSink = opts.console or function(s) print(s) end
    local now = opts.now or os.clock
    local window = opts.repeatWindow or 5
    local buffered = (opts.buffer ~= false) and {} or nil
    local repeats, repeatCount = {}, 0

    local filePath = opts.file
    if filePath == true or (filePath == nil and opts.shared) then filePath = M.defaultFilePath() end
    if type(filePath) ~= 'string' then filePath = nil end
    local fileFloor = M.level(opts.fileFloor) or M.INFO
    local openFile = opts.openFile or io.open
    local fs = {}
    for k, v in pairs(REAL_FS) do fs[k] = (opts.fs and opts.fs[k]) or v end
    local sessionMax = opts.sessionMax or M.SESSION_MAX
    local fileName = opts.name
    local fileHandle          -- opened on the first line
    local fileCeil = M.TRACE  -- lowered once this session's file is too big
    local sinceSizeCheck = 0
    self.filePath = filePath

    -- One line: "22:30:24  autobind      DEBUG  area: text", later lines of
    -- a multi-line text indented to where the text starts.
    local function fileLine(label, cat, text)
        local head = ('%s  %-' .. NAME_WIDTH .. 's  %-5s  '):format(os.date('%H:%M:%S'), fileName, label)
        text = M.clean((cat and (cat .. ': ') or '') .. stripTags(tostring(text)))
        if text == '' then return (head:gsub('%s+$', '')) .. '\r\n' end
        if text:find('\n', 1, true) then
            text = text:gsub('\n', '\r\n' .. (' '):rep(#head))
        end
        return head .. text .. '\r\n'
    end

    -- Open, making it this session's file first if no script has. A failure
    -- turns the file off for this logger, said once on the console.
    local function openLog()
        if fileHandle then return fileHandle end
        if not filePath then return nil end
        local dir = filePath:match('^(.*)[/\\]')
        if dir then pcall(fs.mkdir, dir) end
        if not sessionChecked[filePath] then
            sessionChecked[filePath] = true
            local ok, warning = pcall(beginSession, filePath, {
                open = openFile, fs = fs, session = opts.session, keep = opts.keepSessions,
            })
            if not ok then warning = 'log: ' .. tostring(warning) end
            if warning then pcall(consoleSink, '[WARN] ' .. warning) end
        end
        local f, err = openFile(filePath, 'ab')
        if not f then
            filePath, self.filePath = nil, nil
            pcall(consoleSink, '[WARN] log: cannot write ' .. tostring(M.FILE_NAME) .. ': ' .. tostring(err))
            return nil
        end
        fileHandle = f
        fileName = fileName or scriptName() or 'unknown'
        if not announced[filePath] then
            announced[filePath] = true
            local version = opts.version or scriptField('version')
            pcall(function()
                f:write(fileLine('START', nil, version and ('version ' .. version) or ''))
                f:flush()
            end)
        end
        return f
    end

    -- Now and then, the file's size (each script checks its own handle).
    local function sizeCheck(f)
        sinceSizeCheck = sinceSizeCheck + 1
        if sinceSizeCheck < SIZE_CHECK_EVERY then return end
        sinceSizeCheck = 0
        local ok, size = pcall(f.seek, f, 'end')
        if not ok or type(size) ~= 'number' then return end
        local ceil, why = fileCeil, nil
        if size > 2 * sessionMax then
            ceil, why = M.OFF, 'nothing more from this script until the next session'
        elseif size > sessionMax then
            ceil, why = M.WARN, 'only warnings and errors from this script until the next session'
        end
        if ceil < fileCeil then
            fileCeil = ceil
            pcall(function()
                f:write(fileLine('WARN', 'log', ('this session\'s log is past %d MB - %s'):format(
                    math.floor(size / 1048576), why)))
                f:flush()
            end)
        end
    end

    local function fileWrite(level, cat, text)
        if level > fileCeil then return end
        local f = openLog()
        if not f then return end
        local ok = pcall(function()
            f:write(fileLine(M.NAMES[level]:upper(), cat, text))
            f:flush()
        end)
        if not ok then fileHandle = nil; return end
        sizeCheck(f)
    end

    -- Every function works as log.warn(...) or log:warn(...): a colon call's
    -- table is dropped.
    local function method(t, fn)
        return function(a, ...)
            if a == t then return fn(...) end
            return fn(a, ...)
        end
    end

    -- What each sink takes for one area: chat the level (an area only raises
    -- it), the console the same but never below its floor, the file the same
    -- as the console but never below its own.
    local function levels(cat)
        local chat = self.level
        local raised = cat and self.areas[cat]
        if raised and raised > chat then chat = raised end
        local console = chat > floor and chat or floor
        local file = 0
        if filePath then file = console > fileFloor and console or fileFloor end
        if not chatSink then chat = 0 end
        return chat, console, file
    end

    -- Would a message at `level` in `cat` reach any sink right now?
    local function isEnabled(level, cat)
        if buffered then return true end
        local chat, console, file = levels(cat)
        return level <= chat or level <= console or level <= file
    end

    local function format(fmt, ...)
        if select('#', ...) == 0 then return tostring(fmt) end
        local ok, s = pcall(string.format, fmt, ...)
        if ok then return s end
        -- a bad format string must not lose the message
        local parts = {tostring(fmt)}
        for i = 1, select('#', ...) do parts[#parts + 1] = tostring((select(i, ...))) end
        return table.concat(parts, ' ')
    end

    -- Folded repeats: false to swallow, or the text to emit (with the skipped
    -- count).
    local function fold(level, cat, text)
        if window <= 0 then return text end
        local key = level .. '\0' .. (cat or '') .. '\0' .. text
        local t = now()
        local r = repeats[key]
        if r and t - r.at < window then
            r.skipped = r.skipped + 1
            return false
        end
        local skipped = r and r.skipped or 0
        if not r then
            if repeatCount >= REPEAT_KEYS_MAX then repeats, repeatCount = {}, 0 end
            repeatCount = repeatCount + 1
            r = {}
            repeats[key] = r
        end
        r.at, r.skipped = t, 0
        if skipped > 0 then
            return ('%s (repeated %d more time%s)'):format(text, skipped, skipped == 1 and '' or 's')
        end
        return text
    end

    local function emit(level, cat, text)
        local chat, console, file = levels(cat)
        if level > chat and level > console and level > file then return end
        text = fold(level, cat, text)
        if not text then return end
        local head = cat and (cat .. ': ') or ''
        if level <= console then
            pcall(consoleSink, ('[%s] %s%s'):format(M.NAMES[level]:upper(), head, stripTags(text)))
        end
        if level <= file then fileWrite(level, cat, text) end
        if level <= chat then
            pcall(chatSink, ('{%06x}%s{FFFFFF} %s%s'):format(M.COLORS[level], M.NAMES[level], head, text), level)
        end
    end

    local function write(level, cat, fmt, ...)
        if buffered then
            if #buffered < BUFFER_MAX then
                buffered[#buffered + 1] = {level, cat, format(fmt, ...)}
            end
            return
        end
        local chat, console, file = levels(cat)
        if level > chat and level > console and level > file then return end
        emit(level, cat, format(fmt, ...))
    end

    --- A logger for one part of the mod. Methods are plain functions
    --- (L.warn(...), not L:warn(...)), so they can be passed as callbacks.
    function self.scope(cat)
        if cat then
            cat = tostring(cat):lower()
            self.known[cat] = true
        end
        local L = {category = cat}
        for level = 1, 5 do
            L[M.NAMES[level]] = function(fmt, ...) return write(level, cat, fmt, ...) end
        end
        --- L.log(level, fmt, ...) for a level chosen at run time
        function L.log(level, fmt, ...)
            level = M.level(level)
            if level and level > 0 then return write(level, cat, fmt, ...) end
        end
        --- L.line(text): one finished line, level guessed from its words and
        --- a leading "[TAG] " or "akacross.<lib>: " dropped. For `log = print`
        --- style hooks.
        function L.line(text)
            text = tostring(text):gsub('^%[[%w_%-%. ]+%]%s*', '')
            -- a library that names itself ("akacross.claims: ..."): the area says it
            text = text:gsub('^akacross%.[%w_]+:%s*', '')
            return write(M.guess(text), cat, '%s', text)
        end
        --- Would L.<level>(...) print anything right now? For guarding work
        --- that only exists to build a message.
        function L.enabled(level) return isEnabled(M.level(level) or 0, cat) end
        for k, v in pairs(L) do
            if type(v) == 'function' then L[k] = method(L, v) end
        end
        return L
    end

    -- The root scope's functions live on the logger itself.
    local root = self.scope(nil)
    for k, v in pairs(root) do if k ~= 'category' then self[k] = v end end

    -- A failing save is reported: the player's new level would be gone after
    -- a restart.
    local function changed()
        if not onChange then return end
        local ok, err = pcall(onChange, self)
        if not ok then pcall(consoleSink, '[ERROR] log: saving the level failed: ' .. tostring(err)) end
    end

    -- load{level =, areas =}: apply saved state without onChange. The first
    -- call flushes the buffer, judged against this state.
    function self.load(state)
        state = state or {}
        self.level = M.level(state.level) or self.level
        if state.areas ~= nil then
            self.areas = type(state.areas) == 'string' and M.decodeAreas(state.areas) or state.areas
        end
        if buffered then
            local pending = buffered
            buffered = nil
            -- The START line goes in even when nothing else does.
            openLog()
            for _, m in ipairs(pending) do
                if m[4] then
                    if filePath then fileWrite(m[1], m[2], m[3]) end
                else
                    emit(m[1], m[2], m[3])
                end
            end
        end
        return self
    end

    --- set(level) -> true, or false and why
    function self.set(level)
        local lv = M.level(level)
        if not lv then return false, ('unknown level %q'):format(tostring(level)) end
        self.level = lv
        changed()
        return true
    end

    --- setArea(name, level) - raise one area; nil puts it back
    function self.setArea(area, level)
        area = tostring(area):lower()
        if level == nil then
            self.areas[area] = nil
        else
            local lv = M.level(level)
            if not lv then return false, ('unknown level %q'):format(tostring(level)) end
            self.areas[area] = lv > 0 and lv or nil
        end
        changed()
        return true
    end

    --- toggle(name) -> true when the area is now showing debug, false when off
    function self.toggle(area)
        area = tostring(area):lower()
        local on = not self.areas[area]
        self.setArea(area, on and M.DEBUG or nil)
        return on
    end

    --- Everything off: the level, and every area.
    function self.off()
        self.level, self.areas = M.OFF, {}
        changed()
    end

    --- {level =, areas = "capture=debug,..."} - the saveable state
    function self.state()
        return {level = self.level, areas = M.encodeAreas(self.areas)}
    end

    -- record(level, area, fmt, ...): the file only, for a line whose caller
    -- already told the player.
    function self.record(level, cat, fmt, ...)
        level = M.level(level)
        if not level or level == 0 or not filePath then return end
        cat = cat and tostring(cat):lower() or nil
        local text = format(fmt, ...)
        if buffered then
            if #buffered < BUFFER_MAX then buffered[#buffered + 1] = {level, cat, text, true} end
            return
        end
        fileWrite(level, cat, text)
    end

    --- Close the file; the next line written opens it again.
    function self.close()
        if fileHandle then pcall(fileHandle.close, fileHandle); fileHandle = nil end
    end

    --- Sorted list of every area a scope was made for.
    function self.knownAreas()
        local list = {}
        for k in pairs(self.known) do list[#list + 1] = k end
        table.sort(list)
        return list
    end

    --[[
        command(args, usage) -> lines, for any mod to mount under its own
        name; `usage` is how it is typed (e.g. "/ab log").

            (nothing)      what is showing, and how to change it
            <level>        show that level and above in chat
            off            nothing in chat, every area off
            <area>         toggle one area's debug lines
            <area> <level> raise one area to a chosen level (or `off`)

        reply(args, usage, send) runs it and shows the lines; `send(line)`
        defaults to chat under the script's name, or the console before SA-MP
        is up.
    ]]
    function self.reply(args, usage, send)
        send = send or function(line)
            local chat = rawget(_G, 'sampAddChatMessage') or sampAddChatMessage
            local up = rawget(_G, 'isSampAvailable') or isSampAvailable
            if type(chat) == 'function' and type(up) == 'function' and up() then
                chat(('{9A9A9A}[%s]{FFFFFF} %s'):format(fileName or scriptName() or 'log', line), -1)
            else
                print(line)
            end
        end
        for _, line in ipairs(self.command(args, usage)) do pcall(send, line) end
    end

    function self.command(args, usage)
        usage = usage or 'log'
        local a, b = tostring(args or ''):lower():match('^%s*(%S*)%s*(%S*)')
        local out = {}
        local function add(s) out[#out + 1] = s end
        local levelsList = 'off, error, warn, info, debug, trace'
        local function areasLine()
            local known = self.knownAreas()
            if #known > 0 then add('Areas: ' .. table.concat(known, ', ')) end
        end

        if a == '' then
            if self.level == M.OFF then
                add('Nothing in chat. Errors and warnings still go to moonloader.log.')
            else
                add(('Showing %s and above in chat.'):format(M.name(self.level)))
            end
            if filePath then
                local _, _, fileLevel = levels(nil)
                add(('Also written to logs\\%s (%s and above), one game session per file; earlier ones in logs\\%s\\.')
                    :format(M.FILE_NAME, M.name(fileLevel), (M.FILE_NAME:gsub('%.log$', ''))))
            end
            local on = {}
            for _, area in ipairs(self.knownAreas()) do
                if self.areas[area] then on[#on + 1] = area end
            end
            for area in pairs(self.areas) do
                if not self.known[area] then on[#on + 1] = area end
            end
            if #on > 0 then add('Also showing everything from: ' .. table.concat(on, ', ')) end
            add(('%s <%s>  |  %s <area> to toggle one'):format(usage, levelsList:gsub(', ', '|'), usage))
            areasLine()
            return out
        end

        if a == 'off' and b == '' then
            self.off()
            add('Logging off. Errors and warnings still go to moonloader.log.')
            return out
        end

        if M.level(a) and b == '' then
            self.set(a)
            add(('Showing %s and above in chat.'):format(M.name(self.level)))
            return out
        end

        if self.known[a] or self.areas[a] then
            if b == '' then
                local on = self.toggle(a)
                add(on and ('%s: on'):format(a) or ('%s: off'):format(a))
            else
                local ok, err = self.setArea(a, b)
                if ok then
                    add(self.areas[a] and ('%s: %s and above'):format(a, M.name(self.areas[a])) or ('%s: off'):format(a))
                else
                    add(err .. ' - use ' .. levelsList)
                end
            end
            return out
        end

        add(('Unknown "%s". Levels: %s.'):format(a, levelsList))
        areasLine()
        return out
    end

    for k, v in pairs(self) do
        if type(v) == 'function' then self[k] = method(self, v) end
    end
    if opts.shared then
        M.shared = self
        for cat in pairs(pendingAreas) do self.known[cat] = true end
    end
    -- Unbuffered: open now, so the file has this script's START line.
    if filePath and not buffered then openLog() end
    return self
end

-- ---------------------------------------------------------------------------
-- The script's shared logger, and scopes that find it on their own
-- ---------------------------------------------------------------------------
local fallback

--[[
    Saved levels for mods without a config field for them: setup() keeps them
    in config\akacross\log.txt, a line per script:

        <script>\t<level>\t<areas>

    Read when the logger is made; on a change this script's line is rewritten
    (re-reading the file first: scripts share it).
]]
M.STATE_FILE = 'log.txt'

function M.statePath()
    local wd = native('getWorkingDirectory')
    if type(wd) ~= 'function' then return nil end
    local ok, dir = pcall(wd)
    if not ok or type(dir) ~= 'string' then return nil end
    return dir .. '\\config\\akacross\\' .. M.STATE_FILE
end

local function readStates(path, open)
    local states, order = {}, {}
    local f = path and open(path, 'rb')
    if not f then return states, order end
    for line in (f:read('*a') or ''):gmatch('[^\r\n]+') do
        local name, level, areas = line:match('^([^\t]+)\t([^\t]*)\t?(.*)$')
        if name then
            if not states[name] then order[#order + 1] = name end
            states[name] = {level = level, areas = areas}
        end
    end
    f:close()
    return states, order
end

local function writeState(path, open, name, state)
    local states, order = readStates(path, open)
    if not states[name] then order[#order + 1] = name end
    states[name] = {level = M.name(state.level), areas = state.areas or ''}
    local dir = path:match('^(.*)[/\\]')
    local mk = native('createDirectory')
    if dir and type(mk) == 'function' then pcall(mk, dir) end
    local f, err = open(path, 'wb')
    if not f then return false, err end
    for _, n in ipairs(order) do
        f:write(('%s\t%s\t%s\r\n'):format(n, states[n].level, states[n].areas))
    end
    f:close()
    return true
end

--[[
    setup{name =, chat =, level =, ...} -> the script's shared logger, made
    the first time and handed back after that. For a mod without saved
    logging settings of its own (all but autobind): no startup buffer; chat
    defaults to SA-MP's under the script's name; level and areas load from
    and save to config\akacross\log.txt (`state = false` to opt out, or a
    path). `formerly = 'OldName'`: a renamed script loads its old line once.
    Any new() option passes through; `shared` is implied.
]]
function M.setup(opts)
    if M.shared then return M.shared end
    local o = {}
    for k, v in pairs(opts or {}) do o[k] = v end
    o.shared = true
    if o.buffer == nil then o.buffer = false end
    local name = o.name or scriptName()
    o.name = name
    if o.chat == nil then
        o.chat = function(text)
            local chat = rawget(_G, 'sampAddChatMessage') or sampAddChatMessage
            local up = rawget(_G, 'isSampAvailable') or isSampAvailable
            if type(chat) == 'function' and type(up) == 'function' and up() then
                chat(('{9A9A9A}[%s]{FFFFFF} %s'):format(name or 'log', text), -1)
            end
        end
    end
    local path = o.state
    if path == nil or path == true then path = M.statePath() end
    if path == false or not name then path = nil end
    local open = o.openFile or io.open
    if path then
        local userChange = o.onChange
        o.onChange = function(lg)
            local ok, err = writeState(path, open, name, lg.state())
            if userChange then userChange(lg) end
            if not ok then error('cannot save ' .. tostring(path) .. ': ' .. tostring(err)) end
        end
    end
    local lg = M.new(o)
    if path then
        local states = readStates(path, open)
        local saved = states[name]
        local carried = not saved and o.formerly and states[o.formerly]
        saved = saved or carried
        if saved then lg.load{level = saved.level, areas = saved.areas} end
        if carried then pcall(writeState, path, open, name, lg.state()) end
    end
    lg.statePath = path
    return lg
end

-- The shared logger, or a logger at the defaults when the script has none
-- (yet). Libraries log through here before the entry's setup(), and a mod that
-- stops in its repair stage never gets there, so the fallback writes the file
-- too, inside MoonLoader.
function M.get()
    if M.shared then return M.shared end
    if not fallback then fallback = M.new{buffer = false, file = true} end
    return fallback
end

-- scope(category) -> the same surface as logger.scope(), bound late: every call
-- resolves the shared logger again, so a module can take its scope at load.
function M.scope(cat)
    if cat then
        cat = tostring(cat):lower()
        pendingAreas[cat] = true
        if M.shared then M.shared.known[cat] = true end
    end
    local bound, boundTo
    local function target()
        local lg = M.get()
        if lg ~= boundTo then bound, boundTo = lg.scope(cat), lg end
        return bound
    end
    local L = {category = cat}
    for _, name in ipairs({'error', 'warn', 'info', 'debug', 'trace', 'log', 'line', 'enabled'}) do
        L[name] = function(a, ...)
            if a == L then return target()[name](...) end
            return target()[name](a, ...)
        end
    end
    return L
end

return M
