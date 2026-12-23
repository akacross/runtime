--[[
    akacross.updater - the self-update cycle, shared: fetch the release
    (update.json, else a `version: X` file), compare, offer, and install by
    stage -> validate -> install, so a truncated transfer or an HTML page can
    never replace a working script. Library files go through akacross.deps;
    this owns the script's own version, the offer and the swap.

        local updater = require('akacross.updater').new{
            label      = 'HUD',
            scriptPath = thisScriptRef.path,
            version    = thisScriptRef.version,
            versionUrl = function() return url end,   -- or a plain string
            scriptUrl  = function() return url end,
            versionFile = workingDir .. '\\temp\\hud.txt',
            reload     = function() thisScriptRef:reload() end,
            say        = formattedAddChatMessage,
            onAvailable = function(remote) ... end,   -- raise your prompt
            onBegin     = function() ... end,         -- persist updateInProgress
            onFail      = function(why) ... end,
            -- optional: a release manifest, so an update installs the entry
            -- AND the libraries it needs (akacross.deps TIER 2); without it
            -- only the entry is replaced
            mod         = 'hud',
            manifestUrl = function() return updateJsonUrl end,
        }

        updater:check(announce)   -- announce = also say "up to date"
        updater:install()         -- what the prompt's Confirm calls

    Most mods use the release flow below (M.release) instead.
]]

local M = { _VERSION = '0.7.0' }
-- Which game this is, 32- or 64-bit (akacross.platform). Without a usable copy
-- LuaJIT itself says so.
local platform do
    local ok, p = pcall(require, 'akacross.platform')
    platform = ok and type(p) == 'table' and p.ARCH and p
    if not platform then
        local x64 = jit ~= nil and jit.arch == 'x64'
        local LIB = x64 and 'lib64' or 'lib'
        platform = {
            ARCH = x64 and 'x64' or 'x86', x64 = x64, LIB = LIB,
            UPDATE_JSON = x64 and 'update64.json' or 'update.json',
            bits = function(arch) return (arch or (x64 and 'x64' or 'x86')) == 'x64' and '64-bit' or '32-bit' end,
            libDir = function(wd) return (wd or getWorkingDirectory()) .. '\\' .. LIB .. '\\' end,
        }
    end
end
M.platform = platform

-- Why manifest m is not for this game, or nil. Not deps.wrongArch: this file can
-- run beside an older deps.lua while a repair is half done.
local function wrongArch(m)
    local arch = type(m) == 'table' and m.arch or 'x86'
    if arch == platform.ARCH then return nil end
    return ('a %s release, and this is the %s game'):format(platform.bits(arch), platform.bits())
end
-- 64-bit installs only from a release that says it is 64-bit: a version file, a
-- `files` list or a bare script names no game, so those paths stay 32-bit.
local NO_RELEASE = 'No 64-bit release of %s found.'
-- The default `log`: the script's logger (akacross.log), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('update').line or print
end

local Updater = {}
Updater.__index = Updater

local function resolve(v)
    if type(v) == 'function' then
        local ok, result = pcall(v)
        return ok and result or nil
    end
    return v
end

function M.new(cfg)
    assert(cfg and cfg.scriptPath and cfg.version and cfg.reload,
           'akacross.updater: scriptPath, version and reload are required')
    return setmetatable({
        label       = cfg.label or 'updater',
        scriptPath  = cfg.scriptPath,
        version     = cfg.version,
        versionUrl  = cfg.versionUrl,
        scriptUrl   = cfg.scriptUrl,
        versionFile = cfg.versionFile,
        reload      = cfg.reload,
        say         = cfg.say or function() end,
        log         = cfg.log or DEFAULT_LOG,
        onAvailable = cfg.onAvailable or function() end,
        onBegin     = cfg.onBegin or function() end,
        onFail      = cfg.onFail or function() end,
        mod         = cfg.mod,
        manifestUrl = cfg.manifestUrl,
        decodeJson  = cfg.decodeJson,
        pending     = nil,
        release     = nil,   -- the pending release's manifest, when it had one
    }, Updater)
end

-- ---------------------------------------------------------------------------
-- The batch downloader
-- ---------------------------------------------------------------------------
--[[
    fetch(files, onComplete)
    files: {{url =, path =, replace =}}; an existing file is skipped unless
    `replace` (assets fetched once). onComplete(startedAnything).

    1. The batch is counted before any download starts: a synchronous
       callback must not zero the counter while files are still unqueued.
    2. onComplete runs after a settle wait: MoonLoader fires
       STATUS_ENDDOWNLOADDATA before the file is flushed and closed.
]]
local SETTLE_MS = 250

