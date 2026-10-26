-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.bass - which BASS SA-MP runs, and an opt-in upgrade of it.

    samp.dll imports BASS.dll statically (loaded before any script, for the
    whole session). Stock SA-MP ships 2.4.7.0; radio's HLS and WebM add-ons
    want 2.4.13+. An upgrade replaces the file for the NEXT launch:

        status(source) -> {loaded, file, source, backup, pending, outdated, ...}
            `loaded` is the version the game runs (BASS_GetVersion); `file`
            the bass.dll on disk now; `source` what an upgrade would install.
            File versions come from the version resource, never by loading
            (Windows hands back the loaded bass.dll for any file of that name).
        install(source, sha256) -> ok, message
            Hash-checks `source`, copies it beside bass.dll, renames the
            loaded file to bass.dll.bak (a loaded DLL can be renamed, not
            overwritten) and moves the copy in. The stock backup is never
            overwritten.
        restore() -> ok, message
            Puts bass.dll.bak back (for the next launch too).

    Opt-in only (radio: a notice, Settings, /radio bass). Versions are BASS's
    0xAABBCCDD = A.B.C.D.
]]
local M = {_VERSION = '0.1.1'}

M.MINIMUM = 0x02041100   -- 2.4.17.0: what radio's add-ons and stream fixes want

-- Injectable for tests: file and loader access.
local env = {}
function M._setEnv(e) env = e or {} end

local function gameDir()
    if env.gameDir then return env.gameDir end
    return type(getGameDirectory) == 'function' and getGameDirectory() or '.'
end

local function readFile(path)
    if env.read then return env.read(path) end
    local f = io.open(path, 'rb'); if not f then return nil end
    local data = f:read('*a'); f:close(); return data
end

local function exists(path)
    if env.exists then return env.exists(path) end
    local f = io.open(path, 'rb'); if f then f:close(); return true end
    return false
end

local function rename(from, to)
    if env.rename then return env.rename(from, to) end
    return os.rename(from, to)
end

local function remove(path)
    if env.remove then return env.remove(path) end
    return os.remove(path)
end

local function writeFile(path, data)
    if env.write then return env.write(path, data) end
    local f, err = io.open(path, 'wb'); if not f then return nil, err end
    f:write(data); f:close(); return true
end

local function sha256(data)
    if env.sha256 then return env.sha256(data) end
    local ok, hash = pcall(require, 'akacross.hash')
    if not ok or type(hash) ~= 'table' or type(hash.sha256) ~= 'function' then return nil end
    return hash.sha256(data)
end

--- format(v) -> "2.4.7.0" (nil for nil).
function M.format(v)
    if not v then return nil end
    return ('%d.%d.%d.%d'):format(math.floor(v / 16777216) % 256, math.floor(v / 65536) % 256,
        math.floor(v / 256) % 256, v % 256)
end

--- fileVersion(data) -> v | nil: the FileVersion of a PE file's version resource.
function M.fileVersion(data)
    if type(data) ~= 'string' then return nil end
    local at = data:find('\189\4\239\254', 1, true)   -- VS_FIXEDFILEINFO signature 0xFEEF04BD
    if not at then return nil end
    local function u16(o) local a, b = data:byte(o, o + 1); return a and b and a + b * 256 end
    -- dwFileVersionMS = (major << 16) | minor, dwFileVersionLS = (build << 16) | revision
    local msLow, msHigh, lsLow, lsHigh = u16(at + 8), u16(at + 10), u16(at + 12), u16(at + 14)
    if not (msLow and msHigh and lsLow and lsHigh) then return nil end
    return msHigh * 16777216 + msLow * 65536 + lsHigh * 256 + lsLow
end

