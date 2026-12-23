--[[
    akacross.net - HTTP(S) requests polled from the game thread.

    Backends, best first:
      curl    lib/akacross/net.dll (static libcurl, Schannel; native/net.c)
      lanes   LuaSocket + LuaSec in a lane per request
      native  MoonLoader's downloadUrlToFile: plain GETs only (the copy found
              when this module loaded, so a script that wraps the global
              and routes it back here cannot loop)
    A request starts on the best backend that can carry it and moves to the
    next when it ends with no HTTP response (DNS, TLS, refused). net.dll is
    in SHIPS, so a missing copy is fetched again by the manifest repair,
    which itself goes through downloadUrlToFile.

    local h = net.request{url = ..., method = 'GET', headers = {}, body = nil,
        path = nil (a file to write; nil keeps the body), userAgent, timeout,
        maxRedirects, maxRetries, retryDelay, insecure, backends = {...},
        anyStatus = true (every HTTP answer is 'done', its body kept)}
    local state, info = h:poll()   -- 'pending' | 'done' | 'error'
    info = {code, downloaded, total, error, attempts, backend}; h.body on done
    h:cancel()

    net.resolve(host) polls the same way; info.ips on done (curl, lanes).
]]
local M = { _VERSION = '0.1.0' }
-- lib or lib64 (akacross.platform; an install without it is 32-bit)
local LIB do
    local ok, p = pcall(require, 'akacross.platform')
    LIB = ok and type(p) == 'table' and p.LIB or 'lib'
end
-- shipped with every mod that loads this module (test/manifest.lua)
local SHIPS = {'akacross/net.dll'}

M.ORDER = {'curl', 'lanes', 'native'}

local nativeDownload = rawget(_G, 'downloadUrlToFile')

local DEFAULTS = {timeout = 30, maxRedirects = 5, maxRetries = 3, retryDelay = 1}

local function setting(opts, key)
    local v = opts[key]
    if v == nil then v = DEFAULTS[key] end
    return v
end

local function tempPath(tag)
    M.tempCount = (M.tempCount or 0) + 1
    local dir = getWorkingDirectory() .. '\\temp'
    if createDirectory then pcall(createDirectory, dir) end
    return ('%s\\net-%s-%d-%d.tmp'):format(dir, tag, os.time(), M.tempCount)
end

