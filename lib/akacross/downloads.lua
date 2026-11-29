--[[
    akacross.downloads - async file download / JSON fetch manager over
    akacross.net (net.dll, then LuaSocket lanes, then downloadUrlToFile).

    The game thread polls with updateDownloads() / updateFetches(). Per
    request: timeout, userAgent, maxRetries, retryDelay, maxRedirects. A
    batch succeeds only when nothing failed (with a `failures` list); every
    task ends in exactly one completion or failure; a fetch callback always
    fires (nil on failure).
]]

local DownloadManager = {}
DownloadManager._VERSION = '1.2.0'
-- Logs through akacross.log when it loads, else print.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('downloads') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[downloads] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end

DownloadManager.__index = DownloadManager

local net = require('akacross.net')
local okLfs, lfs = pcall(require, 'lfs')
if not okLfs then lfs = nil end

local defaultConfig = {
    maxConcurrentDownloads = 10,
    timeout = 30, -- seconds, per connection attempt
    userAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/91.0.4472.124 Safari/537.36',
    maxRetries = 3, -- attempts per task (network errors and 5xx retry; 4xx do not)
    retryDelay = 1, -- seconds between attempts
    maxRedirects = 5,
    tempDir = getWorkingDirectory() .. '\\temp\\'
}

local function shallowCopy(orig)
    if type(orig) ~= 'table' then return orig end
    local copy = {}
    for key, value in pairs(orig) do
        copy[key] = value
    end
    return copy
end

local function mergeTables(base, overrides)
    local result = shallowCopy(base)
    for key, value in pairs(overrides or {}) do
        result[key] = value
    end
    return result
end

local function exists(path)
    if lfs then return lfs.attributes(path) ~= nil end
    local f = io.open(path, 'rb')
    if f then f:close() end
    return f ~= nil
end

local function mkdirs(path)
    local dir = path:match('^(.*[/\\])')
    if not dir or dir == '' or exists(dir) then return true end
    local partial = ''
    for folder in dir:gmatch('[^/\\]+[/\\]?') do
        partial = partial .. folder
        if not exists(partial) then
            local ok = (lfs and lfs.mkdir(partial)) or (createDirectory and createDirectory(partial))
            if not ok and not exists(partial) then return false, 'Directory Creation Error: ' .. partial end
        end
    end
    return true
end

-- Moves a finished temp file over the target (copy then remove across volumes).
local function moveInto(from, to)
    if from == to then return true end
    if exists(to) then os.remove(to) end
    if os.rename(from, to) then return true end
    local src = io.open(from, 'rb')
    local dst = src and io.open(to, 'wb')
    if not src or not dst then
        if src then src:close() end
        return false, 'File Move Error: ' .. from .. ' -> ' .. to
    end
    while true do
        local data = src:read(65536)
        if not data then break end
        dst:write(data)
    end
    dst:close()
    src:close()
    os.remove(from)
    return true
end

function DownloadManager:initialize(config)
    local manager = setmetatable({
        -- download batches
        downloadQueue = {},
        downloadsInProgress = {},
        pendingBatches = {},
        originalTable = {},
        activeDownloads = 0,
        isDownloading = false,
        hasCompleted = false,
        totalFiles = 0,
        completedFiles = 0,
        failedFiles = 0,
        failures = {},
        lastCompletedFiles = 0,
        onCompleteCallback = nil,
        onProgressCallback = nil,

        -- fetches
        fetchQueue = {},
        fetchesInProgress = {},
        activeFetches = 0,

        config = mergeTables(defaultConfig, config or {}),
    }, self)
    return manager
end

function DownloadManager:requestSettings()
    return {
        timeout = self.config.timeout,
        userAgent = self.config.userAgent,
        maxRetries = self.config.maxRetries,
        retryDelay = self.config.retryDelay,
        maxRedirects = self.config.maxRedirects
    }
end

-- ------------------------------------------------------------- downloads

function DownloadManager:queueDownloads(fileTable, onComplete, onProgress)
    table.insert(self.pendingBatches, { files = fileTable, onComplete = onComplete, onProgress = onProgress })
    if not self.isDownloading then
        self:processNextBatch()
    end
