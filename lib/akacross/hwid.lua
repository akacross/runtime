--[[
    akacross.hwid - which machine and which SA-MP name a mod runs as, for the
    update server's check-ins (POST https://updates.akacross.com/v1/checkin)
    and for admintools logins. akacross.updater calls M.checkin once per mod
    per game session from Release:start.

        local hwid = require('akacross.hwid')
        hwid.id()          -> 64 hex chars, or '' when nothing could be read
        hwid.playerName()  -> the local SA-MP nickname, or ''
        hwid.fields()      -> {hwid = ..., player_name = ...} (only what is known)
        hwid.checkin('hud', '1.2.0')

    The hardware ID is SHA-256 of the C:\ volume serial and the Windows
    MachineGuid (HKLM\SOFTWARE\Microsoft\Cryptography, 64-bit view), so the
    raw values never leave the machine. Every Windows/registry call is inside
    pcall: a failure gives '' and never stops the mod. SA-MP's own serial
    (gpci) is not read: it sits at addresses that differ between SA-MP builds
    (0.3.7, 0.3.DL), and a wrong address would crash the game. The server
    accepts a gpci field if a safe source turns up later.
]]

local M = { _VERSION = '0.1.0' }

M.URL = 'https://updates.akacross.com/v1/checkin'

local cachedId

local DECLS = [[
unsigned long __stdcall GetVolumeInformationA(const char* root, char* name, unsigned long nameLen,
    unsigned long* serial, unsigned long* maxComponent, unsigned long* flags, char* fsName, unsigned long fsLen);
unsigned long __stdcall GetCurrentProcessId(void);
int __stdcall RegGetValueA(void* key, const char* subKey, const char* value, unsigned long flags,
    unsigned long* type, void* data, unsigned long* dataLen);
]]

local RRF_RT_REG_SZ = 0x00000002
local RRF_SUBKEY_WOW6464KEY = 0x00010000

local function win()
    local ok, ffi = pcall(require, 'ffi')
    if not ok or type(ffi) ~= 'table' then return nil end
    if ffi.os ~= 'Windows' then return nil end
    pcall(ffi.cdef, DECLS)
    local okK, kernel = pcall(ffi.load, 'kernel32')
    if not okK then return nil end
    return ffi, kernel
end

local function volumeSerial()
    local ffi, kernel = win()
    if not ffi then return '' end
    local ok, serial = pcall(function()
        local out = ffi.new('unsigned long[1]')
        if kernel.GetVolumeInformationA('C:\\', nil, 0, out, nil, nil, nil, 0) == 0 then return '' end
        return ('%08x'):format(tonumber(out[0]))
    end)
    return ok and serial or ''
end

local function machineGuid()
    local ffi = win()
    if not ffi then return '' end
    local okA, advapi = pcall(ffi.load, 'advapi32')
    if not okA then return '' end
    local ok, guid = pcall(function()
        -- HKEY_LOCAL_MACHINE, sign-extended as winreg.h does: the 64-bit API wants it so
        local hklm = ffi.cast('void*', ffi.cast('intptr_t', ffi.cast('int32_t', 0x80000002)))
        local buf = ffi.new('char[128]')
        local len = ffi.new('unsigned long[1]', 128)
        local flags = RRF_RT_REG_SZ + RRF_SUBKEY_WOW6464KEY
        local rc = advapi.RegGetValueA(hklm, 'SOFTWARE\\Microsoft\\Cryptography', 'MachineGuid', flags, nil, buf, len)
        if rc ~= 0 then
            len[0] = 128
            rc = advapi.RegGetValueA(hklm, 'SOFTWARE\\Microsoft\\Cryptography', 'MachineGuid', RRF_RT_REG_SZ, nil, buf, len)
        end
        if rc ~= 0 then return '' end
        return (ffi.string(buf):gsub('%z.*$', ''))
    end)
    return ok and guid or ''
end

