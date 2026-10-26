--[[
    akacross.downloads - async file download / JSON fetch manager over lanes.

    One dispatcher lane takes requests from a shared linda and spawns a
    worker lane per task; the game thread polls with updateDownloads() /
    updateFetches(). Shared state lives in _G['lanes.download_manager'], so
    every initialize() reuses one dispatcher. Per request: timeout, userAgent,
    maxRetries, retryDelay, maxRedirects. A batch succeeds only when nothing
    failed (with a `failures` list); every task ends in exactly one
    completed_/error_ event; a fetch callback always fires (nil on failure).
]]

local DownloadManager = {}
DownloadManager._VERSION = '1.1.3'
-- Logs through akacross.log when it loads, else print.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('downloads') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[downloads] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end

DownloadManager.__index = DownloadManager

local lanes = require('lanes')
if lanes.configure then lanes.configure() end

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

if not _G['lanes.download_manager'] then
    local linda = lanes.linda()

    -- One worker lane per task; every path ends in exactly one
    -- completed_/error_ send (the manager's bookkeeping depends on it).
    local task_lane_gen = lanes.gen('*', {
        package = {
            path = package.path,
            cpath = package.cpath,
        },
    },
    function(linda, task)
        local function fail(message)
            linda:send('error_' .. task.identifier, { error = tostring(message) })
        end

        local ok, err = pcall(function()
            local http = require('socket.http')
            local https = require('ssl.https')
            local ltn12 = require('ltn12')
            local lfs = require('lfs')
            local socket = require('socket')
            local url = require('socket.url')

            local settings = task.settings or {}
            local timeout = settings.timeout or 30
            local maxRetries = math.max(1, settings.maxRetries or 1)
            local retryDelay = settings.retryDelay or 1
            local maxRedirects = settings.maxRedirects or 5
            http.TIMEOUT = timeout
            https.TIMEOUT = timeout

            local baseHeaders = {
                ["Accept-Encoding"] = "identity",
                ["User-Agent"] = settings.userAgent
            }

            local function requestFor(requestUrl)
                local parsed = url.parse(requestUrl)
                return (parsed and parsed.scheme == "https") and https.request or http.request
            end

            local function mkdirs(path)
                local dir = path:match("^(.*[/\\])")
                if not dir or dir == "" or lfs.attributes(dir) then return end
                local partial = ""
                for folder in dir:gmatch("[^/\\]+[/\\]?") do
                    partial = partial .. folder
                    if not lfs.attributes(partial) then
                        local okDir, dirErr = lfs.mkdir(partial)
                        if not okDir then
                            error("Directory Creation Error: " .. tostring(dirErr), 0)
                        end
                    end
                end
            end

            -- One GET, following 3xx by hand (LuaSocket will not cross schemes,
            -- ssl.https not at all). makeSink() returns a fresh sink and drops
            -- any partial output a redirect hop streamed.
            local function requestWithRedirects(requestUrl, makeSink)
                for _ = 0, maxRedirects do
                    local res, code, headers = requestFor(requestUrl)({
                        url = requestUrl,
                        method = "GET",
                        sink = makeSink(),
                        headers = baseHeaders,
                        redirect = false
                    })
                    local numCode = tonumber(code)
                    local location = headers and (headers.location or headers.Location)
                    if res and numCode and numCode >= 300 and numCode < 400 and location then
                        requestUrl = url.absolute(requestUrl, location)
                    else
                        return res, numCode or code
                    end
                end
                return nil, "too many redirects"
            end

            -- Retry wrapper: network errors and 5xx retry with a delay; a
            -- definitive 4xx fails immediately.
            local function attemptRequest(requestUrl, makeSink)
                local lastCode
                for try = 1, maxRetries do
                    local res, code = requestWithRedirects(requestUrl, makeSink)
                    if res and code == 200 then
                        return true
                    end
                    lastCode = code
                    if type(code) == "number" and code >= 400 and code < 500 then
                        break
                    end
                    if try < maxRetries then
                        socket.sleep(retryDelay)
                    end
                end
                return false, lastCode
            end

            if task.taskType == "download" then
                local writePath = task.tempFilePath or task.filePath
                mkdirs(task.filePath)
                mkdirs(writePath)

                -- Best-effort size probe for progress; failure is not an error.
                local progressData = { downloaded = 0, total = 0 }
                local okHead, _, headCode, headHeaders = pcall(requestFor(task.url), {
                    url = task.url,
                    method = "HEAD",
                    headers = baseHeaders
                })
                if okHead and tonumber(headCode) == 200 and headHeaders then
                    progressData.total = tonumber(headHeaders["content-length"] or headHeaders["Content-Length"]) or 0
                end

                local outputFile
                local function makeSink()
                    if outputFile then outputFile:close() end
                    local file, fileErr = io.open(writePath, "wb")
                    if not file then
                        error("File Open Error: " .. tostring(fileErr), 0)
                    end
                    outputFile = file
                    progressData.downloaded = 0
                    return function(chunk)
                        if chunk then
                            local okWrite, writeErr = outputFile:write(chunk)
                            if not okWrite then
                                error("File Write Error: " .. tostring(writeErr), 0)
                            end
                            progressData.downloaded = progressData.downloaded + #chunk
                            linda:send('progress_' .. task.identifier, {
                                downloaded = progressData.downloaded,
                                total = progressData.total
                            })
                        end
                        return 1
                    end
                end

                local okReq, lastCode = attemptRequest(task.url, makeSink)
                if outputFile then outputFile:close() end

                if not okReq then
                    os.remove(writePath)
                    error("HTTP Error: " .. tostring(lastCode), 0)
                end

                if writePath ~= task.filePath then
                    if lfs.attributes(task.filePath) then
                        os.remove(task.filePath)
                    end
                    local okMove = os.rename(writePath, task.filePath)
                    if not okMove then
                        -- cross-volume fallback: copy then remove
                        local src = io.open(writePath, "rb")
                        local dst = src and io.open(task.filePath, "wb")
                        if not src or not dst then
                            if src then src:close() end
                            error("File Move Error: " .. writePath .. " -> " .. task.filePath, 0)
                        end
                        while true do
                            local data = src:read(65536)
                            if not data then break end
                            dst:write(data)
                        end
                        dst:close()
                        src:close()
                        os.remove(writePath)
                    end
                end

                if progressData.total > 0 and progressData.downloaded < progressData.total then
                    progressData.downloaded = progressData.total
                end
                linda:send('completed_' .. task.identifier, {
                    downloaded = progressData.downloaded,
                    total = progressData.total
                })

            elseif task.taskType == "fetch" then
                local chunks
                local function makeSink()
                    chunks = {}
                    return ltn12.sink.table(chunks)
                end

                local okReq, lastCode = attemptRequest(task.url, makeSink)
                if not okReq then
                    error("HTTP Error: " .. tostring(lastCode), 0)
                end
                linda:send('completed_' .. task.identifier, { content = table.concat(chunks) })
            end
        end)

        if not ok then
            fail(err)
        end
    end)

    local dispatcher_gen = lanes.gen('*', {
        package = {
            path = package.path,
            cpath = package.cpath,
        },
    },
    function(linda)
        while true do
            local key, val = linda:receive(0.2, 'request', 'shutdown')
            if key == 'shutdown' then
                break
            elseif key == 'request' and val then
                local ok, laneOrErr = pcall(task_lane_gen, linda, val)
                if not ok then
                    linda:send('error_' .. val.identifier, { error = "Failed to start lane: " .. tostring(laneOrErr) })
                end
            end
        end
    end)

    local ok, laneOrErr = pcall(dispatcher_gen, linda)
    if ok then
        _G['lanes.download_manager'] = { lane = laneOrErr, linda = linda }
    else
        L.error('failed to start the download manager lane: %s', tostring(laneOrErr))
    end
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
        lanesHttp = _G['lanes.download_manager'] and _G['lanes.download_manager'].linda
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

function DownloadManager:downloadFile(file)
    if not self.lanesHttp then
        self.completedFiles = self.completedFiles + 1
        self.failedFiles = self.failedFiles + 1
        self.activeDownloads = self.activeDownloads - 1
        table.insert(self.failures, { file = file, error = "download manager lane unavailable" })
        return
    end

    local identifier = file.index or tostring(file.url)

    local tempFilePath = nil
    if self.config.tempDir and self.config.tempDir ~= "" then
        local basename = file.path:match("([^/\\]+)$")
        local sep = (self.config.tempDir:sub(-1):match("[/\\]") and "" or "\\")
        tempFilePath = self.config.tempDir .. sep .. basename
    end

    self.lanesHttp:send('request', {
        taskType = "download",
        url = file.url,
        filePath = file.path,
        identifier = identifier,
        tempFilePath = tempFilePath,
        settings = self:requestSettings()
    })

    self.downloadsInProgress[identifier] = file
end

function DownloadManager:updateDownloads()
    if not self.lanesHttp then return end
    local linda = self.lanesHttp
    local downloadsToRemove = {}

    for identifier, file in pairs(self.downloadsInProgress) do
        local progressKey = 'progress_' .. identifier
        local completedKey = 'completed_' .. identifier
        local errorKey = 'error_' .. identifier

        local key, val = linda:receive(0, completedKey, errorKey, progressKey)
        if key and val then
            if key == completedKey then
                if self.onProgressCallback and val.total > 0 then
                    self.onProgressCallback({
                        identifier = identifier,
                        downloaded = val.total,
                        total = val.total,
                        fileProgress = 100,
                        overallProgress = ((self.completedFiles + 1) / self.totalFiles) * 100,
                    }, file)
                end

                self.completedFiles = self.completedFiles + 1
                self.activeDownloads = self.activeDownloads - 1
                downloadsToRemove[identifier] = true
                self:processQueue()
            elseif key == errorKey then
                L.error('download failed (%s): %s', tostring(file.url), tostring(val.error))
                self.completedFiles = self.completedFiles + 1
                self.failedFiles = self.failedFiles + 1
                self.activeDownloads = self.activeDownloads - 1
                table.insert(self.failures, { file = file, error = val.error })
                downloadsToRemove[identifier] = true
                self:processQueue()
            elseif key == progressKey then
                local fileProgress = 0
                if val.total > 0 then
                    fileProgress = math.min(99, (val.downloaded / val.total) * 100)
                else
                    fileProgress = val.downloaded > 0 and 50 or 0
                end

                local overallProgress = ((self.completedFiles + (val.total > 0 and (val.downloaded / val.total) or 0.5)) / self.totalFiles) * 100

                if self.onProgressCallback then
                    self.onProgressCallback({
                        identifier = identifier,
                        downloaded = val.downloaded,
                        total = val.total,
                        fileProgress = fileProgress,
                        overallProgress = overallProgress,
                    }, file)
                end
            end
        end
    end

    for identifier in pairs(downloadsToRemove) do
        self.downloadsInProgress[identifier] = nil
    end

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

    if not self.lanesHttp then
        onComplete(nil)
        return
    end

    local identifier = fetch.identifier or tostring(fetch.url)
    self.lanesHttp:send('request', {
        taskType = "fetch",
        url = fetch.url,
        identifier = identifier,
        settings = self:requestSettings()
    })
    self.fetchesInProgress[identifier] = fetch
end

function DownloadManager:updateFetches()
    if not self.lanesHttp then return end
    local linda = self.lanesHttp
    local fetchesToRemove = {}

    for identifier, fetch in pairs(self.fetchesInProgress) do
        local completedKey = 'completed_' .. identifier
        local errorKey = 'error_' .. identifier

        local key, val = linda:receive(0, completedKey, errorKey)
        if key and val then
            -- The callback always fires (nil on failure), so the queue drains.
            if key == completedKey then
                -- Empty bodies never reach CJSON: it logs an exception for ""
                -- even under pcall.
                local decoded = nil
                if type(val.content) == "string" and not val.content:match("^%s*$") then
                    local success, result = pcall(decodeJson, val.content)
                    if success and type(result) == "table" then
                        decoded = result
                    end
                end
                if decoded then
                    fetch.onComplete(decoded)
                else
                    L.error('fetch JSON decode failed for %s', tostring(fetch.url))
                    fetch.onComplete(nil)
                end
            elseif key == errorKey then
                L.error('fetch failed (%s): %s', tostring(fetch.url), tostring(val.error))
                fetch.onComplete(nil)
            end
            fetchesToRemove[identifier] = true
        end
    end

    for identifier in pairs(fetchesToRemove) do
        self.fetchesInProgress[identifier] = nil
    end
end

-- ---------------------------------------------------------------- teardown

function DownloadManager:uninitialize()
    local shared = _G['lanes.download_manager']
    if shared then
        pcall(function()
            if shared.linda then shared.linda:send('shutdown', true) end
        end)
        if shared.lane and type(shared.lane.join) == "function" then
            pcall(function() shared.lane:join(2) end) -- bounded: never hang unload
        end
        _G['lanes.download_manager'] = nil
    end
    self.lanesHttp = nil
end

return DownloadManager