end

function DownloadManager:processNextBatch()
    if #self.pendingBatches == 0 then
        return
    end

    local batch = table.remove(self.pendingBatches, 1)
    self.onCompleteCallback = batch.onComplete
    self.onProgressCallback = batch.onProgress
    self.originalTable = batch.files

    self.hasCompleted = false
    self.totalFiles = 0
    self.completedFiles = 0
    self.failedFiles = 0
    self.failures = {}
    self.downloadQueue = {}
    self.downloadsInProgress = {}
    self.activeDownloads = 0

    for index, file in ipairs(batch.files) do
        if not doesFileExist(file.path) or file.replace then
            file.index = index
            table.insert(self.downloadQueue, file)
            self.totalFiles = self.totalFiles + 1
        end
    end

    if self.totalFiles > 0 then
        self.isDownloading = true
        self:processQueue()
    else
        self:completeBatch()
    end
end

function DownloadManager:completeBatch()
    if self.hasCompleted then
        return
    end
    self.hasCompleted = true
    self.isDownloading = false
    self.lastCompletedFiles = self.completedFiles - self.failedFiles

    if self.onCompleteCallback then
        -- Success = nothing failed (no files to download is success).
        self.onCompleteCallback(self.failedFiles == 0, {
            lastCompletedFiles = self.lastCompletedFiles,
            failedFiles = self.failedFiles,
            failures = self.failures,
            originalTable = self.originalTable
        })
    end
    self:processNextBatch()
end

function DownloadManager:processQueue()
    while self.activeDownloads < self.config.maxConcurrentDownloads and #self.downloadQueue > 0 do
        local file = table.remove(self.downloadQueue, 1)
        if file then
            self.activeDownloads = self.activeDownloads + 1
            self:downloadFile(file)
        end
    end
end

-- Starts net.request with this manager's settings; nil and why on failure.
function DownloadManager:startRequest(url, path)
    local c = self.config
    local ok, req, why = pcall(net.request, {
        url = url, path = path, userAgent = c.userAgent, timeout = c.timeout,
        maxRetries = c.maxRetries, retryDelay = c.retryDelay, maxRedirects = c.maxRedirects,
        backends = c.backends,
    })
    if not ok then return nil, tostring(req) end
    return req, why
end

function DownloadManager:failDownload(file, err)
    L.error('download failed (%s): %s', tostring(file.url), tostring(err))
    self.completedFiles = self.completedFiles + 1
    self.failedFiles = self.failedFiles + 1
    self.activeDownloads = self.activeDownloads - 1
    table.insert(self.failures, { file = file, error = err })
end

function DownloadManager:downloadFile(file)
    local identifier = file.index or tostring(file.url)

    local writePath = file.path
    if self.config.tempDir and self.config.tempDir ~= "" then
        local basename = file.path:match("([^/\\]+)$")
        local sep = (self.config.tempDir:sub(-1):match("[/\\]") and "" or "\\")
        -- the index keeps same-named files in one batch apart
        writePath = self.config.tempDir .. sep .. tostring(identifier) .. '-' .. basename
    end

    local okDir, dirErr = mkdirs(file.path)
    if okDir then okDir, dirErr = mkdirs(writePath) end
    if not okDir then
        self:failDownload(file, dirErr)
        return
    end

    local req, why = self:startRequest(file.url, writePath)
    if not req then
        self:failDownload(file, why)
        return
    end
    self.downloadsInProgress[identifier] = { file = file, req = req, writePath = writePath }
end