function M.id()
    if cachedId ~= nil then return cachedId end
    local vol, guid = volumeSerial(), machineGuid()
    if vol == '' and guid == '' then cachedId = '' return cachedId end
    local okH, hash = pcall(require, 'akacross.hash')
    if not okH or type(hash) ~= 'table' or type(hash.sha256) ~= 'function' then cachedId = '' return cachedId end
    local ok, digest = pcall(hash.sha256, 'akacross-hwid-v1|' .. vol .. '|' .. guid:lower())
    cachedId = (ok and type(digest) == 'string' and digest:lower():match('^[0-9a-f]+$')) or ''
    return cachedId
end

function M.playerName()
    local ok, name = pcall(function()
        if type(isSampAvailable) == 'function' and not isSampAvailable() then return '' end
        if type(sampGetPlayerIdByCharHandle) ~= 'function' or type(sampGetPlayerNickname) ~= 'function' then return '' end
        local _, id = sampGetPlayerIdByCharHandle(PLAYER_PED)
        return sampGetPlayerNickname(id)
    end)
    return (ok and type(name) == 'string') and name or ''
end

function M.fields()
    local out = {}
    local id = M.id()
    if id ~= '' then out.hwid = id end
    local name = M.playerName()
    if name ~= '' then out.player_name = name end
    return out
end

-- One check-in per mod per game process: a stamp file named by the process id.
local function stampPath(mod)
    local wd = type(getWorkingDirectory) == 'function' and getWorkingDirectory() or '.'
    local pid = 'x'
    local ffi, kernel = win()
    if ffi then
        local ok, v = pcall(function() return tonumber(kernel.GetCurrentProcessId()) end)
        if ok and v then pid = tostring(v) end
    end
    return ('%s\\config\\akacross\\checkin-%s-%s'):format(wd, tostring(mod):gsub('[^%w_%-]', '_'), pid)
end

local function runtimeVersion()
    local ok, deps = pcall(require, 'akacross.deps')
    if ok and type(deps) == 'table' and type(deps.runtimeVersion) == 'function' then
        local okV, v = pcall(deps.runtimeVersion)
        if okV and type(v) == 'string' then return v end
    end
    return ''
end

M.lastBan = nil

--- Report this mod in. Runs in its own lua_thread, never blocks, and any
--- failure (no network module, offline, old server) is ignored.
function M.checkin(mod, version)
    if type(mod) ~= 'string' or mod == '' then return false end
    if type(lua_thread) ~= 'table' or type(encodeJson) ~= 'function' then return false end
    local stamp = stampPath(mod)
    local f = io.open(stamp, 'r')
    if f then f:close() return false end
    local creator = coroutine.running()
    lua_thread.create(function()
        local _ = creator
        local okN, net = pcall(require, 'akacross.net')
        if not okN or type(net) ~= 'table' or type(net.request) ~= 'function' then return end
        -- SA-MP may still be connecting: give the name a moment
        for _ = 1, 30 do
            if M.playerName() ~= '' then break end
            wait(1000)
        end
        local body = M.fields()
        if not body.hwid and not body.player_name then return end
        body.mod = mod
        body.version = tostring(version or '')
        body.runtime_version = runtimeVersion()
        local okR, h = pcall(net.request, {
            url = M.URL, method = 'POST', body = encodeJson(body),
            headers = {['Content-Type'] = 'application/json'},
            timeout = 15, maxRetries = 1, anyStatus = true,
        })
        if not okR or not h then return end
        local state, info
        for _ = 1, 400 do
            state, info = h:poll()
            if state ~= 'pending' then break end
            wait(50)
        end
        if state == 'pending' then h:cancel() return end
        if state ~= 'done' or not info or info.code ~= 200 then return end
        local dir = stamp:match('^(.*)[\\/][^\\/]+$')
        if dir and type(createDirectory) == 'function' then pcall(createDirectory, dir) end
        local s = io.open(stamp, 'w')
        if s then s:write(tostring(os.time())) s:close() end
        if type(h.body) == 'string' and type(decodeJson) == 'function' then
            local okD, data = pcall(decodeJson, h.body)
            if okD and type(data) == 'table' and data.banned == true then
                M.lastBan = data.reason or 'banned'
            end
        end
    end)
    return true
end

return M