local function readAll(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local data = f:read('*a')
    f:close()
    return data
end

-- ------------------------------------------------------------------ curl

local curl = {}
local curlLib, curlWhy, ffi

local DECLS = [[
typedef struct { int state, http_code, curl_code, attempts; long long downloaded, total; char error[256]; } akacross_net_status;
int net_version(void);
const char *net_curl_version(void);
int net_request(const char *method, const char *url, const char *headers, const char *body, int body_len,
                const char *out_path, const char *user_agent, int timeout, int max_redirects,
                int max_retries, int retry_delay_ms, int flags);
int net_poll(int id, akacross_net_status *out);
const char *net_body(int id, int *len);
void net_free(int id);
int net_active(void);
int net_resolve(const char *host);
]]

function curl.load()
    if curlLib then return curlLib end
    if curlWhy then return nil, curlWhy end
    local okF, f = pcall(require, 'ffi')
    if not okF or f.os ~= 'Windows' or type(getWorkingDirectory) ~= 'function' then
        curlWhy = 'not in the game'
        return nil, curlWhy
    end
    ffi = f
    pcall(ffi.cdef, DECLS)
    local path = M.dllPath or (getWorkingDirectory() .. '\\' .. LIB .. '\\akacross\\net.dll')
    local ok, lib = pcall(ffi.load, path)
    if not ok then curlWhy = tostring(lib); return nil, curlWhy end
    local okV, version = pcall(function() return lib.net_version() end)
    if not okV or version < 1 then curlWhy = 'net.dll too old'; return nil, curlWhy end
    curlLib = lib
    return lib
end

function curl.supports() return true end

function curl.start(req)
    local lib = curl.load()
    local headers = {}
    for k, v in pairs(req.headers) do headers[#headers + 1] = k .. ': ' .. tostring(v) end
    local id = lib.net_request(req.method, req.url, table.concat(headers, '\n'),
        req.body, req.body and #req.body or -1, req.path, req.userAgent,
        req.timeout, req.maxRedirects, req.maxRetries, math.floor(req.retryDelay * 1000),
        (req.insecure and 1 or 0) + (req.anyStatus and 2 or 0))
    if id == 0 then return nil, 'net.dll worker unavailable' end
    return {id = id, status = ffi.new('akacross_net_status')}
end

function curl.poll(job, req)
    local lib, s = curlLib, job.status
    if lib.net_poll(job.id, s) == 0 then return 'error', {error = 'request lost'} end
    local info = {code = s.http_code, downloaded = tonumber(s.downloaded), attempts = s.attempts,
        total = s.total >= 0 and tonumber(s.total) or 0}
    if s.state == 0 then return 'pending', info end
    if s.state == 1 then
        if not req.path then
            local len = ffi.new('int[1]')
            local data = lib.net_body(job.id, len)
            info.body = data ~= nil and ffi.string(data, len[0]) or ''
        end
        lib.net_free(job.id)
        return 'done', info
    end
    info.error = ffi.string(s.error)
    lib.net_free(job.id)
    return 'error', info
end

function curl.cancel(job) if curlLib then curlLib.net_free(job.id) end end

-- ----------------------------------------------------------------- lanes

local lanesB = {}
local lanesGen, lanesLinda, lanesWhy

-- Runs in its own lane: every path ends in one 'done_<key>' send.
local function lanesWorker(linda, key, req)
    if req.resolve then
        local okR, ip, info = pcall(function() return require('socket').dns.toip(req.resolve) end)
        local ips, seen = {}, {}
        local function add(v) if type(v) == 'string' and not seen[v] then seen[v] = true; ips[#ips + 1] = v end end
        if okR then
            add(ip)
            if type(info) == 'table' and type(info.ip) == 'table' then for _, v in ipairs(info.ip) do add(v) end end
        end
        linda:send('done_' .. key, #ips > 0 and {ok = true, code = 0, ips = ips, attempts = 1}
            or {code = 0, attempts = 1, error = 'resolve failed: ' .. tostring(okR and info or ip)})
        return
    end
    local ok, err = pcall(function()
        local http = require('socket.http')
        local https = require('ssl.https')
        local ltn12 = require('ltn12')
        local socket = require('socket')
        local url = require('socket.url')
        http.TIMEOUT = req.timeout
        https.TIMEOUT = req.timeout

        local headers = {['Accept-Encoding'] = 'identity', ['User-Agent'] = req.userAgent}
        for k, v in pairs(req.headers) do headers[k] = v end
        if req.body then headers['Content-Length'] = tostring(#req.body) end

        local function requestFor(u)
            local parsed = url.parse(u)
            return (parsed and parsed.scheme == 'https') and https.request or http.request
        end

        local total, downloaded, out, chunks = 0, 0, nil, nil
        local function makeSink()
            downloaded = 0
            if req.path then
                if out then out:close() end
                local file, why = io.open(req.path, 'wb')
                if not file then error('File Open Error: ' .. tostring(why), 0) end
                out = file
            else
                chunks = {}
            end
            return function(chunk)
                if chunk then
                    if out then
                        local okW, why = out:write(chunk)
                        if not okW then error('File Write Error: ' .. tostring(why), 0) end
                    else
                        chunks[#chunks + 1] = chunk
                    end
                    downloaded = downloaded + #chunk
                    linda:set('progress_' .. key, {downloaded = downloaded, total = total})
                end
                return 1
            end
        end

        -- LuaSocket will not follow across schemes and ssl.https not at all
        local function once(u)
            for _ = 0, req.maxRedirects do
                local res, code, h = requestFor(u)({
                    url = u, method = req.method, headers = headers, redirect = false,
                    source = req.body and ltn12.source.string(req.body) or nil,
                    sink = makeSink(),
                })
                code = tonumber(code) or code
                local location = h and (h.location or h.Location)
                if res and type(code) == 'number' and code >= 300 and code < 400 and location then
                    u = url.absolute(u, location)
                else
                    if h then total = tonumber(h['content-length']) or downloaded end
                    return res, code
                end
            end
            return nil, 'too many redirects'
        end

        local attempts, res, code = 0, nil, nil
        for try = 1, math.max(1, req.maxRetries) do
            attempts = try
            res, code = once(req.url)
            if res and code == 200 then break end
            if res and req.anyStatus and type(code) == 'number' then break end
            if type(code) == 'number' and code < 500 then break end
            if try < req.maxRetries then socket.sleep(req.retryDelay) end
        end
        if out then out:close() end
        local httpCode = type(code) == 'number' and code or 0
        if res and ((httpCode >= 200 and httpCode < 300) or (req.anyStatus and httpCode > 0)) then
            linda:send('done_' .. key, {ok = true, code = httpCode, attempts = attempts,
                downloaded = downloaded, total = total > 0 and total or downloaded,
                body = chunks and table.concat(chunks) or nil})
        else
            if req.path then os.remove(req.path) end
            linda:send('done_' .. key, {code = httpCode, attempts = attempts,
                error = httpCode > 0 and ('HTTP Error: ' .. httpCode) or tostring(code)})
        end
    end)
    if not ok then
        if req.path then os.remove(req.path) end
        linda:send('done_' .. key, {code = 0, attempts = 1, error = tostring(err)})
    end
end

-- Installed, by file search only: nothing is loaded.
function lanesB.present()
    if lanesGen then return true end
    if lanesWhy then return nil, lanesWhy end
    for _, name in ipairs({'lanes', 'socket.http', 'ssl.https', 'ltn12'}) do
        if not package.searchpath(name, package.path) then lanesWhy = name .. ' not installed'; return nil, lanesWhy end
    end
    for _, name in ipairs({'lanes.core', 'socket.core', 'ssl'}) do
        if not package.searchpath(name, package.cpath) then lanesWhy = name .. ' not installed'; return nil, lanesWhy end
    end
    return true
end

-- Loads lanes on first use; LuaSocket and LuaSec load only inside the lanes.
function lanesB.load()
    if lanesGen then return true end
    local present, why = lanesB.present()
    if not present then return nil, why end
    local ok, err = pcall(function()
        local lanes = require('lanes')
        if lanes.configure then lanes.configure() end
        lanesLinda = lanes.linda()
        lanesGen = lanes.gen('*', {package = {path = package.path, cpath = package.cpath}}, lanesWorker)
    end)
    if not ok then lanesWhy = tostring(err); lanesGen = nil; return nil, lanesWhy end
    return true
end

function lanesB.supports() return true end

function lanesB.start(req)
    M.laneCount = (M.laneCount or 0) + 1
    local key = tostring(M.laneCount)
    local spec = {url = req.url, method = req.method, headers = req.headers, body = req.body,
        path = req.path, userAgent = req.userAgent, timeout = req.timeout,
        maxRedirects = req.maxRedirects, maxRetries = req.maxRetries, retryDelay = req.retryDelay,
        anyStatus = req.anyStatus}
    local ok, lane = pcall(lanesGen, lanesLinda, key, spec)
    if not ok then return nil, 'lane start failed: ' .. tostring(lane) end
    return {key = key, lane = lane}
end

function lanesB.poll(job)
    local _, done = lanesLinda:receive(0, 'done_' .. job.key)
    if done then
        lanesLinda:set('progress_' .. job.key, nil)
        return done.ok and 'done' or 'error', done
    end
    local status = job.lane.status
    if status == 'error' or status == 'cancelled' or status == 'killed' then
        return 'error', {code = 0, error = 'lane ' .. status}
    end
    local p = lanesLinda:get('progress_' .. job.key)
    return 'pending', {code = 0, downloaded = p and p.downloaded or 0, total = p and p.total or 0}
end

function lanesB.cancel(job)
    pcall(job.lane.cancel, job.lane, 0)
    lanesLinda:set('progress_' .. job.key, nil)
end

-- ---------------------------------------------------------------- native

local native = {}

function native.load()
    if type(nativeDownload) ~= 'function' then return nil, 'downloadUrlToFile unavailable' end
    return true
end

-- downloadUrlToFile sends no headers or body and reports no HTTP status
function native.supports(req)
    return req.method == 'GET' and req.body == nil and next(req.headers) == nil and not req.anyStatus
end

local function nativeAttempt(job, req)
    job.attempts = job.attempts + 1
    job.arrived, job.ended, job.downloaded, job.total = false, false, 0, 0
    local attempt = job.attempts
    os.remove(job.path)
    nativeDownload(req.url, job.path, function(_, status, p1, p2)
        if job.cancelled or attempt ~= job.attempts then return end
        if status == 5 then
            job.downloaded, job.total = tonumber(p1) or 0, tonumber(p2) or 0
        elseif status == 6 then
            job.arrived = true
        elseif status == 58 then
            job.ended = true
        end
    end)
end

function native.start(req)
    local job = {attempts = 0, path = req.path or tempPath('fetch'), temp = req.path == nil}
    nativeAttempt(job, req)
    return job
end

function native.poll(job, req)
    local info = {code = 0, downloaded = job.downloaded, total = job.total, attempts = job.attempts}
    if job.retryAt then
        if os.clock() < job.retryAt then return 'pending', info end
        job.retryAt = nil
        nativeAttempt(job, req)
        return 'pending', info
    end
    if not job.ended then return 'pending', info end
    local data = job.arrived and readAll(job.path)
    if data and #data > 0 then
        info.code, info.downloaded = 200, #data
        if info.total == 0 then info.total = #data end
        if job.temp then info.body = data; os.remove(job.path) end
        return 'done', info
    end
    if job.attempts < req.maxRetries then
        job.retryAt = os.clock() + req.retryDelay
        return 'pending', info
    end
    os.remove(job.path)
    info.error = 'download failed'
    return 'error', info
end

function native.cancel(job)
    job.cancelled = true
    os.remove(job.path)
end

-- --------------------------------------------------------------- request

M.backendsByName = {curl = curl, lanes = lanesB, native = native}

-- curl's check is its load (one ffi.load); lanes is only looked for, so
-- asking never loads the old stack.
local function usable(name)
    local b = M.backendsByName[name]
    return (b.present or b.load)()
end

--- Names of the backends that can run, best first.
function M.available()
    local list = {}
    for _, name in ipairs(M.ORDER) do
        if usable(name) then list[#list + 1] = name end
    end
    return list
end

--- Why each backend that cannot run is unavailable.
function M.problems()
    local out = {}
    for _, name in ipairs(M.ORDER) do
        local ok, why = usable(name)
        if not ok then out[name] = why end
    end
    return out
end

--- Whether a request has loaded the lanes backend (lanes, LuaSocket, LuaSec).
function M.lanesLoaded() return lanesGen ~= nil end

local Request = {}
Request.__index = Request

function Request:_next()
    while self.index < #self.order do
        self.index = self.index + 1
        local name = self.order[self.index]
        local b = M.backendsByName[name]
        if b and b.load() and b.supports(self.req) then
            local job, why = b.start(self.req)
            if job then
                self.backend, self.b, self.job = name, b, job
                return true
            end
            self.lastError = why
        end
    end
    return false
end

function Request:poll()
    if self.state ~= 'pending' then return self.state, self.info end
    local state, info = self.b.poll(self.job, self.req)
    info = info or {}
    info.backend = self.backend
    if state == 'error' and (info.code or 0) == 0 then
        local failed = self.backend
        self.lastError = info.error
        if self:_next() then
            self.fellBack = (self.fellBack or '') .. failed .. ': ' .. tostring(info.error) .. '; '
            return 'pending', {code = 0, downloaded = 0, total = 0, backend = self.backend}
        end
    end
    if state ~= 'pending' then
        self.state, self.info = state, info
        if state == 'done' then self.body = info.body end
        if state == 'error' and self.fellBack then info.error = self.fellBack .. tostring(info.error) end
    end
    return state, info
end

function Request:cancel()
    if self.state == 'pending' and self.b then self.b.cancel(self.job) end
    self.state, self.info = 'error', {code = 0, error = 'cancelled', backend = self.backend}
end

--- Starts a request; nil and why when no backend can carry it.
function M.request(opts)
    assert(type(opts) == 'table' and type(opts.url) == 'string', 'net.request: url required')
    local req = {
        url = opts.url, method = (opts.method or 'GET'):upper(), headers = opts.headers or {},
        body = opts.body, path = opts.path, userAgent = opts.userAgent,
        timeout = setting(opts, 'timeout'), maxRedirects = setting(opts, 'maxRedirects'),
        maxRetries = math.max(1, setting(opts, 'maxRetries')), retryDelay = setting(opts, 'retryDelay'),
        insecure = opts.insecure == true, anyStatus = opts.anyStatus == true,
    }
    local self = setmetatable({req = req, order = opts.backends or M.ORDER, index = 0, state = 'pending'}, Request)
    if not self:_next() then
        return nil, self.lastError or 'no network backend available'
    end
    return self
end

-- ---------------------------------------------------------------- resolve

local Resolve = {}
Resolve.__index = Resolve

function Resolve:poll()
    if self.state ~= 'pending' then return self.state, self.info end
    local state, info
    if self.backend == 'curl' then
        local s = self.status
        if curlLib.net_poll(self.id, s) == 0 then
            state, info = 'error', {error = 'request lost'}
        elseif s.state == 0 then
            return 'pending', {backend = 'curl'}
        else
            info = {backend = 'curl'}
            if s.state == 1 then
                local len = ffi.new('int[1]')
                local data = curlLib.net_body(self.id, len)
                local ips = {}
                for ip in (data ~= nil and ffi.string(data, len[0]) or ''):gmatch('[^\n]+') do ips[#ips + 1] = ip end
                state, info.ips = 'done', ips
            else
                state, info.error = 'error', ffi.string(s.error)
            end
            curlLib.net_free(self.id)
        end
    else
        state, info = lanesB.poll(self.job)
        if state == 'pending' then return state, {backend = 'lanes'} end
        info.backend = 'lanes'
    end
    self.state, self.info = state, info
    return state, info
end

function Resolve:cancel()
    if self.state == 'pending' then
        if self.backend == 'curl' then curlLib.net_free(self.id) else lanesB.cancel(self.job) end
    end
    self.state, self.info = 'error', {error = 'cancelled', backend = self.backend}
end

--- Starts a name lookup; nil and why when neither curl nor lanes loads.
function M.resolve(host, backends)
    for _, name in ipairs(backends or M.ORDER) do
        if name == 'curl' and curl.load() then
            local id = curlLib.net_resolve(host)
            if id ~= 0 then
                return setmetatable({backend = 'curl', id = id, state = 'pending',
                    status = ffi.new('akacross_net_status')}, Resolve)
            end
        elseif name == 'lanes' and lanesB.load() then
            M.laneCount = (M.laneCount or 0) + 1
            local key = tostring(M.laneCount)
            local ok, lane = pcall(lanesGen, lanesLinda, key, {resolve = host})
            if ok then return setmetatable({backend = 'lanes', job = {key = key, lane = lane}, state = 'pending'}, Resolve) end
        end
    end
    return nil, 'no backend can resolve'
end

return M