function DownloadManager:updateDownloads()
    local finished = {}
    for identifier, job in pairs(self.downloadsInProgress) do
        local file = job.file
        local state, info = job.req:poll()
        info = info or {}
        local total, downloaded = info.total or 0, info.downloaded or 0
        if state == 'done' then
            local okMove, moveErr = moveInto(job.writePath, file.path)
            if okMove then
                if self.onProgressCallback and total > 0 then
                    self.onProgressCallback({
                        identifier = identifier,
                        downloaded = total,
                        total = total,
                        fileProgress = 100,
                        overallProgress = ((self.completedFiles + 1) / self.totalFiles) * 100,
                    }, file)
                end
                self.completedFiles = self.completedFiles + 1
                self.activeDownloads = self.activeDownloads - 1
            else
                os.remove(job.writePath)
                self:failDownload(file, moveErr)
            end
            finished[#finished + 1] = identifier
        elseif state == 'error' then
            self:failDownload(file, info.error or 'download failed')
            finished[#finished + 1] = identifier
        elseif self.onProgressCallback and downloaded ~= job.reported then
            job.reported = downloaded
            local fileProgress
            if total > 0 then
                fileProgress = math.min(99, (downloaded / total) * 100)
            else
                fileProgress = downloaded > 0 and 50 or 0
            end
            local overallProgress = ((self.completedFiles + (total > 0 and (downloaded / total) or 0.5)) / self.totalFiles) * 100
            self.onProgressCallback({
                identifier = identifier,
                downloaded = downloaded,
                total = total,
                fileProgress = fileProgress,
                overallProgress = overallProgress,
            }, file)
        end
    end

    for _, identifier in ipairs(finished) do
        self.downloadsInProgress[identifier] = nil
    end
    if #finished > 0 then self:processQueue() end

    if self.activeDownloads == 0 and #self.downloadQueue == 0 and not self.hasCompleted and self.isDownloading then
        self:completeBatch()
    end
end

-- --------------------------------------------------------------- fetches

function DownloadManager:queueFetch(url, onComplete)
    table.insert(self.fetchQueue, { url = url, callback = onComplete })
    self:processFetchQueue()
end

function DownloadManager:processFetchQueue()
    while self.activeFetches < self.config.maxConcurrentDownloads and #self.fetchQueue > 0 do
        local fetch = table.remove(self.fetchQueue, 1)
        self.activeFetches = self.activeFetches + 1
        self:fetchData(fetch, function(decodedData)
            if fetch.callback then
                fetch.callback(decodedData)
            end
            self.activeFetches = self.activeFetches - 1
            self:processFetchQueue()
        end)
    end
end

function DownloadManager:fetchData(fetch, onComplete)
    fetch.onComplete = onComplete
    local req, why = self:startRequest(fetch.url, nil)
    if not req then
        L.error('fetch failed (%s): %s', tostring(fetch.url), tostring(why))
        onComplete(nil)
        return
    end
    fetch.req = req
    self.fetchCount = (self.fetchCount or 0) + 1
    self.fetchesInProgress[self.fetchCount] = fetch
end

function DownloadManager:updateFetches()
    local finished = {}
    for key, fetch in pairs(self.fetchesInProgress) do
        local state, info = fetch.req:poll()
        if state ~= 'pending' then finished[#finished + 1] = {key, fetch, state, info or {}} end
    end
    -- callbacks run after the scan: they may queue fetches
    for _, item in ipairs(finished) do
        local key, fetch, state, info = item[1], item[2], item[3], item[4]
        self.fetchesInProgress[key] = nil
        if state == 'done' then
            -- Empty bodies never reach CJSON: it logs an exception for ""
            -- even under pcall.
            local decoded = nil
            local content = fetch.req.body
            if type(content) == "string" and not content:match("^%s*$") then
                local success, result = pcall(decodeJson, content)
                if success and type(result) == "table" then
                    decoded = result
                end
            end
            if not decoded then L.error('fetch JSON decode failed for %s', tostring(fetch.url)) end
            fetch.onComplete(decoded)
        else
            L.error('fetch failed (%s): %s', tostring(fetch.url), tostring(info.error))
            fetch.onComplete(nil)
        end
    end
end

-- ---------------------------------------------------------------- teardown

function DownloadManager:uninitialize()
    for _, job in pairs(self.downloadsInProgress) do
        pcall(job.req.cancel, job.req)
        os.remove(job.writePath)
    end
    for _, fetch in pairs(self.fetchesInProgress) do
        pcall(fetch.req.cancel, fetch.req)
    end
    self.downloadsInProgress, self.fetchesInProgress = {}, {}
end

return DownloadManager