--- loadedVersion() -> v | nil: BASS_GetVersion of the bass.dll the game loaded.
function M.loadedVersion()
    if env.loadedVersion then return env.loadedVersion() end
    local ok, v = pcall(function()
        local ffi = require('ffi')
        pcall(ffi.cdef, 'unsigned int __stdcall BASS_GetVersion(void);')
        return tonumber(ffi.load(gameDir() .. '\\bass.dll').BASS_GetVersion())
    end)
    return ok and v or nil
end

function M.paths()
    local dir = gameDir()
    return {dll = dir .. '\\bass.dll', backup = dir .. '\\bass.dll.bak', staged = dir .. '\\bass.dll.new'}
end

--- status(source) -> table (see the header).
function M.status(source)
    local p = M.paths()
    local loaded = M.loadedVersion()
    local file = M.fileVersion(readFile(p.dll))
    local available = source and M.fileVersion(readFile(source)) or nil
    return {
        loaded = loaded, file = file, source = available,
        backup = exists(p.backup) and M.fileVersion(readFile(p.backup)) or nil,
        pending = loaded ~= nil and file ~= nil and file ~= loaded,   -- takes effect on the next launch
        outdated = loaded ~= nil and loaded < M.MINIMUM,
        upgradable = available ~= nil and (file or 0) < available,
    }
end

--- install(source, expectedSha256) -> ok, message. For the next launch.
function M.install(source, expected)
    local p = M.paths()
    local data = readFile(source)
    if not data then return false, 'the new bass.dll is missing: ' .. tostring(source) end
    local v = M.fileVersion(data)
    if not v or math.floor(v / 65536) ~= 0x0204 then return false, 'that file is not a BASS 2.4 bass.dll' end
    if expected then
        local got = sha256(data)
        if not got then return false, 'cannot check the file (no SHA-256)' end
        if got:lower() ~= expected:lower() then return false, 'the new bass.dll does not match its release hash' end
    end
    remove(p.staged)
    local ok, err = writeFile(p.staged, data)
    if not ok then return false, 'cannot write beside the game: ' .. tostring(err) end
    local current = p.dll
    if exists(current) then
        if exists(p.backup) then
            -- the first backup is the stock one: keep it, move this one aside
            local older = p.dll .. '.old'
            remove(older)
            local moved, why = rename(current, older)
            if not moved then remove(p.staged); return false, 'cannot move the current bass.dll aside: ' .. tostring(why) end
        else
            local moved, why = rename(current, p.backup)
            if not moved then remove(p.staged); return false, 'cannot move the current bass.dll aside: ' .. tostring(why) end
        end
    end
    local placed, why = rename(p.staged, p.dll)
    if not placed then
        -- put things back as they were
        if not exists(p.dll) and exists(p.backup) then rename(p.backup, p.dll) end
        return false, 'cannot put the new bass.dll in place: ' .. tostring(why)
    end
    return true, ('BASS %s installed - it takes effect the next time the game starts'):format(M.format(v))
end

--- tidy(): remove what an earlier install or restore moved aside (bass.dll.old,
--- .removed, .new) at the next startup, when nothing holds them. Silent.
function M.tidy()
    local p = M.paths()
    for _, path in ipairs({p.dll .. '.old', p.dll .. '.removed', p.staged}) do
        if exists(path) then pcall(remove, path) end
    end
end

--- restore() -> ok, message. The stock backup back in place, for the next launch.
function M.restore()
    local p = M.paths()
    if not exists(p.backup) then return false, 'there is no bass.dll.bak to restore' end
    local aside = p.dll .. '.removed'
    remove(aside)
    if exists(p.dll) then
        local moved, why = rename(p.dll, aside)
        if not moved then return false, 'cannot move the current bass.dll aside: ' .. tostring(why) end
    end
    local placed, why = rename(p.backup, p.dll)
    if not placed then
        rename(aside, p.dll)
        return false, 'cannot put bass.dll.bak back: ' .. tostring(why)
    end
    return true, ('BASS %s restored - it takes effect the next time the game starts'):format(
        M.format(M.fileVersion(readFile(p.dll))) or '?')
end

return M