function M.fetch(files, onComplete)
    local pending, started, done = 0, false, false

    local function finish()
        if done then return end
        done = true
        if not onComplete then return end
        -- Settle even with nothing to do: one callback timing for every caller.
        if type(lua_thread) == 'table' then
            local creator = coroutine.running()
            lua_thread.create(function()
                local _ = creator   -- holds its creator coroutine: see deps.thread
                wait(SETTLE_MS)
                onComplete(started)
            end)
        else
            onComplete(started)
        end
    end

    -- Count first, queue second.
    local queue = {}
    for _, file in ipairs(files) do
        if not doesFileExist(file.path) or file.replace then
            queue[#queue + 1] = file
        end
    end
    pending, started = #queue, #queue > 0
    if pending == 0 then finish() return end

    for _, file in ipairs(queue) do
        local folder = file.path:match('^(.*)[\\/][^\\/]+$')
        if folder and #folder > 0 then createDirectory(folder) end
        downloadUrlToFile(file.url, file.path, function(_, status)
            if status == 6 then          -- STATUS_ENDDOWNLOADDATA
                pending = pending - 1
                if pending <= 0 then finish() end
            end
        end)
    end
end

--- Instance form of M.fetch.
function Updater:fetch(files, onComplete)
    return M.fetch(files, onComplete)
end

-- ---------------------------------------------------------------------------
-- The version check
-- ---------------------------------------------------------------------------
-- Not `version: (.+)`: that captures a Windows file's trailing \r, which then
-- shows up in "Version X is available".
local VERSION_PATTERN = 'version:%s*([%w%.%-]+)'

--- The newest version seen by the last check, or nil.
function Updater:pendingVersion() return self.pending end

-- check(announce): fetch and compare. `announce` also reports up to date (a
-- typed check wants it, the startup one does not).
function Updater:check(announce)
    local manifestUrl = resolve(self.manifestUrl)
    if platform.x64 and type(manifestUrl) == 'string' then
        manifestUrl = manifestUrl:gsub('/update%.json$', '/' .. platform.UPDATE_JSON)
    end
    local decode = self.decodeJson or decodeJson
    if manifestUrl and self.mod and self.versionFile and type(decode) == 'function' then
        local path = self.versionFile .. '.update.json'
        local deps = require('akacross.deps')
        M.fetch({{url = manifestUrl, path = path, replace = true}}, function(started)
            local file = started and io.open(path, 'r')
            local content = file and file:read('*a')
            if file then file:close() end
            -- Scratch: read once, parsed into self.release.
            os.remove(path)
            -- Only JSON reaches decodeJson: a missing repo answers with HTML,
            -- and MoonLoader logs CJSON's parse failure even inside pcall.
            local okDecode, data = false, nil
            if type(content) == 'string' and content:match('^%s*{') then
                okDecode, data = pcall(decode, content)
            end
            local release = okDecode and type(data) == 'table' and type(data.modules) == 'table'
                and deps.checkManifest(data.modules)
            if release and wrongArch(release) then
                self.log(('%s: %s - ignored'):format(self.label, wrongArch(release)))
                if announce then self.say(('No %s release of %s found.'):format(platform.bits(), self.label)) end
                return
            end
            if not (release and release.mod == self.mod and type(release.version) == 'string') then
                -- No usable manifest: the plain version file still works.
                return self:checkVersionFile(announce)
            end
            if deps.compareVersions(self.version, release.version) < 0 then
                self.pending, self.release = release.version, release
                self.onAvailable(release.version)
            elseif announce then
                self.say(('Up to date (%s).'):format(self.version))
            end
        end)
        return
    end
    return self:checkVersionFile(announce)
end

function Updater:checkVersionFile(announce)
    if platform.x64 then
        if announce then self.say(NO_RELEASE:format(self.label)) end
        return
    end
    local url = resolve(self.versionUrl)
    local path = self.versionFile
    if not (url and path) then return end

    local deps = require('akacross.deps')

    M.fetch({{url = url, path = path, replace = true}}, function(started)
        if not started then
            if announce then self.say('Could not reach the update server.') end
            return
        end
        local file = io.open(path, 'r')
        if not file then
            if announce then self.say('Could not read the version file.') end
            return
        end
        local content = file:read('*a')
        file:close()
        os.remove(path)   -- scratch too: the version lives in self.pending

        local remote = content and content:match(VERSION_PATTERN)
        if not remote then
            if announce then self.say('The version file did not name a version.') end
            return
        end

        if deps.compareVersions(self.version, remote) < 0 then
            self.pending = remote
            self.onAvailable(remote)
        elseif announce then
            self.say(('Up to date (%s).'):format(self.version))
        end
    end)
end

-- ---------------------------------------------------------------------------
-- The install
-- ---------------------------------------------------------------------------
-- install(): stage to `<script>.new`, validate, install, reload. onBegin (where
-- a caller persists updateInProgress) fires only once the bytes are proven.
function Updater:install()
    local deps = require('akacross.deps')
    if self.release and deps.installRelease then
        self.say(('Downloading %s %s and the libraries it needs...'):format(self.label, self.release.version))
        deps.installRelease({
            manifest = self.release,
            mod = self.mod,
            scriptPath = self.scriptPath,
            log = self.log,
            beforeInstall = function() self.onBegin() end,
        }, function(ok, message, count)
            if not ok then
                self.onFail(message)
                self.say(('Update failed: %s. Your copy is untouched.'):format(tostring(message)))
                return
            end
            self.say(('Update installed (%d file(s)). Reloading the script now.'):format(count or 0))
            self.reload()
        end)
        return
    end

    if platform.x64 then
        self.onFail('no 64-bit release')
        self.say(NO_RELEASE:format(self.label))
        return
    end

    local url = resolve(self.scriptUrl)
    if not url then
        self.onFail('no update URL')
        return
    end

    local staging = self.scriptPath .. '.new'
    os.remove(staging)

    M.fetch({{url = url, path = staging, replace = true}}, function(started)
        if not started then
            self.onFail('nothing was downloaded')
            self.say('Update failed: nothing was downloaded.')
            return
        end

        local valid, why = deps.validate(staging)
        if not valid then
            os.remove(staging)
            self.onFail(why)
            self.say(('Update failed: %s. Your copy is untouched.'):format(tostring(why)))
            return
        end

        -- The live script is at risk only from here, for the copy.
        self.onBegin()

        local installed, err = deps.installFile(staging, self.scriptPath)
        if not installed then
            self.onFail(err)
            self.say(('Update failed to install: %s'):format(tostring(err)))
            return
        end

        self.say('Update downloaded successfully. Reloading the script now.')
        self.reload()
    end)
end

-- ===========================================================================
-- THE RELEASE FLOW - UPD-1..3
-- ===========================================================================
--[[
    Every mod's update flow: channels (main/beta, switching themselves), the
    "ahead" state with an opt-in downgrade, Reinstall, a per-file plan shown
    before anything runs, an integrity check and the published changelog.

        local release = updaterM.release{label = 'Driving', mod = MOD_ID,
            version = scriptVersion, scriptPath = thisScriptRef.path,
            repo = REPO_URL, say = formattedAddChatMessage, log = log,
            toast = function(text, kind) notification.Notification(...) end,
            reload = function() thisScriptRef:reload() end}
        release:register(cfg)                      -- config/<mod>/update.json, before cfg:load()
        release:start()                            -- main(), once SA-MP is up
        if release:command(params) then return end -- /<cmd> update
        -- the UI half is akacross.update_ui (banner, Interface section, window)

    Fetches <repo>/-/raw/<branch>/update.json (the manifest under `modules`,
    written by lib/akacross/test/manifest.lua --update-json; autobind's adds
    version/lastversion/date/time/updatedBy/timestamp/commitURL/files), else
    <repo>/-/raw/<branch>/<entry>.txt (`version: X`, entry-only updates). A
    repo serving neither stays silent unless asked.

    The 64-bit game asks for update64.json and nothing else, and either game
    drops a release whose manifest is marked for the other.

    STATUS: idle | checking | failed | up_to_date | new_version |
    beta_version | outdated (below the release's `lastversion`) | ahead (the
    installed build is newer than the channel's release: a development copy,
    or a beta build with Beta off) | unpublished (nothing for this game:
    64-bit, or a channel holding the other game's release).

    A check never installs; it offers (chat line, toast, banner). Installing
    takes Install or a typed `/<cmd> update`, whose installWhenFound is
    cleared as soon as a check answers.
]]

local function depsModule()
    local ok, deps = pcall(require, 'akacross.deps')
    return ok and type(deps) == 'table' and deps or nil
end

local function cmpVersions(a, b)
    local deps = depsModule()
    if deps and deps.compareVersions then return deps.compareVersions(a, b) end
    return (a == b) and 0 or ((tostring(a) < tostring(b)) and -1 or 1)
end

local Release = {}
Release.__index = Release

local STATE_DEFAULTS = {checkForUpdates = false, beta = false, branch = '', lastVersion = '', updateInProgress = false}

--- release{label, mod, version, scriptPath, repo, repos, entry, channels,
--- defaultBranch, command, say, toast, log, reload, changeLog (or
--- lib/<mod>/changelog.json; changeLogPath, decodeJson), changelogFile (its
--- path in the repo, default changelog.json), onChannel,
--- beforeInstall, legacy} -> the mod's release flow. `legacy` ->
--- {beta, updateInProgress, lastVersion, branch}: read once, when
--- update.json is first written. `repos` = {channel = repo} serves a
--- channel from its own host; `repo` serves the rest.
function M.release(o)
    assert(type(o) == 'table' and o.mod and o.version and (o.scriptPath or o.entryless) and o.repo and o.reload,
           'akacross.updater.release: mod, version, scriptPath, repo and reload are required')
    local entry = not o.entryless and (o.entry or (o.scriptPath:match('[^\\/]+$') or (o.mod .. '.lua')):gsub('^!', '')) or nil
    local channels = o.channels or {'main'}
    local state = {}
    for k, v in pairs(STATE_DEFAULTS) do state[k] = v end
    state.branch = o.defaultBranch or channels[1]
    local r = setmetatable({
        o = o, label = o.label or o.mod, mod = o.mod, version = o.version,
        entry = entry, channels = channels, state = state,
        status = 'idle', content = nil, offered = nil, installWhenFound = false,
        channelVersions = {}, planCache = {}, changelogState = {status = 'idle'},
        say = o.say or function() end,
        toast = o.toast or function() end,
        log = o.log,
    }, Release)
    if o.entryless then return r end
    -- the entry-only path (a repo with a version file and no manifest)
    r.updater = M.new{
        label = r.label, scriptPath = o.scriptPath, version = o.version,
        versionUrl = function() return r:url(entry:gsub('%.lua$', '') .. '.txt') end,
        scriptUrl = function() return r:url(entry) end,
        versionFile = r:scratch('version.txt'),
        reload = o.reload, say = r.say,
        onBegin = function() r:beforeInstall() end,
        onFail = function() r:installFailed() end,
    }
    -- the shared runtime's release, checked with this one (o.runtime = false: none)
    if o.runtime ~= false then r.runtime = M.runtimeRelease(r) end
    return r
end

--[[
    The shared runtime's release (lib/akacross, gitlab.com/akacross/runtime):
    every mod's release carries one (r.runtime), checked with the mod and
    shown by update_ui under it. It has no entry; its files and
    lib/akacross/manifest.lua are the release. Its offers stay quiet unless
    asked (every mod would announce the same runtime), and installing it
    reloads every script on the runtime (reloadRuntimeScripts).
]]
function M.runtimeRelease(parent)
    local deps = depsModule()
    if not (deps and deps.RUNTIME and deps.RUNTIME_REPO and deps.runtimeVersion) then return nil end
    local ok, version = pcall(deps.runtimeVersion)
    return M.release{
        label = 'Shared runtime', mod = deps.RUNTIME, version = (ok and version) or '0.0.0',
        repo = deps.RUNTIME_REPO, entryless = true, quietOffers = true,
        -- The runtime repo is a lib/ tree: its changelog is not at the root.
        -- Asking for the root one got GitLab's 404 page, and the game lost
        -- focus every time the runtime's Changes was opened (2026-11-29).
        changelogFile = ('lib/%s/changelog.json'):format(deps.RUNTIME),
        say = parent and parent.say, toast = parent and parent.toast, log = parent and parent.log,
        reload = function() M.reloadRuntimeScripts() end,
    }
end

--- Reload every script on the shared runtime: its hosts (akacross.*), then
--- each mod (lib/<name>/ holds its changelog.json or manifest.lua), the
--- calling script last, so no state runs old shared code beside new files.
function M.reloadRuntimeScripts()
    local wd = type(getWorkingDirectory) == 'function' and getWorkingDirectory() or '.'
    local function has(path)
        local f = io.open(path, 'rb')
        if f then f:close() return true end
        return false
    end
    local me = type(thisScript) == 'function' and thisScript() or nil
    local mePath = me and me.path
    local ok, list = pcall(function() return script.list() end)
    local hosts, mods = {}, {}
    for _, s in ipairs(ok and type(list) == 'table' and list or {}) do
        local name = tostring(s.name or '')
        if s.path ~= mePath then
            if name:find('^akacross%.') then
                hosts[#hosts + 1] = s
            elseif has(('%s%s\\changelog.json'):format(platform.libDir(wd), name))
                or has(('%s%s\\manifest.lua'):format(platform.libDir(wd), name)) then
                mods[#mods + 1] = s
            end
        end
    end
    for _, s in ipairs(hosts) do pcall(s.reload, s) end
    for _, s in ipairs(mods) do pcall(s.reload, s) end
    if me then pcall(me.reload, me) end
end

local function logf(r, level, fmt, ...)
    local log = r.log
    if log and log[level] then log[level](fmt, ...) end
end

function Release:scratch(name)
    local wd = type(getWorkingDirectory) == 'function' and getWorkingDirectory() or '.'
    return ('%s\\config\\%s\\%s'):format(wd, self.mod, name)
end

--- config/<mod>/update.json: the startup-check toggle, Beta, the channel and
--- the post-update notice's lastVersion/updateInProgress. Before cfg:load().
function Release:register(cfg)
    self.cfg = cfg
    cfg:register('update', self.state, {schema = {version = 1}})
    return self
end

function Release:save()
    if self.cfg then pcall(self.cfg.save, self.cfg, 'update') end
end

function Release:hasChannel(name)
    for _, c in ipairs(self.channels) do if c == name then return true end end
    return false
end

--- The channel in use (a branch of the repo).
function Release:branch()
    local b = self.state.branch
    if type(b) == 'string' and self:hasChannel(b) then return b end
    return self.o.defaultBranch or self.channels[1]
end

function Release:setBranch(branch)
    if not self:hasChannel(branch) or branch == self.state.branch then return end
    self.state.branch = branch
    self:save()
    self.planCache = {}
    if self.o.onChannel then pcall(self.o.onChannel, branch) end
end

function Release:repoOf(branch)
    local repos = self.o.repos
    return type(repos) == 'table' and repos[branch] or self.o.repo
end
function Release:branchUrl(branch)
    branch = branch or self:branch()
    return ('%s/-/raw/%s/'):format(self:repoOf(branch), branch)
end
function Release:url(name) return self:branchUrl() .. name end

--- Beta on or off: the next check picks the channel (see check).
function Release:setBeta(on)
    self.state.beta = on and true or false
    self:save()
    self:check(false)
end

-- ------------------------------------------------------------------ fetching

-- Fetch a JSON file into a scratch path, decode it, delete the scratch.
-- callback(data | nil). Only text starting with `{` reaches decodeJson.
-- A host that never answers: M.fetch calls back only on arrival.
M.FETCH_TIMEOUT_MS = 15000

function Release:fetchJson(url, name, callback, mirrored)
    local path = self:scratch(mirrored and (name .. '.mirror') or name)
    local settled = false
    local function deliver(data)
        if settled then return end
        settled = true
        -- nothing usable from our host: once more from the GitHub copy
        if data == nil and not mirrored then
            local okDeps, deps = pcall(require, 'akacross.deps')
            local mirror = okDeps and deps.mirrorUrl and deps.mirrorUrl(url)
            if mirror then
                logf(self, 'warn', '%s gave no usable answer - trying %s', url, mirror)
                return self:fetchJson(mirror, name, callback, true)
            end
        end
        callback(data)
    end
    M.fetch({{url = url, path = path, replace = true}}, function(started)
        local file = started and io.open(path, 'r')
        local text = file and file:read('*a')
        if file then file:close() end
        os.remove(path)
        local data
        if type(text) == 'string' and text:match('^%s*{') and type(decodeJson) == 'function' then
            local ok, decoded = pcall(decodeJson, text)
            if ok and type(decoded) == 'table' then data = decoded end
        end
        deliver(data)
    end)
    if type(lua_thread) == 'table' then
        local creator = coroutine.running()
        lua_thread.create(function()
            local _ = creator   -- holds its creator coroutine: see deps.thread
            wait(M.FETCH_TIMEOUT_MS)
            deliver(nil)
        end)
    end
end

-- update.json -> the normalized release: version (top level, else the
-- manifest's), lastversion, the publish fields, files, and the CHECKED
-- manifest. nil when it names no version, or is not for this game.
function Release:normalize(data)
    if type(data) ~= 'table' then return nil end
    local deps = depsModule()
    local manifest
    if type(data.modules) == 'table' and deps and deps.checkManifest then
        local m = deps.checkManifest(data.modules)
        local wrong = m and wrongArch(m)
        if wrong then
            self.foreignRelease = true
            logf(self, 'warn', 'update: %s - ignored', wrong)
            return nil
        end
        if m and m.mod == self.mod then manifest = m end
    end
    if platform.x64 and not manifest then return nil end
    local version = type(data.version) == 'string' and data.version or (manifest and manifest.version)
    if type(version) ~= 'string' then return nil end
    return {
        version = version,
        lastversion = type(data.lastversion) == 'string' and data.lastversion or nil,
        date = data.date, time = data.time, updatedBy = data.updatedBy,
        timestamp = tonumber(data.timestamp), commitURL = data.commitURL,
        files = type(data.files) == 'table' and data.files or nil,
        modules = data.modules, manifest = manifest,
    }
end

-- readLegacy(path, keys) -> {state key = value} from a config file's raw text
-- (a key the mod's table no longer has never loads), tagged
-- (["boolean",true]) or plain. keys: {stateKey = 'fileKey', ...}.
function M.readLegacy(path, keys)
    local f = path and io.open(path, 'r')
    local raw = f and f:read('*a')
    if f then f:close() end
    if type(raw) ~= 'string' then return nil end
    local out = {}
    for stateKey, fileKey in pairs(keys) do
        local key = '"' .. fileKey .. '"%s*:%s*'
        local v = raw:match(key .. '%[%s*"%a+"%s*,%s*"([^"]*)"%s*%]')       -- ["string","x"]
            or raw:match(key .. '%[%s*"%a+"%s*,%s*([%w%.%-]+)%s*%]')         -- ["boolean",true]
            or raw:match(key .. '"([^"]*)"') or raw:match(key .. '([%w%.%-]+)')
        if v == 'true' then out[stateKey] = true
        elseif v == 'false' then out[stateKey] = false
        elseif v ~= nil then out[stateKey] = v end
    end
    return out
end

-- ------------------------------------------------------------------ the check

function Release:applyStatus(content)
    local mine = self.version
    local newer = cmpVersions(content.version, mine)
    local status
    if newer == -1 then
        status = 'ahead'
    elseif newer == 0 then
        status = 'up_to_date'
    elseif content.lastversion and cmpVersions(content.lastversion, mine) == 1 then
        -- the release says this build is below what still works
        status = (self.state.beta and self:branch() == 'beta') and 'beta_version' or 'outdated'
    else
        status = 'new_version'
    end
    self.status, self.content = status, content
    self.planCache = {}
end

-- Which channels advertise the installed version (last check): beta-only is
-- a beta build with Beta off, none is a development build - which records
-- itself in the sync state so deps.sync stops asking for its manifest.
function Release:releaseKind()
    local main, beta = self.channelVersions.main, self.channelVersions.beta
    local mine = self.version
    if not (main or beta) then return 'unknown' end
    if main and cmpVersions(main, mine) == 0 then return 'release' end
    if beta and cmpVersions(beta, mine) == 0 then return 'beta_build' end
    if beta and cmpVersions(mine, beta) == 1 then return 'development' end
    if not beta and main and cmpVersions(mine, main) == 1 then return 'development' end
    return 'release'
end

function Release:markChannels()
    local deps = depsModule()
    if not (deps and deps.readSyncState and deps.writeSyncState) then return end
    local wd = getWorkingDirectory()
    local ok, state = pcall(deps.readSyncState, wd)
    if not ok or type(state) ~= 'table' then return end
    local key = 'manifest:' .. self.mod
    local want = (self:releaseKind() == 'development') and self.version or nil
    if state[key] ~= want then
        state[key] = want
        pcall(deps.writeSyncState, state, wd)
    end
end

-- A repo with no update.json: the version file still answers, entry-only.
function Release:checkVersionFile(done)
    local path = self:scratch('version.txt')
    M.fetch({{url = self:url(self.entry:gsub('%.lua$', '') .. '.txt'), path = path, replace = true}}, function(started)
        local file = started and io.open(path, 'r')
        local text = file and file:read('*a')
        if file then file:close() end
        os.remove(path)
        local remote = text and text:match(VERSION_PATTERN)
        done(remote and {version = remote} or nil)
    end)
end

--[[
    check(announce, callback)
    The channel is chosen here: beta only when the player opted in AND beta
    offers the same or newer than main (a beta player returns to main once it
    catches up). A transient failure keeps the current channel. Any other
    branch (alpha, dev) uses its own update.json and is never switched.
    `announce` also reports up to date and failures.
]]
--- A check in flight. One whose downloads never reported back stops counting
--- after CHECK_STALE seconds, so it can be retried.
local CHECK_STALE = 30
function Release:busy()
    return self.status == 'checking' and os.clock() - (self.checkStarted or 0) < CHECK_STALE
end

function Release:check(announce, callback)
    if self:busy() then return end
    self.foreignRelease = false
    -- the shared runtime is checked alongside, whatever this one finds
    if self.runtime and not self.runtime:busy() then self.runtime:check(announce) end
    self.status, self.checkStarted = 'checking', os.clock()
    self.planCache = {}
    local current = self:branch()
    local fetchList = {}
    if #self.channels > 1 and (current == 'main' or current == 'beta') then
        for _, c in ipairs(self.channels) do fetchList[#fetchList + 1] = c end
    else
        fetchList[1] = current
    end

    local found, pending = {}, #fetchList
    local function finish()
        self.channelVersions = {}
        for c, content in pairs(found) do self.channelVersions[c] = content.version end
        local target
        local main, beta = found.main, found.beta
        if main and beta then
            target = (self.state.beta and cmpVersions(beta.version, main.version) >= 0) and 'beta' or 'main'
        elseif found[current] then
            target = current
        else
            target = next(found)
        end
        -- beta on another host never stands in for an unreachable main
        if target == 'beta' and not self.state.beta and self:repoOf('beta') ~= self:repoOf('main') then
            target = nil
        end
        local content = target and found[target]
        if not content and (platform.x64 or self.foreignRelease) then
            self:unpublished(announce)
            if callback then callback(self.status) end
            return
        end
        if not content and self.o.entryless then
            self:failed(announce)
            if callback then callback(self.status) end
            return
        end
        if not content then
            -- no update.json: the version file still answers (entry-only)
            return self:checkVersionFile(function(plain)
                if plain then self:answer(plain, announce) else self:failed(announce) end
                if callback then callback(self.status) end
            end)
        end
        if target ~= current then
            self:setBranch(target)
            self.say(target == 'beta' and 'Update channel switched to beta.'
                or 'Update channel switched to main (main is ahead of beta, or Beta is off).')
        end
        self:answer(content, announce)
        self:markChannels()
        if callback then callback(self.status) end
    end
    for _, c in ipairs(fetchList) do
        self:fetchJson(self:branchUrl(c) .. platform.UPDATE_JSON, 'update.' .. c .. '.json.tmp', function(data)
            found[c] = self:normalize(data)
            pending = pending - 1
            if pending == 0 then finish() end
        end)
    end
end

function Release:failed(announce)
    self.status, self.content = 'failed', nil
    if announce and not self.o.quietOffers then self.say('Could not reach the update server.') end
    if self.installWhenFound then self.installWhenFound = false end
end

-- Nothing on the channels is for this game.
function Release:unpublished(announce)
    self.status, self.content = 'unpublished', nil
    if announce and not self.o.quietOffers then
        self.say(('No %s release of %s found.'):format(platform.bits(), self.label))
    end
    self.installWhenFound = false
end

function Release:answer(content, announce)
    self:applyStatus(content)
    local status = self.status
    local typed = self.installWhenFound
    self.installWhenFound = false
    if status == 'new_version' or status == 'beta_version' or status == 'outdated' then
        if typed then return self:install(false) end
        self.offered = content.version
        if self.o.entryless then
            if announce or not self.o.quietOffers then
                self.say(('%s %s is available - the Updates tab installs it.'):format(self.label, content.version))
            end
            return
        end
        self.say(('Version %s is available. Open the menu to install it, or type %s.')
            :format(content.version, self.o.command and (self.o.command .. ' update') or 'the update command'))
        self.toast(('%s %s is available.'):format(self.label, content.version), 'info')
    elseif announce then
        local who = self.o.entryless and (self.label .. ' ') or ''
        if status == 'ahead' then
            self.say(('%sInstalled %s is newer than %s %s.'):format(who, self.version, self:branch(), content.version))
        else
            self.say(('%sUp to date (%s).'):format(who, self.version))
        end
    end
end

--- A release found by the last check, with a version and (for a manifest
--- that carries one) a publish date.
function Release:hasRelease()
    return self.content ~= nil and self.status ~= 'checking' and self.status ~= 'failed'
end

--- The version offered and not dismissed, or nil.
function Release:offer() return self.offered end
function Release:dismiss() self.offered = nil end

-- ------------------------------------------------------------------ the plan

-- plan(force) -> {kind = 'none' | 'manifest' | 'legacy' | 'entry', plan, files,
-- downgrade}: what an update (force: a reinstall) would do, for the window to
-- show. Cached per release and flag until the next check.
function Release:plan(force)
    local downgrade = self.status == 'ahead'
    local key = (force and 'force' or 'update') .. (downgrade and ':back' or '')
    local cached = self.planCache[key]
    if cached then return cached end
    local report = {kind = 'none', downgrade = downgrade}
    local content = self.hasRelease and self:hasRelease() and self.content
    local deps = depsModule()
    if content then
        if content.manifest and deps and deps.planRelease then
            report.kind = 'manifest'
            report.plan = deps.planRelease({manifest = content.modules, mod = self.mod,
                force = force, downgrade = downgrade})
        elseif content.files then
            report.kind, report.files = 'legacy', content.files
        else
            report.kind = 'entry'
        end
    end
    self.planCache[key] = report
    return report
end

-- ------------------------------------------------------------------ install

function Release:beforeInstall()
    self.state.updateInProgress = true
    self.state.lastVersion = self.version
    self:save()
    if self.cfg then pcall(self.cfg.flush, self.cfg) end
    if self.o.beforeInstall then pcall(self.o.beforeInstall) end
end

function Release:installFailed()
    self.state.updateInProgress = false
    self:save()
end

--[[
    install(force)
    With a manifest: deps.installRelease (conflict-checked against every other
    installed mod, the entry last). force = reinstall; in the `ahead` state, a
    downgrade with this mod's own files pinned. A release with `files` and no
    manifest: those files and the entry as one validated set. A version file
    only: the entry alone.
]]
function Release:install(force)
    local content = self.content
    if not content then
        self.say('No release information yet - check for updates first.')
        return
    end
    self.offered = nil
    local deps = depsModule()
    if content.manifest and deps and deps.installRelease then
        self.say((force and 'Reinstalling %s %s...' or 'Downloading %s %s and the libraries it needs...')
            :format(self.label, content.version))
        deps.installRelease({
            manifest = content.modules, mod = self.mod, scriptPath = self.o.scriptPath,
            force = force, downgrade = self.status == 'ahead',
            log = self.log and self.log.info and function(msg) self.log.info('update: %s', tostring(msg)) end or nil,
            beforeInstall = function() self:beforeInstall() end,
        }, function(ok, message, count)
            if not ok then
                self:installFailed()
                self.say(('Update failed - nothing was changed: %s'):format(tostring(message)))
                return
            end
            if self.o.entryless then
                self.say(('%s %s installed (%d file(s)) - reloading every akacross script.')
                    :format(self.label, content.version, count or 0))
            else
                self.say(('Update installed (%d file(s)).'):format(count or 0))
            end
            self.o.reload()
        end)
        return
    end
    if self.o.entryless then
        self.say(('%s %s has no manifest to install from.'):format(self.label, content.version))
        return
    end
    if platform.x64 then
        self.say(NO_RELEASE:format(self.label))
        return
    end
    if content.files then return self:installLegacy(content) end
    self.updater.pending = content.version
    self.updater:install()
end

function Release:installLegacy(content)
    local deps = depsModule()
    if not (deps and deps.validate and deps.installFile) then
        self.say('Update failed: akacross.deps is too old to install this release.')
        return
    end
    local wd = getWorkingDirectory()
    local list = {}
    for _, rel in ipairs(content.files) do
        -- remote input: plain lib-relative paths only
        if type(rel) == 'string' and not rel:find('%.%.') and not rel:find('^[\\/]') then
            local target = platform.libDir(wd) .. rel:gsub('/', '\\')
            list[#list + 1] = {url = self:url('lib/' .. rel), path = target .. '.new', replace = true, target = target}
        end
    end
    -- the entry last: its swap is the commit point of the whole update
    list[#list + 1] = {url = self:url(self.entry), path = self.o.scriptPath .. '.new', replace = true,
                       target = self.o.scriptPath, entry = true}
    local function discard() for _, f in ipairs(list) do os.remove(f.path) end end
    self.say(('Downloading %s %s (%d files)...'):format(self.label, content.version, #list))
    M.fetch(list, function(started)
        if not started then discard(); self:installFailed(); self.say('Update download failed.'); return end
        for _, f in ipairs(list) do
            local ok, why = deps.validate(f.path)
            if ok and f.entry then
                local h = io.open(f.path, 'r')
                local text = h and h:read('*a')
                if h then h:close() end
                if not (text and text:find(content.version, 1, true)) then ok, why = false, 'version mismatch' end
            end
            if not ok then
                discard(); self:installFailed()
                self.say(('Update failed validation (%s) - nothing was changed.'):format(tostring(why)))
                return
            end
        end
        self:beforeInstall()
        for _, f in ipairs(list) do
            if not deps.installFile(f.path, f.target) then
                discard(); self:installFailed()
                self.say('Update could not be installed completely - run it again.')
                return
            end
        end
        self.say('Update installed.')
        self.o.reload()
    end)
end

-- ------------------------------------------------------------------ integrity

--[[
    integrity() -> {state = 'unverified' | 'clean' | 'modified', own = {paths},
    runtime = {paths}, reason}: is the running code what was published?
    Judged by lib/<mod>/manifest.lua for this version (none: unverified). A
    shared file at another version is not modified (another mod may have
    installed a newer one); only the named version with other bytes counts.
    Once per session.
]]
function Release:integrity()
    if self.integrityResult then return self.integrityResult end
    local function compute()
        local deps = depsModule()
        if not (deps and deps.loadManifest and deps.fileHash and deps.fileMeta) then
            return {state = 'unverified', own = {}, runtime = {}, reason = 'akacross.deps is too old to verify'}
        end
        local wd = getWorkingDirectory()
        local manifest = deps.loadManifest(platform.libDir(wd) .. self.mod .. '\\manifest.lua')
        if not manifest or manifest.version ~= self.version then
            return {state = 'unverified', own = {}, runtime = {}, reason = 'no manifest for this version'}
        end
        local result = {state = 'clean', own = {}, runtime = {}, version = manifest.version}
        if manifest.entrySha256 then
            local actual = deps.fileHash(self.o.scriptPath, wd)
            if actual and actual ~= manifest.entrySha256 then result.own[#result.own + 1] = self.entry end
        end
        for path, spec in pairs(manifest.files or {}) do
            if spec.sha256 then
                local file = platform.libDir(wd) .. path:gsub('/', '\\')
                local meta = deps.fileMeta(file)
                if meta and (not spec.version or meta.version == spec.version) then
                    local actual = deps.fileHash(file, wd)
                    if actual and actual ~= spec.sha256 then
                        local bucket = path:match('^akacross/') and result.runtime or result.own
                        bucket[#bucket + 1] = 'lib/' .. path
                    end
                end
            end
        end
        if deps.flushHashCache then pcall(deps.flushHashCache) end
        table.sort(result.own); table.sort(result.runtime)
        if #result.own > 0 or #result.runtime > 0 then result.state = 'modified' end
        return result
    end
    local ok, result = pcall(compute)
    self.integrityResult = (ok and type(result) == 'table') and result
        or {state = 'unverified', own = {}, runtime = {}, reason = 'the check failed'}
    return self.integrityResult
end

--- One line for a UI or a log.
function Release:integritySummary()
    local r = self:integrity()
    if r.state == 'unverified' then return 'not verified (' .. (r.reason or 'working copy') .. ')' end
    if r.state == 'clean' then return 'verified against the release' end
    local parts = {}
    if #r.own > 0 then parts[#parts + 1] = ('%d of %s\'s own'):format(#r.own, self.mod) end
    if #r.runtime > 0 then parts[#parts + 1] = ('%d shared akacross'):format(#r.runtime) end
    return 'edited locally: ' .. table.concat(parts, ', ')
end

-- ------------------------------------------------------------------ changelog

local function sortedEntries(self, list)
    table.sort(list, function(a, b) return cmpVersions(a.version, b.version) > 0 end)
    for _, e in ipairs(list) do e.cmp = cmpVersions(e.version, self.version) end
    return list
end

-- The mod's changelog: lib/<mod>/changelog.json ({"entries": [{"version",
-- "date", "changes": [...]}]}, newest first), unless the release was given a
-- changeLog table ({['1.2'] = {'line', ...}}).
function Release:changelogPath()
    if self.o.changeLogPath then return self.o.changeLogPath end
    local wd = type(getWorkingDirectory) == 'function' and getWorkingDirectory() or '.'
    return ('%s%s\\changelog.json'):format(platform.libDir(wd), self.mod)
end

function Release:localChangelog()
    local list = {}
    local t = self.o.changeLog
    if type(t) == 'table' then
        for version, lines in pairs(t) do
            if type(lines) == 'table' then
                local changes = {}
                for _, line in ipairs(lines) do changes[#changes + 1] = tostring(line) end
                list[#list + 1] = {version = tostring(version), changes = changes}
            end
        end
    else
        local f = io.open(self:changelogPath(), 'rb')
        local text = f and f:read('*a')
        if f then f:close() end
        local decode = self.o.decodeJson or decodeJson
        local ok, data = false, nil
        if type(text) == 'string' and text:match('^%s*{') and type(decode) == 'function' then
            ok, data = pcall(decode, text)
        end
        if ok and type(data) == 'table' and type(data.entries) == 'table' then
            for _, e in ipairs(data.entries) do
                if type(e) == 'table' and e.version ~= nil and type(e.changes) == 'table' then
                    local changes = {}
                    for _, line in ipairs(e.changes) do changes[#changes + 1] = tostring(line) end
                    list[#list + 1] = {version = tostring(e.version), date = e.date and tostring(e.date) or nil,
                                       changes = changes}
                end
            end
        elseif text then
            logf(self, 'warn', '%s is not a changelog this release can read', self:changelogPath())
        end
    end
    return #list > 0 and sortedEntries(self, list) or nil
end

-- changelog(force) -> {status = idle|loading|ready|failed, branch, entries =
-- {{version, date, changes, cmp}}, note}: the channel's changelog.json when
-- published, else the local one. A late answer after a channel switch is
-- dropped.
function Release:changelog(force, onDone)
    local st, branch = self.changelogState, self:branch()
    if st.status == 'loading' then return st end
    if not force and st.status == 'ready' and st.branch == branch then
        if onDone then onDone(st) end
        return st
    end
    st.status, st.branch = 'loading', branch
    st.note = ('Fetching the changelog from the %s branch...'):format(branch)
    self:fetchJson(self:branchUrl(branch) .. (self.o.changelogFile or 'changelog.json'), 'changelog.json.tmp', function(data)
        if st.branch ~= branch then return end
        local list = {}
        if type(data) == 'table' and type(data.entries) == 'table' then
            for _, e in ipairs(data.entries) do
                local changes = {}
                for _, c in ipairs(e.changes or {}) do changes[#changes + 1] = tostring(c) end
                list[#list + 1] = {version = tostring(e.version or '?'), date = e.date and tostring(e.date) or nil,
                                   changes = changes}
            end
        end
        local entries = #list > 0 and sortedEntries(self, list) or self:localChangelog()
        if not entries then
            st.status, st.entries = 'failed', nil
            st.note = ('No changelog published on the %s branch.'):format(branch)
        else
            st.entries, st.status = entries, 'ready'
            st.note = ('%d release(s), newest first. You are running %s.'):format(#entries, self.version)
        end
        if onDone then onDone(st) end
    end)
    return st
end

-- ------------------------------------------------------------------ lifecycle

-- start(): main(), once SA-MP is up. After an update, "updated from X to Y"
-- and this version's changes (UPD-3); otherwise the startup check if the
-- player turned it on (UPD-2, off by default).
function Release:start()
    -- Hardware ID + SA-MP name check-in with the update server, once per mod
    -- per game session (akacross.hwid). Never blocks and never fails the mod.
    if self.o.checkin ~= false then
        pcall(function()
            local hwid = require("akacross.hwid")
            if type(hwid) == "table" and type(hwid.checkin) == "function" then hwid.checkin(self.mod, self.version) end
        end)
    end
    -- First write of config/<mod>/update.json: carry the mod's old update
    -- state over once.
    if self.o.legacy and self.cfg and self.cfg.outcome and self.cfg:outcome('update') == 'fresh' then
        local ok, old = pcall(self.o.legacy)
        if ok and type(old) == 'table' then
            for _, k in ipairs({'beta', 'updateInProgress', 'lastVersion', 'branch'}) do
                if old[k] ~= nil then self.state[k] = old[k] end
            end
            self:save()
        end
    end
    if self.state.updateInProgress then
        self.state.updateInProgress = false
        self:save()
        self.say(('Updated from %s to %s.'):format(tostring(self.state.lastVersion ~= '' and self.state.lastVersion or '?'),
            self.version))
        -- this version's changes: the mod's own changelog, else the published one
        local function sayChanges(entries)
            for _, e in ipairs(entries or {}) do
                if e.cmp == 0 then
                    for _, line in ipairs(e.changes) do self.say('- ' .. line) end
                    return true
                end
            end
            return false
        end
        if not sayChanges(self:localChangelog()) then
            self:changelog(false, function(st) sayChanges(st.entries) end)
        end
        return
    end
    if self.state.checkForUpdates then self:check(false) end
end

-- sayVersion(): `/<cmd> version` (META-4), with this version's changes.
function Release:sayVersion()
    local channels = self.o.channels
    local channel = (type(channels) == 'table' and #channels > 1) and (' (%s channel)'):format(self:branch()) or ''
    self.say(('%s %s%s'):format(self.o.label or self.o.mod or '?', self.version, channel))
    local function sayChanges(entries)
        for _, e in ipairs(entries or {}) do
            if e.cmp == 0 then
                for _, line in ipairs(e.changes) do self.say('- ' .. line) end
                return true
            end
        end
        return false
    end
    if sayChanges(self:localChangelog()) then return end
    self:changelog(false, function(st)
        if not sayChanges(st.entries) then self.say('No changes recorded for this version.') end
    end)
end

--- `/<cmd> update` -> true when handled. Installs what an earlier check
--- found, else checks and installs if a newer release is there.
function Release:command(params)
    local word = tostring(params or ''):match('^%s*(%S*)')
    word = word and word:lower() or ''
    if word == 'version' then self:sayVersion() return true end
    if word ~= 'update' then return false end
    if self.content and (self.status == 'new_version' or self.status == 'beta_version' or self.status == 'outdated') then
        self:install(false)
    else
        self.installWhenFound = true
        self:check(true)
    end
    return true
end

local STATUS_TEXT = {
    idle = 'Not checked yet', checking = 'Checking...', failed = 'Check failed',
    up_to_date = 'Up to date', new_version = 'Update available', beta_version = 'Beta update available',
    outdated = 'Update required', ahead = 'Ahead of the release',
    unpublished = platform.x64 and 'No 64-bit release found' or 'No 32-bit release found',
}
--- 'Update available - 1.2' and the like.
function Release:statusText()
    local text = STATUS_TEXT[self.status] or self.status
    if self.content and (self.status == 'new_version' or self.status == 'beta_version'
            or self.status == 'outdated' or self.status == 'ahead') then
        text = text .. ' - ' .. self.content.version
    elseif self.status == 'up_to_date' then
        text = text .. ' - ' .. self.version
    end
    return text
end

return M
