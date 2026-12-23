--[[
    akacross.deps - the dependency loader every akacross script uses: tier 0
    resolves and reports modules; tier 1 downloads, validates and self-heals;
    tier 2 resolves release manifests; prepare()/boot() are the shared
    sync-then-load startup. See docs/SHARED_RUNTIME.md and docs/MANIFEST.md.

        local deps = require('akacross.deps')

        local M, report = deps.load({
            {name = 'moonloader', var = 'moonloader'},
            {name = 'akacross.mimgui',     var = 'imgui'},
            {name = 'fAwesome5',  var = 'fa', required = false},
        }, {label = 'AFPS'})

        if not report.ok then return end   -- deps already explained why

        local imgui = M.imgui

    The caller must `return` on failure itself: a module cannot end the chunk
    that required it. load() prints the reason and installs a main() that
    repeats it in chat once SA-MP is up.
]]

local deps = {}

-- Which game this is, 32- or 64-bit (akacross.platform). Without a usable copy
-- (a repair may be about to fetch it) LuaJIT itself says so.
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
deps.platform = platform
deps._VERSION = '0.14.0'
-- The default `log`: the script's logger (akacross.log), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('deps').line or print
end
-- Logs through akacross.log when it loads, else print.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('deps') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[deps] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end


-- Colour of the in-chat fatal notice.
local FATAL_COLOR = 0xAA3333

-- require() returns `true` for a module that returns nothing; `extras` indexes
-- the result, so it checks first.
local function indexable(v)
    return type(v) == 'table' or type(v) == 'userdata'
end

-- lua_thread.create keeps the calling coroutine's lua_State and unrefs through
-- it when the thread object is collected: a creator freed first crashes
-- lua51.dll. The body holds the creator so the registry keeps it alive.
function deps.thread(fn, ...)
    local creator = coroutine.running()
    return lua_thread.create(function(...)
        local _ = creator
        return fn(...)
    end, ...)
end

local function defaultLabel()
    local ok, s = pcall(thisScript)
    if ok and s and s.name then return tostring(s.name):upper() end
    return 'SCRIPT'
end

--[[
    load(manifest, opts) -> modules, report

    manifest entries:
        name      module path passed to require()
        var       key the result is stored under in the returned table
        required  default true; a missing one is fatal
        extras    {alias = 'field'}: fields published alongside (or, without
                  `var`, instead of) the module - for bags of constants such
                  as moonloader's download_status, font_flag

    opts:
        label            prefix for messages; defaults to the script name
        globals          also assign every var (and extra) into _G
        abortOnMissing   default true: install the fatal main() and set
                         report.ok = false
        quiet            suppress the two status lines

    report:
        ok        false only when a required module is missing AND
                  abortOnMissing is on
        loaded    array of module names that resolved
        failed    array of "name (error)" strings
        missing   array of required module names that did not resolve
]]
function deps.load(manifest, opts)
    opts = opts or {}
    local label = opts.label or defaultLabel()
    local abortOnMissing = opts.abortOnMissing ~= false

    local modules = {}
    local report = {ok = true, loaded = {}, failed = {}, missing = {}}

    -- Apart from `modules`, so `extras` can come without a `var`.
    local resolved = {}

    for i, dep in ipairs(manifest) do
        local ok, result = pcall(require, dep.name)
        if ok and result then
            resolved[i] = result
            if dep.var then modules[dep.var] = result end
            report.loaded[#report.loaded + 1] = dep.name
        else
            report.failed[#report.failed + 1] =
                ("%s (%s)"):format(dep.name, tostring(result))
            -- required defaults to true: a dependency you did not think about
            -- is one you cannot run without.
            if dep.required ~= false then
                report.missing[#report.missing + 1] = dep.name
            end
        end
    end

    -- Second pass so extras cannot observe a half-filled table.
    for i, dep in ipairs(manifest) do
        local mod = resolved[i]
        if dep.extras and mod then
            if indexable(mod) then
                for alias, field in pairs(dep.extras) do
                    modules[alias] = mod[field]
                end
            else
                report.failed[#report.failed + 1] =
                    ("%s (returned %s, cannot read extras)")
                        :format(dep.name, type(mod))
            end
        end
    end

    if opts.globals then
        for var, mod in pairs(modules) do
            _G[var] = mod
        end
    end

    if not opts.quiet then
        -- A count at info, the names at debug. smoke.sh looks for "deps:
        -- loaded modules" as proof a mod got past this stage.
        L.info("loaded modules: %d", #report.loaded)
        if #report.loaded > 0 then L.debug("modules: %s", table.concat(report.loaded, ", ")) end
        if #report.failed > 0 then
            L.error("failed to load modules: %s", table.concat(report.failed, ", "))
        end
    end

    if #report.missing > 0 and abortOnMissing then
        report.ok = false
        local fatal = ("[%s] cannot start - missing required module(s): %s")
            :format(label, table.concat(report.missing, ", "))
        print(fatal)
        -- The chunk is about to return, so nothing else defines main(); this
        -- one gets the reason in front of the player.
        _G.main = function()
            if isSampLoaded() then
                while not isSampAvailable() do wait(100) end
                sampAddChatMessage(fatal, FATAL_COLOR)
            end
        end
    elseif #report.missing > 0 then
        -- abortOnMissing off: still say it plainly, the caller opted to carry on
        L.warn("missing module(s), continuing anyway: %s", table.concat(report.missing, ", "))
    end

    return modules, report
end

-- ===========================================================================
-- TIER 1 - fetch, validate, install, version-heal
-- ===========================================================================
-- Injectable and stateless: paths, URLs, logging, progress and the JSON codec
-- come from the caller; the only globals read are the MoonLoader natives
-- (downloadUrlToFile, doesFileExist, createDirectory, lua_thread). The
-- ordering in installFile and download is load-bearing (see their notes).

-- Default comparator: numeric parts left to right, a letter suffix (1.2b,
-- 1.2beta) below the same number without one. cfg.compareVersions overrides.
local LETTER_WEIGHT = {
    A = 1, B = 2, C = 3, D = 4, E = 5,
    a = 1, b = 2, c = 3, d = 4, e = 5,
    alpha = 1, beta = 2, rc = 3, p = 4, h = 5,
}

function deps.compareVersions(v1, v2)
    local function parse(v)
        local parts = {}
        for num, letter in tostring(v):gmatch("(%d+)(%a*)") do
            parts[#parts + 1] = {num = tonumber(num), letter = letter:lower()}
        end
        return parts
    end
    local a, b = parse(v1), parse(v2)
    for i = 1, math.max(#a, #b) do
        local pa = a[i] or {num = 0, letter = ""}
        local pb = b[i] or {num = 0, letter = ""}
        if pa.num ~= pb.num then return pa.num > pb.num and 1 or -1 end
        local wa = LETTER_WEIGHT[pa.letter] or 0
        local wb = LETTER_WEIGHT[pb.letter] or 0
        if wa ~= wb then return wa > wb and 1 or -1 end
    end
    return 0
end

--- dllArch(path) -> 'x86', 'x64', 'other', or nil when it is no Windows binary:
--- the machine type in the PE header, whatever the file is called.
function deps.dllArch(path)
    local f = io.open(path, 'rb') or io.open((path:gsub('\\', '/')), 'rb')
    if not f then return nil end
    local head = f:read(64) or ''
    local arch
    if #head == 64 and head:sub(1, 2) == 'MZ' then
        local a, b, c, d = head:byte(61, 64)
        local pe = f:seek('set', a + b * 256 + c * 65536 + d * 16777216) and f:read(6) or ''
        if #pe == 6 and pe:sub(1, 4) == 'PE\0\0' then
            local machine = pe:byte(5) + pe:byte(6) * 256
            arch = machine == 0x14C and 'x86' or machine == 0x8664 and 'x64' or 'other'
        end
    end
    f:close()
    return arch
end

--[[
    validate(path) -> ok, why
    Rejects a download that is empty, an HTML error page served with a 200,
    a DLL built for the other game, or Lua that does not parse.
]]
function deps.validate(path)
    local file = io.open(path, "rb")
    if not file then return false, "unreadable" end
    local head = file:read(256) or ""
    file:close()
    if #head == 0 then return false, "empty file" end
    if head:find("^%s*<") or head:find("^%s*404") then
        return false, "error page (404?)"
    end
    local arch = deps.dllArch(path)
    if arch and arch ~= platform.ARCH then
        return false, ("a DLL for the %s game"):format(arch == 'other' and 'wrong' or platform.bits(arch))
    end
    if path:lower():find("%.lua$") then
        local chunk, parseErr = loadfile(path)
        if not chunk then return false, "Lua parse: " .. tostring(parseErr) end
    end
    return true
end

--[[
    installFile(staging, target) -> ok, err
    os.rename fails under Wine/Windows while any handle is open on either file
    (the downloader's, on a just-finished .new); then a byte copy.
]]
function deps.installFile(staging, target)
    os.remove(target)
    if os.rename(staging, target) then return true end
    local src = io.open(staging, "rb")
    if not src then return false, "cannot read staged file" end
    local content = src:read("*a")
    src:close()
    local dst, openErr = io.open(target, "wb")
    if not dst then
        return false, "cannot write target: " .. tostring(openErr)
    end
    dst:write(content)
    dst:close()
    os.remove(staging)
    return true
end

-- missingOrEmpty(path) -> bool: an empty or unreadable file counts as missing,
-- so it goes back through the validated download.
function deps.missingOrEmpty(path)
    if not doesFileExist(path) then return true end
    local file = io.open(path, "rb")
    if not file then return true end
    local size = file:seek("end")
    file:close()
    return not size or size == 0
end

local Installer = {}
Installer.__index = Installer

--[[
    newInstaller(cfg) -> installer

    cfg:
        libDir, libUrl            where localFile / localFiles resolve, both ends
        resourceDir, resourceUrl  same for resourceFile; optional
        stateFile                 the sync record; without it versionsToFetch
                                  has no loop guard
        encodeJson, decodeJson    required only when stateFile is set
        compareVersions           defaults to deps.compareVersions
        log                       defaults to print
        onProgress                called with {status, current, done, total}

    No global state: two mods can each hold an installer over their own lib.
]]
function deps.newInstaller(cfg)
    cfg = cfg or {}
    return setmetatable({
        libDir = cfg.libDir,
        libUrl = cfg.libUrl,
        resourceDir = cfg.resourceDir,
        resourceUrl = cfg.resourceUrl,
        stateFile = cfg.stateFile,
        encodeJson = cfg.encodeJson,
        decodeJson = cfg.decodeJson,
        cmp = cfg.compareVersions or deps.compareVersions,
        log = cfg.log or DEFAULT_LOG,
        onProgress = cfg.onProgress or function() end,
    }, Installer)
end

local function joinPath(dir, file)
    return dir .. file:gsub("/", "\\")
end

-- scan(manifest) -> missing: {url =, path =} for every `localFile` /
-- `localFiles` / `resourceFile` that is absent or empty. No side effects.
function Installer:scan(manifest)
    local missing = {}
    for _, dep in ipairs(manifest) do
        local files = dep.localFiles or (dep.localFile and {dep.localFile})
        if files and self.libDir and self.libUrl then
            for _, file in ipairs(files) do
                local full = joinPath(self.libDir, file)
                if deps.missingOrEmpty(full) then
                    missing[#missing + 1] = {url = self.libUrl .. file, path = full}
                end
            end
        end
        if dep.resourceFile and self.resourceDir and self.resourceUrl then
            local full = joinPath(self.resourceDir, dep.resourceFile)
            if deps.missingOrEmpty(full) then
                missing[#missing + 1] =
                    {url = self.resourceUrl .. dep.resourceFile, path = full}
            end
        end
    end
    return missing
end

--[[
    download(files, onComplete)
    onComplete(ok, invalidFiles) once every file has arrived AND validated.

    1. The batch is counted before any download starts: a callback that fires
       synchronously must not zero the counter while files are still unqueued.
    2. Validation runs outside the download callbacks, after a settle wait:
       MoonLoader fires status 6 before the downloader flushes and closes the
       file, so an in-callback read can see 0 bytes. Only those two transient
       reasons are retried.
]]
function Installer:download(files, onComplete)
    local total = #files
    local completed, finished = 0, false

    self.onProgress({status = "downloading", current = "", done = 0, total = total})

    if total == 0 then
        onComplete(false, {})
        return
    end

    local function onAllDone()
        -- no mod error wrappers yet: this runs before they exist
        deps.thread(function()
            wait(250) -- settle: let the downloader flush and close handles
            local invalid = {}
            for _, file in ipairs(files) do
                local okFile, why
                for attempt = 1, 8 do
                    okFile, why = deps.validate(file.path)
                    if okFile or (why ~= "empty file" and why ~= "unreadable") then
                        break -- valid, or definitively bad (error page / parse failure)
                    end
                    self.log(("still waiting on %s (attempt %d: %s)")
                        :format(file.path, attempt, why))
                    wait(250)
                end
                if okFile then
                    self.log("validated " .. file.path)
                else
                    if os.remove(file.path) then
                        self.log(("discarded invalid download %s (%s)")
                            :format(file.path, tostring(why)))
                    else
                        self.log(("invalid download %s (%s) could not be deleted - possibly still mid-write; it will be re-checked next launch")
                            :format(file.path, tostring(why)))
                    end
                    invalid[#invalid + 1] = {url = file.url, path = file.path, reason = why}
                end
            end
            onComplete(#invalid == 0, invalid)
        end)
    end

    for _, file in ipairs(files) do
        local folder = file.path:match("^(.*)[\\/].+$")
        if folder and #folder > 0 then createDirectory(folder) end

        local shortName = file.url:match("([^/]+)$") or file.url
        self.onProgress({status = "downloading", current = shortName,
                         done = completed, total = total})
        self.log("downloading " .. file.url)
        downloadUrlToFile(file.url, file.path, function(id, status)
            if status == 6 and not finished then
                completed = completed + 1
                self.onProgress({status = "downloading", current = shortName,
                                 done = completed, total = total})
                if completed >= total then
                    finished = true
                    self.onProgress({status = "validating", current = "",
                                     done = completed, total = total})
                    onAllDone()
                end
            end
        end)
    end
end

--[[
    versionCheck(pins) -> stale, satisfied
    pins: {name =, file =, installed = <string> or mod = <module>, required =}
    `installed` wins; otherwise the module's _VERSION, missing = "0.0.0".
]]
function Installer:versionCheck(pins)
    local stale, satisfied = {}, {}
    for _, pin in ipairs(pins) do
        local installed = pin.installed
            or (pin.mod and pin.mod._VERSION)
            or "0.0.0"
        if self.cmp(installed, pin.required) == -1 then
            stale[#stale + 1] = {
                name = pin.name, file = pin.file,
                installed = installed, required = pin.required,
            }
        else
            satisfied[#satisfied + 1] = pin.file
        end
    end
    return stale, satisfied
end

function Installer:readState()
    if not self.stateFile or not self.decodeJson then return {} end
    local file = io.open(self.stateFile, "r")
    if not file then return {} end
    local content = file:read("*a")
    file:close()
    if not content or content:find("^%s*$") then return {} end
    local ok, data = pcall(self.decodeJson, content)
    return (ok and type(data) == "table") and data or {}
end

function Installer:writeState(data)
    if not self.stateFile or not self.encodeJson then return end
    local file = io.open(self.stateFile, "w")
    if not file then return end
    file:write(self.encodeJson(data))
    file:close()
end

--[[
    versionsToFetch(stale, satisfied) -> fetch, stateChanged
    The loop guard: the record keeps the version last ATTEMPTED per file, so a
    repo still serving the old file is not fetched again for the same version.
    A file that reaches its pin clears its record. The caller writes the
    record, once, after deciding to act.
]]
function Installer:versionsToFetch(stale, satisfied)
    local state = self:readState()
    local changed = false

    for _, file in ipairs(satisfied or {}) do
        if state[file] ~= nil then
            state[file] = nil
            changed = true
        end
    end

    local fetch = {}
    for _, lib in ipairs(stale or {}) do
        if state[lib.file] == lib.required then
            self.log(("Lib %s is still %s (need %s) after a previous redownload - the repo may not carry it yet, skipping.")
                :format(lib.name, lib.installed, lib.required))
        else
            fetch[#fetch + 1] = lib
        end
    end

    return fetch, changed, state
end

-- ---------------------------------------------------------------------------
-- Self-heal
-- ---------------------------------------------------------------------------
--[[
    selfHeal(cfg) -> true if a repair was started

    Restores missing lib files (a partial extraction, an entry updated without
    its lib) before the caller's first require(), so it uses MoonLoader
    natives only - not deps.validate or Installer, which may be the very
    files missing. Then it reloads: an entry builds its state at load time,
    with no seam to resume from. A marker records what was attempted; the
    same files still missing next time means report and stay down.

    cfg:
        label         REQUIRED  short tag for the log lines, e.g. 'HUD'
        files         REQUIRED  relative paths under libDir, forward slashes
        baseUrl       REQUIRED  where a relative path is fetched from
        urls          optional  {rel = url}: a file's own URL instead (a shared
                                runtime file lives in the runtime's repo)
        libDir        defaults to <working dir>\lib\
        markerDir     REQUIRED  a directory this mod owns, for the loop guard
        reinstallUrl  printed when the guard trips
        reload        REQUIRED  function that reloads the calling script
        log           defaults to print
]]
function deps.selfHeal(cfg)
    assert(cfg and cfg.label and cfg.files and cfg.baseUrl and cfg.markerDir and cfg.reload,
           'akacross.deps.selfHeal: label, files, baseUrl, markerDir and reload are required')

    local log = cfg.log or DEFAULT_LOG
    local function say(fmt, ...)
        log(('[%s] ' .. fmt):format(cfg.label, ...))
    end

    -- No natives to repair with (the host tests on Linux): nothing to do.
    -- lua_thread is checked because it is the one that must be a table. Not on
    -- 64-bit either: this repairs without a manifest, so nothing would say
    -- which game the files at baseUrl are for.
    if platform.x64 or type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then
        return false
    end

    local libDir = cfg.libDir or platform.libDir()
    local marker = cfg.markerDir .. '\\.selfheal'

    local function pathFor(rel) return libDir .. rel:gsub('/', '\\') end

    local missing = {}
    for _, rel in ipairs(cfg.files) do
        local f = io.open(pathFor(rel), 'rb')
        if f then
            local head = f:read(16)
            f:close()
            if not head or #head == 0 then missing[#missing + 1] = rel end
        else
            missing[#missing + 1] = rel
        end
    end
    if #missing == 0 then return false end

    local want = table.concat(missing, ',')
    local mf = io.open(marker, 'rb')
    local prev = mf and mf:read('*a') or nil
    if mf then mf:close() end
    if prev == want then
        say('%d file(s) still missing after a repair attempt - not retrying:', #missing)
        for _, rel in ipairs(missing) do log('       lib/' .. rel) end
        if cfg.reinstallUrl then say('reinstall from %s', cfg.reinstallUrl) end
        os.remove(marker)
        return false
    end

    createDirectory(cfg.markerDir)
    mf = io.open(marker, 'wb')
    if mf then mf:write(want); mf:close() end

    say('%d file(s) missing from lib/ - repairing from the release repo', #missing)

    local done, total = 0, #missing
    for _, rel in ipairs(missing) do
        local path = pathFor(rel)
        local dir = path:match('^(.*)\\[^\\]+$')
        if dir then createDirectory(dir) end
        downloadUrlToFile((cfg.urls and cfg.urls[rel]) or (cfg.baseUrl .. rel), path, function(_, status)
            if status == 6 then done = done + 1 end
        end)
    end

    local function urlOf(rel) return (cfg.urls and cfg.urls[rel]) or (cfg.baseUrl .. rel) end
    local function collect(list)
        local bad = {}
        for _, rel in ipairs(list) do
            local path = pathFor(rel)
            local ok = false
            local f = io.open(path, 'rb')
            if f then
                local head = f:read(256) or ''
                f:close()
                -- a 404 page is valid text and would otherwise install happily
                ok = #head > 0 and not head:find('^%s*<') and loadfile(path) ~= nil
            end
            if not ok then os.remove(path); bad[#bad + 1] = rel end
        end
        return bad
    end

    deps.thread(function()
        local waited = 0
        while done < total and waited < 60000 do wait(250); waited = waited + 250 end
        wait(500)  -- settle: status 6 fires before the handle closes

        local bad = collect(missing)
        -- one more try from the GitHub copy, started from this thread
        local retry = {}
        for _, rel in ipairs(bad) do if deps.mirrorUrl(urlOf(rel)) then retry[#retry + 1] = rel end end
        if #retry > 0 then
            done, total = 0, #retry
            for _, rel in ipairs(retry) do
                downloadUrlToFile(deps.mirrorUrl(urlOf(rel)), pathFor(rel), function(_, status)
                    if status == 6 then done = done + 1 end
                end)
            end
            waited = 0
            while done < total and waited < 60000 do wait(250); waited = waited + 250 end
            wait(500)
            local still = collect(retry)
            local mirrored = {}
            for _, rel in ipairs(retry) do mirrored[rel] = true end
            for _, rel in ipairs(bad) do if not mirrored[rel] then still[#still + 1] = rel end end
            bad = still
        end

        if #bad > 0 then
            say('repair failed for %d file(s); check your connection', #bad)
            for _, rel in ipairs(bad) do log('       lib/' .. rel) end
            return
        end
        os.remove(marker)
        say('repaired - reloading')
        cfg.reload()
    end)
    return true
end

-- ===========================================================================
-- TIER 2 - release manifests and the shared-library resolver
-- ===========================================================================
--[[
    Every release carries a generated manifest (lib/akacross/test/manifest.lua
    writes it): the files it needs, each with the version it was built
    against, a URL pinned to its tag, and a requirement range.

        {
          schema = 1, mod = 'hud', version = '1.4.45', revision = 1,
          entry = 'hud.lua',
          entryUrl = 'https://gitlab.com/akacross/hud/-/raw/v1.4.45/hud.lua',
          files = {
            ['akacross/style.lua'] = {version = '0.8.0', compat = '0.0.0',
                                       url = '.../-/raw/v1.4.45/lib/akacross/style.lua'},
          },
          requires = {['akacross/style.lua'] = '>=0.8.0'},
        }

    Installed as lib/<mod>/manifest.lua (loaded in an empty environment, no
    JSON needed). The release branch's update.json `modules` carries the same
    table and may be edited after release: cap a range (`>=0.8.0 <0.9.0`) or
    point a file at an older tag.

    `_VERSION` says what a library is; `_COMPAT` (default 0.0.0) the oldest
    version it is a drop-in for, raised only by a breaking change. `>=R`
    accepts V when V >= R, V is below any cap, and _COMPAT <= R.

    `arch` ('x86' or 'x64') says which game a release is for; a manifest
    without one is 32-bit, as every release before the field was. The other
    game's manifest is never planned from, repaired from or installed
    (deps.wrongArch), and lives under names the 32-bit clients never ask for:
    update64.json and lib64/<mod>/manifest.lua. Its files keep their paths
    (relative to lib64 there); their URLs point at lib/ for the Lua both games
    share and at lib64/ for the rest. runtime/tools/manifest64.lua makes one
    from the 32-bit manifest.

    plan() takes every installed mod's manifest (one whose entry is gone does
    not count) and per file keeps the installed copy when it satisfies every
    mod, else picks the highest offered copy that does. With none, it reports
    the conflict and changes nothing. Versions are read from the file text,
    never by require().
]]

deps.MANIFEST_SCHEMA = 1

--[[
    The shared runtime: lib/akacross is its own release
    (gitlab.com/akacross/runtime), versioned by the newest entry of
    lib/akacross/changelog.json, installed as lib/akacross/manifest.lua (mod
    'akacross', no entry). A mod's manifest lists the akacross files it needs
    at the runtime tag it was built with; the resolver treats both alike.
]]
deps.RUNTIME = 'akacross'
deps.HOST = 'https://updates.akacross.com/akacross'
deps.RUNTIME_REPO = deps.HOST .. '/runtime'

-- Public files have a copy on GitHub at the same ref. A download from our
-- host (or a GitLab URL in a manifest from before the move) that does not
-- arrive or fails its checks is tried once more there. Anything else
-- (admintools, other hosts) has no mirror.
local MIRRORS = {
    '^https://updates%.akacross%.com/akacross/([^/]+)/%-/raw/(.+)$',
    '^https://gitlab%.com/akacross/([^/]+)/%-/raw/(.+)$',
}
deps.MIRROR_BASE = 'https://raw.githubusercontent.com/akacross/'

deps.useMirrors = true

--- mirrorUrl(url) -> the GitHub copy of a public file's URL, or nil.
function deps.mirrorUrl(url)
    if type(url) ~= 'string' or not deps.useMirrors then return nil end
    for _, pattern in ipairs(MIRRORS) do
        local repo, rest = url:match(pattern)
        if repo then return deps.MIRROR_BASE .. repo .. '/' .. rest end
    end
    return nil
end

--- withMirrors(urls) -> the list with each URL's mirror right after it.
function deps.withMirrors(urls)
    local out = {}
    for _, url in ipairs(urls or {}) do
        out[#out + 1] = url
        local m = deps.mirrorUrl(url)
        if m then out[#out + 1] = m end
    end
    return out
end

--- The installed runtime's version: its manifest's, else (a working copy) its
--- changelog's newest entry, else nil.
function deps.runtimeVersion(workDir)
    local libDir = platform.libDir(workDir) .. deps.RUNTIME .. '\\'
    local m = deps.loadManifest(libDir .. 'manifest.lua')
    if m and m.mod == deps.RUNTIME then return m.version end
    local meta = deps.fileMeta(libDir .. 'changelog.json')
    return meta and meta.version or nil
end

--[[
    API levels and pinned runtimes (docs/RUNTIME_PINNING.md).

    The runtime's API level goes up only when something is removed or changes
    meaning. A changelog entry may carry "api" (an integer) and "supports"
    (the levels the stock files still serve); the newest entry with "api"
    decides, and no entry means level 1. The runtime manifest records `api`
    and `supports`; a mod's manifest records `runtimeApi` and `runtimeRef`
    (the runtime tag it was built against).

    A mod whose runtimeApi the installed runtime does not support runs on a
    pin: lib/akacross-pinned/<runtimeRef>/ holds the Lua files whose hash
    differs from lib/akacross, fetched from the mod's manifest URLs, and a
    loader in that mod's Lua state serves them. deps.lua and DLLs are never
    pinned: they stay backward compatible.
]]
deps.PIN_DIR = 'akacross-pinned'

local function readText(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local text = f:read('*a')
    f:close()
    return text
end

--- runtimeApi(changelogText) -> api, supports
function deps.runtimeApi(text)
    if type(text) ~= 'string' then return 1, {1} end
    local starts = {}
    for at in text:gmatch('()"version"%s*:') do starts[#starts + 1] = at end
    for i, at in ipairs(starts) do
        local chunk = text:sub(at, (starts[i + 1] or #text + 1) - 1)
        local api = tonumber(chunk:match('"api"%s*:%s*(%d+)'))
        if api then
            local supports = {}
            local list = chunk:match('"supports"%s*:%s*%[([%d,%s]*)%]')
            for n in (list or ''):gmatch('%d+') do supports[#supports + 1] = tonumber(n) end
            if #supports == 0 then supports[1] = api end
            return api, supports
        end
    end
    return 1, {1}
end

--- installedRuntimeApi(libDir) -> api, supports (the manifest's, else the changelog's)
function deps.installedRuntimeApi(libDir)
    local m = deps.loadManifest(libDir .. deps.RUNTIME .. '\\manifest.lua')
    if m and m.mod == deps.RUNTIME and type(m.api) == 'number' then
        return m.api, (type(m.supports) == 'table' and #m.supports > 0) and m.supports or {m.api}
    end
    return deps.runtimeApi(readText(libDir .. deps.RUNTIME .. '\\changelog.json'))
end

--- serves(supports, m) -> whether a runtime supporting these levels can run mod manifest m
function deps.serves(supports, m)
    local need = tonumber(m and m.runtimeApi) or 1
    for _, level in ipairs(supports or {1}) do
        if level == need then return true end
    end
    return false
end

--- runtimeRefOf(m) -> the runtime tag m was built on: runtimeRef, else the
--- tag most of its akacross URLs name (manifests from before runtimeRef).
function deps.runtimeRefOf(m)
    if type(m) ~= 'table' then return nil end
    if m.runtimeRef then return m.runtimeRef end
    local counts, best = {}, nil
    for rel, f in pairs(m.files or {}) do
        local tag = rel:sub(1, 9) == 'akacross/' and type(f) == 'table' and type(f.url) == 'string'
            and f.url:match('/%-/raw/([%w%.%-]+)/lib/akacross/')
        if tag then
            counts[tag] = (counts[tag] or 0) + 1
            if not best or counts[tag] > counts[best] or (counts[tag] == counts[best] and tag > best) then best = tag end
        end
    end
    return best
end

--[[
    pinPlan(m, opts) -> nil when the stock runtime serves m, else
    {tag, dir, pinned = {rel = true}, fetch = {{path, url, sha256, target}}}
      opts.libDir      lib\ with a trailing backslash
      opts.supports    the installed runtime's levels (default: read them)
      opts.hashOf(p)   sha256 of a full path (default deps.fileHash)
]]
function deps.pinPlan(m, opts)
    opts = opts or {}
    local libDir = opts.libDir
    local supports = opts.supports or select(2, deps.installedRuntimeApi(libDir))
    if type(m) ~= 'table' or deps.serves(supports, m) then return nil end
    local tag = deps.runtimeRefOf(m)
    if type(tag) ~= 'string' or not tag:find('^[%w%.%-]+$') then return nil end
    local hashOf = opts.hashOf or function(p) return deps.fileHash(p) end
    local dir = libDir .. deps.PIN_DIR .. '\\' .. tag .. '\\'
    local plan = {tag = tag, dir = dir, libDir = libDir, pinned = {}, fetch = {}}
    for rel, f in pairs(m.files or {}) do
        if rel:sub(1, 9) == 'akacross/' and rel:find('%.lua$') and rel ~= 'akacross/deps.lua'
            and type(f) == 'table' and f.sha256 then
            local native = rel:gsub('/', '\\')
            if hashOf(libDir .. native) ~= f.sha256 then
                plan.pinned[rel] = true
                if hashOf(dir .. native) ~= f.sha256 then
                    plan.fetch[#plan.fetch + 1] = {path = rel, url = f.url, sha256 = f.sha256, target = dir .. native}
                end
            end
        end
    end
    return plan
end

--- installPin(plan) - serve plan.pinned from plan.dir in this Lua state, ahead of lib\.
--- A pinned chunk is named as its stock file, so a module that finds its DLL
--- or atlas from its own source path looks in lib\akacross, not the pin.
function deps.installPin(plan)
    local dir, pinned = plan.dir, plan.pinned
    local libDir = plan.libDir or dir:gsub('[^\\/]+[\\/][^\\/]+[\\/]$', '')
    local compile = loadstring or load
    local function loader(name)
        if type(name) ~= 'string' or not name:find('^akacross%.') then return nil end
        local base = name:gsub('%.', '/')
        for _, rel in ipairs({base .. '.lua', base .. '/init.lua'}) do
            if pinned[rel] then
                local native = rel:gsub('/', '\\')
                local f, err = io.open(dir .. native, 'rb')
                if not f then return '\n\t' .. tostring(err) end
                local text = f:read('*a'); f:close()
                local chunk, perr = compile(text, '@' .. libDir .. native)
                if not chunk then return '\n\t' .. tostring(perr) end
                return chunk
            end
        end
        return nil
    end
    table.insert(package.loaders, 2, loader)
    for rel in pairs(pinned) do
        local name = rel:gsub('/init%.lua$', ''):gsub('%.lua$', ''):gsub('/', '.')
        package.loaded[name] = nil
    end
    deps.pinned = {tag = plan.tag, dir = dir, loader = loader}
    return loader
end

--- The runtime tag this state runs on, when it is pinned.
function deps.pinnedRuntime() return deps.pinned and deps.pinned.tag or nil end

--[[
    cleanPins(libDir, manifests) -> removed tags. A pin no installed manifest
    still needs is deleted (files, then folders). removeDir(path) is injected
    for tests; the default asks kernel32.
]]
local function defaultRemoveDir(path)
    local ok, ffi = pcall(require, 'ffi')
    if not ok then return false end
    pcall(ffi.cdef, 'int RemoveDirectoryA(const char *path);')
    local ok2, r = pcall(function() return ffi.C.RemoveDirectoryA(path) end)
    return ok2 and r ~= 0
end

function deps.cleanPins(libDir, manifests, removeDir)
    removeDir = removeDir or defaultRemoveDir
    if type(findFirstFile) ~= 'function' then return {} end
    local root = libDir .. deps.PIN_DIR .. '\\'
    local supports = select(2, deps.installedRuntimeApi(libDir))
    local keep = {}
    for _, m in ipairs(manifests or {}) do
        local tag = deps.runtimeRefOf(m)
        if tag and not deps.serves(supports, m) then keep[tag] = true end
    end
    local function list(dir)
        local out = {}
        local handle, name = findFirstFile(dir .. '*')
        while handle and name do
            if name ~= '.' and name ~= '..' then out[#out + 1] = name end
            name = findNextFile(handle)
        end
        if handle then findClose(handle) end
        return out
    end
    local function wipe(dir)
        for _, name in ipairs(list(dir)) do
            local path = dir .. name
            if not os.remove(path) then wipe(path .. '\\') end
        end
        removeDir(dir:sub(1, -2))
    end
    local removed = {}
    for _, tag in ipairs(list(root)) do
        if not keep[tag] then
            wipe(root .. tag .. '\\')
            removed[#removed + 1] = tag
        end
    end
    return removed
end

-- Forward declarations: the hash cache reads the sync helpers' state files,
-- defined further down.
local readState, writeState

local function readAll(path)
    local f = io.open(path, 'rb')
    if not f then f = io.open((path:gsub('\\', '/')), 'rb') end
    if not f then return nil end
    local s = f:read('*a')
    f:close()
    return s
end

local function writeAll(path, text)
    local f = io.open(path, 'wb')
    if not f then return false end
    f:write(text)
    f:close()
    return true
end

--[[
    File hashes: the manifest carries a sha256 per file.
      * a download is verified against it before it is installed (catches a
        stale CDN copy or a truncated transfer that is still valid Lua);
      * matching version, different bytes = LOCALLY MODIFIED: an update
        reports it and leaves it alone; only a reinstall replaces it;
      * the release check tells "changed" from "changed and re-versioned".
    Cached in config/akacross/hashes.lua against size and mtime (lfs when
    present, size alone otherwise).
]]
local hashModule
local function hasher()
    if hashModule == nil then
        local ok, mod = pcall(require, 'akacross.hash')
        hashModule = (ok and type(mod) == 'table' and mod.file) and mod or false
    end
    return hashModule or nil
end

local function hashStagedFiles(paths)
    if #paths == 0 then return {} end

    local results
    local ok, lanes = pcall(require, 'lanes')
    if ok then
        local started, lane = pcall(function()
            local generate = lanes.gen('*', {
                package = {path = package.path, cpath = package.cpath},
            }, function(stagedPaths)
                local h = require('akacross.hash')
                local hashes = {}
                for i, path in ipairs(stagedPaths) do
                    hashes[i] = h.file(path) or false
                end
                return hashes
            end)
            return generate(paths)
        end)
        if started and lane then
            local status = lane.status
            while status == 'pending' or status == 'running' or status == 'waiting' do
                wait(0)
                status = lane.status
            end
            if status == 'done' then
                local received, value = pcall(function() return lane[1] end)
                if received and type(value) == 'table' and #value == #paths then
                    results = value
                end
            end
        end
    end

    if results then return results end
    local h = hasher()
    results = {}
    for i, path in ipairs(paths) do
        results[i] = (h and h.file(path)) or false
    end
    return results
end

local lfsModule
local function fileStamp(path)
    if lfsModule == nil then
        local ok, mod = pcall(require, 'lfs')
        lfsModule = (ok and type(mod) == 'table' and mod.attributes) and mod or false
    end
    local size, mtime
    if lfsModule then
        local ok, attr = pcall(lfsModule.attributes, path)
        if ok and type(attr) == 'table' then size, mtime = attr.size, attr.modification end
    end
    if not size then
        local f = io.open(path, 'rb') or io.open((path:gsub('\\', '/')), 'rb')
        if f then size = f:seek('end'); f:close() end
    end
    return size, mtime
end

local hashCache          -- path -> {size, mtime, sha}
local hashCacheDirty = false
local hashCachePath

--- sha256 of a file, cached against its size and mtime. nil when the file is
--- unreadable or akacross.hash is missing.
function deps.fileHash(path, workDir)
    local h = hasher()
    if not h then return nil end
    if not hashCache then
        hashCachePath = (workDir or getWorkingDirectory()) .. '\\config\\akacross\\hashes.lua'
        hashCache = readState(hashCachePath)
    end
    local size, mtime = fileStamp(path)
    if not size then return nil end
    local key = tostring(path):gsub('\\', '/')
    local entry = hashCache[key]
    if entry and entry.size == size and entry.mtime == mtime and entry.sha then
        return entry.sha, size
    end
    local sha = h.file(path)
    if not sha then return nil end
    hashCache[key] = {size = size, mtime = mtime, sha = sha}
    hashCacheDirty = true
    return sha, size
end

--- Write the hash cache back, once, after a pass that may have filled it.
function deps.flushHashCache()
    if hashCacheDirty and hashCachePath then
        createDirectory(hashCachePath:match('^(.*)[\\/][^\\/]+$'))
        writeState(hashCachePath, hashCache)
        hashCacheDirty = false
    end
end

--- The version metadata in a file's text: {version =, compat =}, or nil when
--- the file is missing or empty. A file without `_VERSION` (third-party code)
--- reports version nil and can only be required to be present.
function deps.fileMeta(path)
    local text = readAll(path)
    if not text or #text == 0 then return nil end
    -- A changelog.json is versioned by its first (newest) entry, so an added
    -- entry is fetched.
    if path:find('changelog%.json$') then
        return {version = text:match('"version"%s*:%s*"([^"]+)"')}
    end
    -- The other game's DLL cannot load here: as good as missing.
    if text:sub(1, 2) == 'MZ' then
        local arch = deps.dllArch(path)
        if arch and arch ~= platform.ARCH then return nil end
    end
    return {
        version = text:match("_VERSION%s*=%s*['\"]([^'\"]+)['\"]"),
        compat = text:match("_COMPAT%s*=%s*['\"]([^'\"]+)['\"]"),
    }
end

--- '>=0.2.2', '0.2.2' (same), '>=0.2.2 <0.3.0', '<0.3.0', '' or '*' (present),
--- and '=0.2.2': exactly that version, for a deliberate downgrade (a mod's own
--- files have no compatibility contract with each other).
function deps.parseRange(s)
    local range = {}
    s = tostring(s or '')
    for op, v in s:gmatch('([<>=]*)%s*([%w%.]+)') do
        if op == '<' then range.max = v
        elseif op == '=' or op == '==' then range.exact = v
        else range.min = v
        end
    end
    return range
end

--- Does an installed or offered copy satisfy one requirement? -> ok, why
function deps.satisfies(meta, rangeStr, cmp)
    cmp = cmp or deps.compareVersions
    if not meta then return false, 'missing' end
    local range = deps.parseRange(rangeStr)
    if range.exact then
        if not meta.version then return false, 'has no version' end
        if cmp(meta.version, range.exact) ~= 0 then
            return false, ('%s is not %s'):format(meta.version, range.exact)
        end
        return true
    end
    if range.min then
        if not meta.version then return false, 'has no version' end
        if cmp(meta.version, range.min) < 0 then
            return false, ('%s is older than %s'):format(meta.version, range.min)
        end
        if meta.compat and cmp(meta.compat, range.min) > 0 then
            return false, ('%s dropped compatibility below %s'):format(meta.version, meta.compat)
        end
    end
    if range.max and meta.version and cmp(meta.version, range.max) >= 0 then
        return false, ('%s is not below %s'):format(meta.version, range.max)
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Manifest files
-- ---------------------------------------------------------------------------
local function isRelPath(p)
    return type(p) == 'string' and p ~= '' and not p:find('%.%.')
        and not p:find('^[\\/]') and not p:find(':')
end

--- Shape-check a manifest from any source: plain lib-relative paths and
--- http(s) URLs only, so an edited manifest can never write outside lib/.
--- Returns the manifest, or nil and why.
function deps.checkManifest(m)
    if type(m) ~= 'table' then return nil, 'not a table' end
    if type(m.mod) ~= 'string' or not m.mod:find('^[%w_]+$') then return nil, 'bad mod name' end
    if type(m.version) ~= 'string' then return nil, 'no version' end
    if type(m.files) ~= 'table' or type(m.requires) ~= 'table' then return nil, 'no files/requires' end
    if m.arch ~= nil and m.arch ~= 'x86' and m.arch ~= 'x64' then return nil, 'bad arch' end
    if m.entry ~= nil and not isRelPath(m.entry) then return nil, 'bad entry path' end
    for path, f in pairs(m.files) do
        if not isRelPath(path) or type(f) ~= 'table' then return nil, 'bad file ' .. tostring(path) end
        if f.url ~= nil and (type(f.url) ~= 'string' or not f.url:find('^https?://')) then
            return nil, 'bad url for ' .. path
        end
        if f.sha256 ~= nil and (type(f.sha256) ~= 'string' or not f.sha256:find('^%x%x%x%x+$')) then
            return nil, 'bad sha256 for ' .. path
        end
    end
    for path, r in pairs(m.requires) do
        if not isRelPath(path) or type(r) ~= 'string' then return nil, 'bad requirement ' .. tostring(path) end
    end
    if m.assets ~= nil then
        if type(m.assets) ~= 'table' then return nil, 'bad assets' end
        for path, a in pairs(m.assets) do
            if not isRelPath(path) or type(a) ~= 'table' then return nil, 'bad asset ' .. tostring(path) end
            if type(a.url) ~= 'string' or not a.url:find('^https?://') then return nil, 'bad asset url for ' .. path end
            if a.sha256 ~= nil and (type(a.sha256) ~= 'string' or not a.sha256:find('^%x%x%x%x+$')) then
                return nil, 'bad asset sha256 for ' .. path
            end
            if a.fallback ~= nil then
                if type(a.fallback) ~= 'table' or not isRelPath(a.fallback.path or '')
                    or type(a.fallback.url) ~= 'string' or not a.fallback.url:find('^https?://') then
                    return nil, 'bad asset fallback for ' .. path
                end
            end
        end
    end
    local function level(v) return v == nil or (type(v) == 'number' and v >= 1 and v == math.floor(v)) end
    if not level(m.api) or not level(m.runtimeApi) then return nil, 'bad api level' end
    if m.supports ~= nil then
        if type(m.supports) ~= 'table' then return nil, 'bad supports' end
        for _, v in ipairs(m.supports) do if not level(v) then return nil, 'bad supports' end end
    end
    -- runtimeRef names a folder under lib\akacross-pinned
    if m.runtimeRef ~= nil and (type(m.runtimeRef) ~= 'string' or not m.runtimeRef:find('^[%w%.%-]+$')) then
        return nil, 'bad runtimeRef'
    end
    return m
end

--- wrongArch(m) -> why, when manifest m is the other game's; nil when it is ours.
function deps.wrongArch(m)
    local arch = type(m) == 'table' and m.arch or 'x86'
    if arch == platform.ARCH then return nil end
    return ('a %s release, and this is the %s game'):format(platform.bits(arch), platform.bits())
end

--- Load an installed manifest.lua in an empty environment. The other game's is
--- refused unless `anyArch` (its assets are the same pictures and sounds).
function deps.loadManifest(path, anyArch)
    local text = readAll(path)
    if not text then return nil, 'missing' end
    local chunk, err = loadstring(text, '=manifest')
    if not chunk then return nil, err end
    setfenv(chunk, {})
    local ok, m = pcall(chunk)
    if not ok then return nil, m end
    local checked, bad = deps.checkManifest(m)
    if not checked then return nil, bad end
    local wrong = not anyArch and deps.wrongArch(checked)
    if wrong then return nil, wrong end
    return checked
end

-- Deterministic Lua source for a manifest: sorted keys, strings escaped with
-- %q, so a regenerated manifest diffs cleanly.
local function serialize(v, indent)
    indent = indent or ''
    local t = type(v)
    if t == 'string' then return ('%q'):format(v) end
    if t == 'number' or t == 'boolean' then return tostring(v) end
    if t ~= 'table' then return 'nil' end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local inner = indent .. '    '
    local out = {'{'}
    for _, k in ipairs(keys) do
        local key = (type(k) == 'string' and k:find('^[%a_][%w_]*$')) and k
            or ('[' .. serialize(k) .. ']')
        out[#out + 1] = ('\n%s%s = %s,'):format(inner, key, serialize(v[k], inner))
    end
    out[#out + 1] = '\n' .. indent .. '}'
    return table.concat(out)
end
deps.serialize = serialize

function deps.manifestText(m)
    return '-- Generated release manifest. See lib/akacross/deps.lua (TIER 2).\nreturn ' .. serialize(m) .. '\n'
end

function deps.writeManifest(path, m) return writeAll(path, deps.manifestText(m)) end

--- Every installed mod's manifest: lib/<mod>/manifest.lua whose entry script
--- still exists. `except` skips one mod (the one an update is replacing).
function deps.installedManifests(workDir, except)
    local list = {}
    if type(findFirstFile) ~= 'function' then return list end
    local libDir = platform.libDir(workDir)
    local handle, name = findFirstFile(libDir .. '*')
    while handle and name do
        if name ~= '.' and name ~= '..' and name ~= except then
            local m = deps.loadManifest(libDir .. name .. '\\manifest.lua')
            if m and m.mod == name then
                local entry = m.entry and (workDir .. '\\' .. m.entry:gsub('/', '\\'))
                if not entry or not deps.missingOrEmpty(entry) then
                    list[#list + 1] = m
                end
            end
        end
        name = findNextFile(handle)
    end
    if handle then findClose(handle) end
    return list
end

-- ---------------------------------------------------------------------------
-- The planner (pure)
-- ---------------------------------------------------------------------------
--[[
    plan(manifests, opts) -> {fetch = {...}, conflicts = {...}, ok = bool}

    opts.readMeta(path)  meta for a lib-relative path (default: fileMeta under
                         opts.libDir)
    opts.cmp             version comparator
    opts.owner           the mod doing the planning (sync's and planRelease's
                         cfg.mod)

    fetch[i]     = {path, url, version, from, installed}
    conflicts[i] = {path, installed, constraints = {{mod, range, why}}}
    newer[i]     = {path, installed, constraints} - kept (never backwards)
    foreign[i]   = path - another mod's own file, not planned at all

    Another mod's own files (lib/<other>/) are skipped with an owner set,
    unless the owner requires them: only that mod knows which of its releases
    is running, and its installed manifest can be older than its entry.

    Never backwards: an installed copy newer than every minimum asked for is
    kept, even when its own _COMPAT dropped something. A downgrade happens only
    when a requirement excludes the installed version (an exact pin, a cap) or
    under a reinstall (opts.force) of a mod that requires the file.
]]
function deps.plan(manifests, opts)
    opts = opts or {}
    local cmp = opts.cmp or deps.compareVersions
    local readMeta = opts.readMeta or function(path)
        return deps.fileMeta(opts.libDir .. path:gsub('/', '\\'))
    end

    local modNames = {}
    for _, m in ipairs(manifests) do modNames[m.mod] = true end
    local function foreign(path, list)
        if not opts.owner then return false end
        local top = path:match('^([^/]+)/')
        if not top or top == opts.owner or not modNames[top] then return false end
        for _, c in ipairs(list) do
            if c.mod == opts.owner then return false end
        end
        return true
    end

    local constraints, offers, paths = {}, {}, {}
    for _, m in ipairs(manifests) do
        for path, range in pairs(m.requires) do
            if not constraints[path] then
                constraints[path] = {}
                paths[#paths + 1] = path
            end
            table.insert(constraints[path], {mod = m.mod, range = range})
        end
        for path, f in pairs(m.files) do
            if f.url then
                offers[path] = offers[path] or {}
                table.insert(offers[path], {version = f.version, compat = f.compat, url = f.url,
                                            sha256 = f.sha256, size = f.size, from = m.mod})
            end
        end
    end
    table.sort(paths)

    local result = {fetch = {}, conflicts = {}, rows = {}, newer = {}, foreign = {}, ok = true}
    for _, path in ipairs(paths) do
        local list = constraints[path]
        local function fits(meta)
            for _, c in ipairs(list) do
                if not deps.satisfies(meta, c.range, cmp) then return false end
            end
            return true
        end

        if foreign(path, list) then
            result.foreign[#result.foreign + 1] = path
            goto continue
        end

        local installed = readMeta(path)
        local row = {path = path, installed = installed and installed.version,
                     present = installed ~= nil, constraints = list}
        result.rows[#result.rows + 1] = row

        if not fits(installed) then
            local candidates = offers[path] or {}
            table.sort(candidates, function(a, b)
                local av, bv = a.version or '0', b.version or '0'
                local c = cmp(av, bv)
                if c ~= 0 then return c > 0 end
                return a.from < b.from
            end)
            local pick
            for _, cand in ipairs(candidates) do
                if fits(cand) then pick = cand break end
            end

            -- NEVER BACKWARDS: may this pick replace a newer installed copy?
            local backwards = pick and installed and installed.version
                and cmp(pick.version or '0', installed.version) < 0
            if backwards then
                local deliberate = false
                for _, c in ipairs(list) do
                    local r = deps.parseRange(c.range)
                    if (r.exact and cmp(installed.version, r.exact) ~= 0)
                        or (r.max and cmp(installed.version, r.max) >= 0)
                        or (opts.force and c.mod == opts.force) then
                        deliberate = true
                    end
                end
                if not deliberate then
                    row.action = 'newer'
                    table.insert(result.newer, {path = path, installed = installed.version, constraints = list})
                    pick = nil
                end
            end

            if row.action == 'newer' then
                -- kept as it is; reported by the caller
            elseif pick then
                row.sha256 = pick.sha256
                local direction = 'install'
                if installed then
                    direction = (installed.version and cmp(pick.version or '0', installed.version) < 0)
                        and 'downgrade' or 'update'
                end
                row.action, row.version, row.from = direction, pick.version, pick.from
                table.insert(result.fetch, {
                    path = path, url = pick.url, version = pick.version, sha256 = pick.sha256,
                    from = pick.from, installed = installed and installed.version,
                })
            else
                local detail = {}
                for _, c in ipairs(list) do
                    local ok, why = deps.satisfies(installed, c.range, cmp)
                    table.insert(detail, {mod = c.mod, range = c.range, why = not ok and why or nil})
                end
                row.action = 'conflict'
                table.insert(result.conflicts, {
                    path = path, installed = installed and installed.version, constraints = detail,
                })
                result.ok = false
            end
        else
            row.action = 'keep'
            -- Locally modified (the release's version, bytes no installed
            -- manifest offers at that version): reported and kept. Only a
            -- reinstall (force) replaces it. Two manifests may hash one
            -- version differently (a file changed without a version bump),
            -- so a match with any of them is not a modification.
            local own
            for _, cand in ipairs(offers[path] or {}) do
                if not own or (cand.version and own.version and cmp(cand.version, own.version) > 0) then own = cand end
            end
            if opts.hashOf and own and own.sha256 and installed and installed.version
                and own.version and cmp(installed.version, own.version) == 0 then
                local actual = opts.hashOf(path)
                local known = false
                for _, cand in ipairs(offers[path] or {}) do
                    if cand.sha256 == actual and cand.version and cmp(cand.version, own.version) == 0 then known = true end
                end
                if actual and not known then
                    row.action, row.sha256, row.version, row.from = 'modified', own.sha256, own.version, own.from
                    row.url = own.url
                end
            end
            -- Reinstall (opts.force = mod name): refetch that mod's own copy of
            -- a file that already fits - only a versioned one (never a
            -- presence-only file, a loaded DLL above all), and only while its
            -- copy still satisfies every installed mod.
            if opts.force then
                local own
                for _, cand in ipairs(offers[path] or {}) do
                    if cand.from == opts.force then own = cand end
                end
                if row.action == 'modified' then row.action = 'keep' end
                local ownRange
                for _, c in ipairs(list) do
                    if c.mod == opts.force then ownRange = c.range end
                end
                if own and ownRange and ownRange ~= '' and fits(own) then
                    row.action, row.version, row.from = 'reinstall', own.version, own.from
                    table.insert(result.fetch, {
                        path = path, url = own.url, version = own.version, sha256 = own.sha256,
                        from = own.from, installed = installed and installed.version, reinstall = true,
                    })
                end
            end
        end
        ::continue::
    end
    return result
end

--- One readable line per conflict, for the log and for chat.
function deps.describeConflict(c)
    local parts = {}
    for _, k in ipairs(c.constraints) do
        parts[#parts + 1] = ('%s needs %s'):format(k.mod, k.range ~= '' and k.range or 'it present')
    end
    return ('lib/%s (installed %s): %s - no available copy satisfies all of them')
        :format(c.path, tostring(c.installed or 'none'), table.concat(parts, ', '))
end

--- One readable line for a 'newer' row (plan.newer[i]).
function deps.describeNewer(n)
    local parts = {}
    for _, k in ipairs(n.constraints) do
        parts[#parts + 1] = ('%s asks for %s'):format(k.mod, k.range ~= '' and k.range or 'it present')
    end
    return ('lib/%s %s is newer than %s and says it dropped compatibility - kept, not downgraded')
        :format(n.path, tostring(n.installed), table.concat(parts, ', '))
end

-- ---------------------------------------------------------------------------
-- Applying a plan
-- ---------------------------------------------------------------------------
--[[
    applyPlan(items, cfg, onDone)

    items: {{url, target, sha256?}}, absolute targets installed in list order:
    libraries first, the entry LAST (its swap is the commit point). All are
    staged to <target>.<script>.new and every one is validated (and hash-checked)
    before any is installed; one failure leaves the install untouched.

    Several mods missing one shared file all fetch it at once: the script's
    name keeps their staged copies apart, and a target that already holds the
    wanted bytes (another mod was first, and may have the DLL loaded) counts
    as installed and is not touched.

    cfg.log, cfg.validate(item, stagedPath) -> ok, why  (extra per-item checks,
    e.g. an entry must carry the advertised version)
    cfg.beforeInstall()  once everything validated, before the first install
    cfg.timeoutMs        default 60000: the time allowed with no download
                         finishing
    cfg.concurrency      downloads at once, default 6
    cfg.partial          install every item that validated even when others
                         failed (each item stands alone: not for an entry)

    onDone(ok, message, installedCount, result): result.installed and
    result.failed list the items
]]
-- The calling script's name, as a file name part ('' outside the game).
local function stagingTag()
    if type(thisScript) ~= 'function' then return '' end
    local ok, name = pcall(function() return thisScript().name end)
    name = ok and type(name) == 'string' and name:gsub('[^%w_%-]', '') or ''
    return name ~= '' and ('.' .. name) or ''
end

function deps.applyPlan(items, cfg, onDone)
    cfg = cfg or {}
    local log = cfg.log or DEFAULT_LOG
    if #items == 0 then onDone(true, 'nothing to do', 0, {installed = {}, failed = {}}) return end

    local total = #items
    local tag = stagingTag()
    for _, item in ipairs(items) do
        item.staging = item.target .. tag .. '.new'
        item.fetchUrl, item.why = nil, nil
        local folder = item.target:match('^(.*)[\\/][^\\/]+$')
        if folder then createDirectory(folder) end
    end
    local timeoutMs = cfg.timeoutMs or 60000
    local concurrency = math.max(1, cfg.concurrency or 6)

    -- Downloads one list from the batch thread. Status 6 (end of data) means
    -- it arrived; 58 (end of download) comes after every download, failed or
    -- not, and frees its slot.
    --
    -- The callback only records; this thread starts the next download.
    -- MoonLoader runs these callbacks while holding the downloader's lock, so
    -- calling downloadUrlToFile from inside one throws "device or resource
    -- busy" (seen first on runtime 1.3.0, the first batch longer than the
    -- concurrency limit, so the first to refill a slot).
    -- begin(list) starts the first downloads at once (callers and tests see
    -- them queued on return); drive() runs the rest from the batch thread.
    local function begin(list)
        local count, finished, nextItem = #list, 0, 1
        for _, item in ipairs(list) do
            item.arrived, item.finished = nil, nil
            os.remove(item.staging)
        end
        local function finish(item)
            if item.finished then return end
            item.finished = true
            finished = finished + 1
        end
        local function start()
            while nextItem <= count and nextItem - 1 - finished < concurrency do
                local item = list[nextItem]
                nextItem = nextItem + 1
                local url = item.fetchUrl or item.url
                log('downloading ' .. url)
                downloadUrlToFile(url, item.staging, function(_, status)
                    if status == 6 then item.arrived = true; finish(item)
                    elseif status == 58 then finish(item) end
                end)
            end
        end
        start()
        return function()
            local waited, seen = 0, -1
            while finished < count and waited < timeoutMs do
                wait(100)
                start()
                if finished ~= seen then seen, waited = finished, 0 else waited = waited + 100 end
            end
            wait(250) -- settle: status 6 fires before the handle closes
        end
    end

    -- Checks one downloaded list: valid items, and the rest with item.why.
    local function check(list)
        local good, valid, bad = {}, {}, {}
        local function reject(item, why) item.why = why; bad[#bad + 1] = item end
        local hashItems, hashPaths = {}, {}
        for _, item in ipairs(list) do
            if not item.arrived then
                reject(item, item.finished and 'download failed' or 'timed out')
            else
                local ok, why
                for _ = 1, 8 do
                    ok, why = deps.validate(item.staging)
                    if ok or (why ~= 'empty file' and why ~= 'unreadable') then break end
                    wait(250)
                end
                if not ok then reject(item, why)
                else
                    good[#good + 1] = item
                    if item.sha256 then
                        hashItems[#hashItems + 1] = item
                        hashPaths[#hashPaths + 1] = item.staging
                    end
                end
            end
        end
        -- Hashing can be CPU-heavy (the pure-Lua fallback): off the game thread.
        local hashes = #hashPaths > 0 and hashStagedFiles(hashPaths) or {}
        local hashOf = {}
        for i, item in ipairs(hashItems) do hashOf[item] = hashes[i] or false end
        for _, item in ipairs(good) do
            local ok, why = true, nil
            if item.sha256 then
                local actual = hashOf[item]
                if not actual then
                    ok, why = false, 'cannot hash the download'
                elseif actual ~= item.sha256 then
                    ok, why = false, ('sha256 mismatch (got %s, expected %s)')
                        :format(actual:sub(1, 12), item.sha256:sub(1, 12))
                end
            end
            if ok and cfg.validate then ok, why = cfg.validate(item, item.staging) end
            if ok then valid[#valid + 1] = item else reject(item, why) end
        end
        return valid, bad
    end

    -- Whether the target already holds the wanted bytes.
    local function inPlace(item)
        local h = item.sha256 and hasher()
        return h and h.file(item.target) == item.sha256 or false
    end
    -- Which of a validated list are in place: only a target of the staged
    -- file's size is hashed, off the game thread.
    local function alreadyInPlace(list)
        local same, paths, done = {}, {}, {}
        for _, item in ipairs(list) do
            local size = item.sha256 and fileStamp(item.target)
            if size and size == fileStamp(item.staging) then
                same[#same + 1], paths[#paths + 1] = item, item.target
            end
        end
        for i, sha in ipairs(hashStagedFiles(paths)) do
            if sha == same[i].sha256 then done[same[i]] = true end
        end
        return done
    end

    local function fail(failed, message, count, installed)
        for _, item in ipairs(failed) do os.remove(item.staging) end
        onDone(false, message, count, {installed = installed or {}, failed = failed})
    end

    -- One thread owns the batch; downloads that stop finishing end it.
    local drive = begin(items)
    deps.thread(function()
        drive()
        local valid, failed = check(items)
        local there = {}
        for i = #failed, 1, -1 do
            local item = failed[i]
            if inPlace(item) then
                table.remove(failed, i)
                os.remove(item.staging)
                there[item], valid[#valid + 1] = true, item
            end
        end

        -- Whatever did not come from our host gets one more try from its
        -- GitHub copy (same ref, same bytes, same hash).
        local retry = {}
        for _, item in ipairs(failed) do
            local mirror = cfg.mirrors ~= false and deps.useMirrors and deps.mirrorUrl(item.url)
            if mirror then
                log(('%s: %s - trying %s'):format(item.url, tostring(item.why), mirror))
                item.fetchUrl = mirror
                retry[#retry + 1] = item
            end
        end
        if #retry > 0 then
            local kept = {}
            for _, item in ipairs(failed) do if not item.fetchUrl then kept[#kept + 1] = item end end
            begin(retry)()
            local valid2, failed2 = check(retry)
            for _, item in ipairs(valid2) do valid[#valid + 1] = item end
            for _, item in ipairs(failed2) do kept[#kept + 1] = item end
            failed = kept
        end

        local why1
        for _, item in ipairs(failed) do
            why1 = why1 or ('%s failed validation (%s)'):format(item.fetchUrl or item.url, tostring(item.why))
        end

        if #failed > 0 and not cfg.partial then
            local arrivedCount = 0
            for _, item in ipairs(items) do if item.arrived then arrivedCount = arrivedCount + 1 end end
            local message = arrivedCount < total
                and ('timed out: %d of %d downloads arrived'):format(arrivedCount, total) or why1
            fail(items, message, 0)
            return
        end

        local staged = {}
        for _, item in ipairs(valid) do if not there[item] then staged[#staged + 1] = item end end
        for item in pairs(alreadyInPlace(staged)) do there[item] = true end

        if #valid > 0 and cfg.beforeInstall then cfg.beforeInstall() end
        local installed = {}
        for _, item in ipairs(valid) do
            local ok, err = there[item], nil
            if not ok then ok, err = deps.installFile(item.staging, item.target) end
            if not ok and inPlace(item) then ok, there[item] = true, true end
            if ok then
                if there[item] then os.remove(item.staging) end
                installed[#installed + 1] = item
                log((there[item] and 'already in place: ' or 'installed ') .. item.target)
            elseif cfg.partial then
                item.why = ('could not install (%s)'):format(tostring(err))
                failed[#failed + 1] = item
                why1 = ('could not install %s (%s)'):format(item.target, tostring(err))
            else
                fail(items, ('could not install %s (%s)'):format(item.target, tostring(err)), #installed, installed)
                return
            end
        end
        if #failed > 0 then
            fail(failed, ('%d of %d file(s) failed; first: %s'):format(#failed, total, tostring(why1)), #installed, installed)
            return
        end
        onDone(true, 'installed', #installed, {installed = installed, failed = {}})
    end)
end

-- ---------------------------------------------------------------------------
-- Startup sync and release install - what the mods call
-- ---------------------------------------------------------------------------
function readState(path)
    local text = path and readAll(path)
    if not text then return {} end
    local chunk = loadstring(text, '=syncstate')
    if not chunk then return {} end
    setfenv(chunk, {})
    local ok, t = pcall(chunk)
    return (ok and type(t) == 'table') and t or {}
end

function writeState(path, t)
    if path then writeAll(path, 'return ' .. serialize(t) .. '\n') end
end

--- The sync state file (loop guards, and what a caller remembers across
--- launches; a mod running a build newer than any release records it here).
function deps.statePath(workDir)
    return (workDir or getWorkingDirectory()) .. '\\config\\akacross\\sync.lua'
end

function deps.readSyncState(workDir)
    return readState(deps.statePath(workDir))
end

function deps.writeSyncState(state, workDir)
    createDirectory((workDir or getWorkingDirectory()) .. '\\config\\akacross')
    writeState(deps.statePath(workDir), state)
end


--[[
    sync(cfg) -> true when a repair was started (the caller must stop loading:
    `function main() wait(-1) end return`)

    Before the caller's first require(): with this release's manifest
    installed, resolves every installed mod's requirements, repairs what is
    missing, stale or incompatible, and reloads. Conflicts are logged; the mod
    still tries to start. Without a manifest for the running version it first
    fetches it (the branch copy when its version matches, else the tag's) and
    reloads; failing that, selfHeal repairs missing files. On 64-bit only an
    install that came from a 64-bit release (it has such a manifest) is
    repaired: anything else was built here, and no release matches it.

    cfg:
        label, mod, version          REQUIRED
        workDir                      default getWorkingDirectory()
        reload                       REQUIRED function
        manifestUrls                 {branch url, tag url} for lib/<mod>/manifest.lua
        baseUrl, markerDir, reinstallUrl   selfHeal fallback
        files                        its list; default deps.fallbackFiles(cfg)
        log                          default print
]]
--[[
    fallbackFiles(cfg, stale) -> paths under lib/ (forward slashes), {path = url}

    What selfHeal repairs without a manifest for the running version:
      - the Lua files of a manifest installed from another version of this
        mod (`stale`), at that manifest's URLs;
      - else the modules cfg.dependencies names that are ours (akacross.*,
        <mod>.*), as require() would find them (<name>/init.lua or
        <name>.lua). Shared files come from the installed runtime manifest's
        URLs, else cfg.baseUrl.
    Lua only (selfHeal proves a download by loading it). cfg.files wins.
]]
function deps.fallbackFiles(cfg, stale)
    local out, urls, seen = {}, {}, {}
    local function add(rel, url)
        if seen[rel] or not rel:find('%.lua$') then return end
        seen[rel] = true
        out[#out + 1] = rel
        urls[rel] = url
    end
    if type(stale) == 'table' and stale.mod == cfg.mod and type(stale.files) == 'table' then
        for rel, f in pairs(stale.files) do add(rel, type(f) == 'table' and f.url or nil) end
        table.sort(out)
        return out, urls
    end
    local libDir = cfg.libDir or platform.libDir(cfg.workDir)
    local runtime = deps.loadManifest(libDir .. deps.RUNTIME .. '\\manifest.lua')
    local runtimeFiles = runtime and runtime.mod == deps.RUNTIME and runtime.files or {}
    local own = cfg.mod .. '.'
    for _, dep in ipairs(cfg.dependencies or {}) do
        local name = type(dep) == 'table' and dep.name or nil
        if type(name) == 'string' and (name:find('^akacross%.') or name:sub(1, #own) == own) then
            local base = name:gsub('%.', '/')
            local rel = base .. '.lua'
            local f = io.open(libDir .. (base .. '/init.lua'):gsub('/', '\\'), 'rb')
            if f then f:close(); rel = base .. '/init.lua' end
            local shared = runtimeFiles[rel]
            add(rel, type(shared) == 'table' and shared.url or nil)
        end
    end
    return out, urls
end

deps.RUNTIME_RELEASES = 'https://github.com/akacross/runtime/releases'

--- repairNotice(label, count, message): a failed repair said in chat once
--- SA-MP is up; the script stays parked, so the log alone went unseen
function deps.repairNotice(label, count, message)
    if type(isSampLoaded) ~= 'function' or type(sampAddChatMessage) ~= 'function' then return end
    deps.thread(function()
        if not isSampLoaded() then return end
        while not isSampAvailable() do wait(500) end
        sampAddChatMessage(('[%s] could not download %d library file(s): %s'):format(label, count, tostring(message)),
            FATAL_COLOR)
        sampAddChatMessage(('[%s] restart the game to try again, or install the shared runtime from %s')
            :format(label, deps.RUNTIME_RELEASES), FATAL_COLOR)
    end)
end

function deps.sync(cfg)
    assert(cfg and cfg.label and cfg.mod and cfg.version and cfg.reload,
        'akacross.deps.sync: label, mod, version and reload are required')
    if type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then
        return false
    end
    local log = cfg.log or DEFAULT_LOG
    local function say(fmt, ...) log(('[%s] ' .. fmt):format(cfg.label, ...)) end
    local workDir = cfg.workDir or getWorkingDirectory()
    local libDir = platform.libDir(workDir)
    local stateDir = workDir .. '\\config\\akacross'
    local statePath = stateDir .. '\\sync.lua'
    local manifestPath = libDir .. cfg.mod .. '\\manifest.lua'

    local own = deps.loadManifest(manifestPath)
    if platform.x64 and not own then return false end
    if not own or own.version ~= cfg.version then
        local state = readState(statePath)
        local key = 'manifest:' .. cfg.mod
        local urls = deps.withMirrors(cfg.manifestUrls or {})
        if #urls > 0 and state[key] ~= cfg.version then
            state[key] = cfg.version
            createDirectory(stateDir)
            writeState(statePath, state)
            say('no manifest for %s %s - fetching it', cfg.mod, cfg.version)
            local function try(i)
                if not urls[i] then
                    say('could not fetch a manifest for %s; repairing missing files only', cfg.version)
                    cfg.reload()
                    return
                end
                local staging = manifestPath .. '.new'
                createDirectory(libDir .. cfg.mod)
                os.remove(staging)
                local arrived = false
                downloadUrlToFile(urls[i], staging, function(_, status)
                    if status == 6 then arrived = true end
                end)
                -- A download that never completes falls through to the next URL.
                deps.thread(function()
                    local waited = 0
                    while not arrived and waited < 8000 do
                        wait(100)
                        waited = waited + 100
                    end
                    if arrived then wait(250) end
                    local m = arrived and deps.loadManifest(staging)
                    if m and m.mod == cfg.mod and m.version == cfg.version then
                        deps.installFile(staging, manifestPath)
                        say('manifest %s %s installed - reloading', cfg.mod, cfg.version)
                        cfg.reload()
                    else
                        os.remove(staging)
                        try(i + 1)
                    end
                end)
            end
            try(1)
            return true
        end
        if cfg.baseUrl and cfg.markerDir then
            local files, urls = cfg.files, nil
            if not files then files, urls = deps.fallbackFiles(cfg, own) end
            if #files > 0 then
                return deps.selfHeal(setmetatable({files = files, urls = urls}, {__index = cfg}))
            end
        end
        return false
    end

    local state0 = readState(statePath)
    if state0['manifest:' .. cfg.mod] then
        state0['manifest:' .. cfg.mod] = nil
        writeState(statePath, state0)
    end

    local manifests = deps.installedManifests(workDir)
    local found = false
    for _, m in ipairs(manifests) do if m.mod == cfg.mod then found = true end end
    if not found then manifests[#manifests + 1] = own end

    local plan = deps.plan(manifests, {
        libDir = libDir,
        owner = cfg.mod,
        hashOf = function(path) return deps.fileHash(libDir .. path:gsub('/', '\\'), workDir) end,
    })
    deps.flushHashCache()
    for _, c in ipairs(plan.conflicts) do say('conflict: %s', deps.describeConflict(c)) end
    for _, row in ipairs(plan.rows) do
        if row.action == 'modified' then
            say('lib/%s is modified locally (not %s as published) - left alone; Reinstall replaces it', row.path, tostring(row.version))
        end
    end
    for _, n in ipairs(plan.newer) do say('%s', deps.describeNewer(n)) end

    -- Loop guard: the same URL twice in a row means the served copy did not
    -- fix it. A file satisfied again clears its record.
    local state = readState(statePath)
    local pendingPaths, cleared = {}, false
    for _, f in ipairs(plan.fetch) do pendingPaths['file:' .. f.path] = true end
    for key in pairs(state) do
        if key:find('^file:') and not pendingPaths[key] then state[key] = nil; cleared = true end
    end
    if cleared then writeState(statePath, state) end
    if #plan.fetch == 0 then return false end

    local items = {}
    for _, f in ipairs(plan.fetch) do
        if state['file:' .. f.path] == f.url then
            say('lib/%s is still unsuitable after fetching %s - not retrying', f.path, f.url)
        else
            items[#items + 1] = {url = f.url, target = libDir .. f.path:gsub('/', '\\'), path = f.path, sha256 = f.sha256}
            say('lib/%s %s -> %s (for %s)', f.path, tostring(f.installed or 'missing'), tostring(f.version), f.from)
        end
    end
    if #items == 0 then return false end

    -- A file is marked once it is installed: the loop guard is for a served
    -- copy that installs and still does not satisfy. A failed download is
    -- not marked, so the next start tries it again.
    deps.applyPlan(items, {log = function(s) say('%s', s) end, partial = true}, function(ok, message, count, result)
        local now = readState(statePath)
        for _, item in ipairs(result and result.installed or {}) do now['file:' .. item.path] = item.url end
        for _, item in ipairs(result and result.failed or {}) do now['file:' .. item.path] = nil end
        createDirectory(stateDir)
        writeState(statePath, now)
        if ok then
            say('libraries repaired - reloading')
            cfg.reload()
            return
        end
        say('repair failed: %s', message)
        if (count or 0) > 0 then
            say('%d file(s) installed - reloading to fetch the rest', count)
            cfg.reload()
            return
        end
        deps.repairNotice(cfg.label, #items, message)
    end)
    return true
end

--[[
    prepare(cfg) -> modules, report, repairing
    Sync, then load. `repairing`: sync will reload the script, so the caller
    parks its main. cfg takes every deps.sync option plus:
        dependencies   REQUIRED  manifest passed to deps.load
        loadOptions              optional deps.load options; label defaults
                                 to cfg.label
]]
function deps.prepare(cfg)
    assert(cfg and cfg.dependencies,
        'akacross.deps.prepare: dependencies are required')

    if deps.sync(cfg) then return nil, nil, true end

    local loadOptions = cfg.loadOptions or {}
    if loadOptions.label == nil then loadOptions.label = cfg.label end
    local modules, report = deps.load(cfg.dependencies, loadOptions)
    return modules, report, false
end

--[[
    boot{mod, repo, ref, version, label, script, dependencies} -> modules, report, repairing

    What every entry's bootstrap hands over: builds the URLs pinned to this
    release's tag (a repair restores what this version shipped), the marker
    folder, the reload and the reinstall link, then runs prepare(). The entry
    still parks while repairing and ends its chunk when loading failed.
    cfg.reload (default script:reload()) and cfg.loadOptions pass through.
]]
--- released(m, workDir, entryHash) -> whether m's entry is the bytes it shipped
local function released(m, workDir, entryHash)
    if not (m.entry and m.entrySha256) then return true end
    return (entryHash or deps.fileHash)(workDir .. '\\' .. m.entry:gsub('/', '\\')) == m.entrySha256
end

--[[
    pinLeader(tag, manifests, workDir, supports, entryHash) -> the mod that
    fetches a shared pin: the first name, in order, of the installed mods
    that pin to `tag`. Every mod works it out alike, so one downloads and
    the rest wait instead of overwriting each other's staged files.
]]
function deps.pinLeader(tag, manifests, workDir, supports, entryHash)
    local names = {}
    for _, m in ipairs(manifests or {}) do
        if deps.runtimeRefOf(m) == tag and not deps.serves(supports, m) and released(m, workDir, entryHash) then
            names[#names + 1] = m.mod
        end
    end
    table.sort(names)
    return names[1]
end

--[[
    bootPin(cfg) -> true while the pin is being fetched (the script reloads).
    Installs the pin loader when this release's manifest needs a runtime the
    installed one no longer supports, and deletes pins nothing needs. One
    failed fetch runs a start on the stock runtime before trying again.
]]
function deps.bootPin(cfg)
    local workDir = cfg.workDir or (type(getWorkingDirectory) == 'function' and getWorkingDirectory())
    if not workDir then return false end
    local libDir = platform.libDir(workDir)
    local log = cfg.log or DEFAULT_LOG
    local function say(fmt, ...) log(('[%s] ' .. fmt):format(cfg.label or cfg.mod:upper(), ...)) end
    local own = deps.loadManifest(libDir .. cfg.mod .. '\\manifest.lua')
    if not own or own.version ~= cfg.version then return false end
    -- an entry that is not the released bytes (a working copy) is never pinned
    if not released(own, workDir, cfg.entryHash) then return false end
    local ok, plan = pcall(deps.pinPlan, own, {libDir = libDir})
    if not ok then say('runtime pin check failed: %s', tostring(plan)) return false end
    pcall(deps.cleanPins, libDir, deps.installedManifests(workDir))
    if not plan then return false end

    local stateDir = workDir .. '\\config\\akacross'
    local statePath = stateDir .. '\\sync.lua'
    local state = readState(statePath)
    local key = 'pin:' .. cfg.mod
    if #plan.fetch > 0 then
        if state[key] == plan.tag or type(lua_thread) ~= 'table' or type(downloadUrlToFile) ~= 'function' then
            state[key] = nil
            writeState(statePath, state)
            say('runtime %s pin is incomplete - this start uses the stock runtime', plan.tag)
            return false
        end
        state[key] = plan.tag
        createDirectory(stateDir)
        writeState(statePath, state)
        local function fetch()
            say('needs runtime %s: fetching %d file(s) into lib\\%s\\%s', plan.tag, #plan.fetch, deps.PIN_DIR, plan.tag)
            local items = {}
            for _, f in ipairs(plan.fetch) do items[#items + 1] = {url = f.url, target = f.target, path = f.path, sha256 = f.sha256} end
            deps.applyPlan(items, {log = function(s) say('%s', s) end}, function(done, message)
                -- a failure reloads too: the next start runs stock
                if done then say('runtime %s pin ready - reloading', plan.tag)
                else say('runtime %s pin failed: %s - reloading', plan.tag, tostring(message)) end
                cfg.reload()
            end)
        end
        local supports = select(2, deps.installedRuntimeApi(libDir))
        local leader = deps.pinLeader(plan.tag, deps.installedManifests(workDir), workDir, supports, cfg.entryHash) or cfg.mod
        if leader == cfg.mod then fetch() return true end
        -- another mod fetches this pin: wait for its files, else fetch after all
        say('needs runtime %s: waiting for %s to fetch it', plan.tag, leader)
        deps.thread(function()
            local waited, limit = 0, cfg.pinWaitMs or 60000
            while waited < limit do
                wait(500)
                waited = waited + 500
                local okPlan, now = pcall(deps.pinPlan, own, {libDir = libDir})
                if okPlan and now and #now.fetch == 0 then
                    say('runtime %s pin ready - reloading', plan.tag)
                    cfg.reload()
                    return
                end
            end
            fetch()
        end)
        return true
    end
    if state[key] then state[key] = nil; writeState(statePath, state) end
    deps.installPin(plan)
    say('runs on runtime %s (lib\\%s\\%s) until it updates', plan.tag, deps.PIN_DIR, plan.tag)
    return false
end

function deps.boot(cfg)
    assert(type(cfg) == 'table' and cfg.mod and cfg.repo and cfg.ref and cfg.version and cfg.dependencies,
        'akacross.deps.boot: mod, repo, ref, version and dependencies are required')
    local libUrl = cfg.repo .. '/-/raw/' .. cfg.ref .. '/' .. platform.LIB .. '/'
    local script = cfg.script
    local reload = cfg.reload or function() if script then script:reload() end end
    if deps.bootPin{mod = cfg.mod, version = cfg.version, label = cfg.label, log = cfg.log,
                    workDir = cfg.workDir, reload = reload} then
        return nil, nil, true
    end
    return deps.prepare{
        label        = cfg.label or cfg.mod:upper(),
        mod          = cfg.mod,
        version      = cfg.version,
        manifestUrls = {libUrl .. cfg.mod .. '/manifest.lua'},   -- this version's only
        baseUrl      = libUrl,
        markerDir    = (cfg.workDir or (type(getWorkingDirectory) == 'function' and getWorkingDirectory())
                        or '.') .. '\\config\\' .. cfg.mod,
        reinstallUrl = cfg.repo .. '/-/releases',
        reload       = cfg.reload or function() if script then script:reload() end end,
        dependencies = cfg.dependencies,
        loadOptions  = cfg.loadOptions,
        workDir      = cfg.workDir,
        log          = cfg.log,
    }
end

--[[
    Assets: the big binary files a mod draws with (autobind's skin atlas,
    fastmap's map DDS set, hud's weapon icons), keyed by their path under
    resource/, with a hash and a size. A changed hash means a republished
    asset, so it is fetched (never "locally modified"). A `lazy` asset is
    planned at startup but fetched only when something asks.

    planAssets(manifest, cfg) -> {rows, fetch, bytes}
      cfg.resourceDir  where a path resolves (default <workdir>\resource\)
      cfg.includeLazy  plan lazy assets as fetchable too
      cfg.only         a single path to consider (the lazy on-demand case)
      cfg.hashOf(path) installed hash, defaults to the cached file hash
]]
function deps.planAssets(manifest, cfg)
    cfg = cfg or {}
    local m = deps.checkManifest(manifest)
    local result = {rows = {}, fetch = {}, bytes = 0}
    if not m or type(m.assets) ~= 'table' then return result end
    local workDir = cfg.workDir or getWorkingDirectory()
    local resourceDir = cfg.resourceDir or (workDir .. '\\resource\\')
    local hashOf = cfg.hashOf or function(path)
        return deps.fileHash(resourceDir .. path:gsub('/', '\\'), workDir)
    end

    local paths = {}
    for path in pairs(m.assets) do paths[#paths + 1] = path end
    table.sort(paths)

    for _, path in ipairs(paths) do
        if not cfg.only or cfg.only == path then
            local asset = m.assets[path]
            local target = resourceDir .. path:gsub('/', '\\')
            local present = not deps.missingOrEmpty(target)
            local row = {path = path, lazy = asset.lazy and true or false,
                         size = asset.size, sha256 = asset.sha256, url = asset.url, present = present}
            local wanted
            if not present then
                row.action, wanted = 'install', true
            elseif asset.sha256 and hashOf(path) ~= asset.sha256 then
                row.action, wanted = 'update', true
            else
                row.action = 'keep'
            end
            result.rows[#result.rows + 1] = row
            if wanted and (cfg.includeLazy or cfg.only or not asset.lazy) then
                result.fetch[#result.fetch + 1] = {
                    path = path, url = asset.url, target = target, sha256 = asset.sha256,
                    size = asset.size, fallback = asset.fallback, asset = true,
                }
                result.bytes = result.bytes + (tonumber(asset.size) or 0)
            end
        end
    end
    -- Persist what this pass hashed (the 22 MB atlas is read whole); a no-op
    -- unless the cache is dirty.
    deps.flushHashCache()
    return result
end

--[[
    ensureAssets(manifest, cfg, onDone) - fetch what planAssets asks for.
    onDone(ok, message, count). A fallback (the PNG beside a DDS) is tried once
    when the primary fails. onDone never runs before ensureAssets returns:
    with nothing to fetch it still runs on its own thread after a settle, so
    every caller sees one timing (a synchronous answer once crashed hud's
    spawn path in lua51.dll).
]]
local NOTHING_SETTLE_MS = 250

function deps.ensureAssets(manifest, cfg, onDone)
    cfg = cfg or {}
    onDone = onDone or function() end
    -- planAssets flushes its own hash cache now, like planRelease does.
    local plan = deps.planAssets(manifest, cfg)
    if #plan.fetch == 0 then
        if type(lua_thread) == 'table' and lua_thread.create then
            deps.thread(function()
                wait(NOTHING_SETTLE_MS)
                onDone(true, 'nothing to fetch', 0)
            end)
        else
            onDone(true, 'nothing to fetch', 0)   -- a host test: no scheduler
        end
        return
    end

    local items = {}
    for _, f in ipairs(plan.fetch) do
        items[#items + 1] = {url = f.url, target = f.target, sha256 = f.sha256, asset = f}
    end
    deps.applyPlan(items, {log = cfg.log, timeoutMs = cfg.timeoutMs or 300000}, function(ok, message, count)
        if ok then onDone(true, message, count) return end
        -- one retry on the fallback variant (DDS -> PNG), if any entry has one
        local retry = {}
        local workDir = cfg.workDir or getWorkingDirectory()
        local resourceDir = cfg.resourceDir or (workDir .. '\\resource\\')
        for _, f in ipairs(plan.fetch) do
            if f.fallback then
                retry[#retry + 1] = {url = f.fallback.url, sha256 = f.fallback.sha256,
                    target = resourceDir .. tostring(f.fallback.path):gsub('/', '\\')}
            end
        end
        if #retry == 0 then onDone(false, message, count) return end
        deps.applyPlan(retry, {log = cfg.log, timeoutMs = cfg.timeoutMs or 300000}, function(ok2, msg2, n2)
            onDone(ok2, ok2 and 'installed the fallback variant' or msg2, n2)
        end)
    end)
end

--[[
    syncAssets(cfg, onDone) -> true when it ran, false when there is nothing
    to work from (BOOT-5).

    The installed release's manifest says what each asset should hash to;
    ensureAssets fetches what is missing or republished. False (a working
    copy, no assets in the manifest, `only` naming an asset it does not list)
    means the caller keeps its fetch-when-missing fallback. A manifest for
    another version is not used: its hashes describe that release's assets.
    With no version to compare (a host test, moondev's '') it is used.

      cfg.mod          the mod id (lib/<mod>/manifest.lua), or cfg.manifest
      cfg.version      the running version; default thisScript().version
      cfg.only         one asset path (the lazy, on-demand case)
      cfg.includeLazy  lazy assets too
      cfg.resourceDir, cfg.workDir, cfg.log, cfg.timeoutMs - as ensureAssets
    onDone(ok, message, count)
]]
function deps.syncAssets(cfg, onDone)
    cfg = cfg or {}   -- pictures and sounds: the same files on 64-bit
    local workDir = cfg.workDir or getWorkingDirectory()
    local m = cfg.manifest
    if not m and cfg.mod then
        m = deps.loadManifest(platform.libDir(workDir) .. cfg.mod .. '\\manifest.lua', true)
    end
    m = m and deps.checkManifest(m)
    if not (m and type(m.assets) == 'table' and next(m.assets)) then return false end
    local running = cfg.version
    if running == nil and type(thisScript) == 'function' then
        -- a userdata in MoonLoader (LuaScript), not a table: index it, guarded
        local ok, v = pcall(function() return thisScript().version end)
        running = ok and v or nil
    end
    if type(running) == 'string' and running ~= '' and m.version ~= running then
        local log = cfg.log or DEFAULT_LOG
        -- Worded to read as info (akacross.log levels by words; "missing"
        -- would be a warning): a working copy says this every start.
        log(('manifest is for %s %s, running %s - fetching only absent files')
            :format(tostring(m.mod), tostring(m.version), running))
        return false
    end
    if cfg.only and not m.assets[cfg.only] then return false end
    deps.ensureAssets(m, cfg, onDone)
    return true
end

-- planRelease(cfg) -> a plan with `rows` for every file, for an update window
-- to show before anything runs. Same cfg as installRelease; cfg.force
-- reinstalls.
function deps.planRelease(cfg)
    local release, bad = deps.checkManifest(cfg.manifest)
    if release and deps.wrongArch(release) then release, bad = nil, deps.wrongArch(release) end
    if not release then
        return {ok = false, invalid = bad, rows = {}, fetch = {}, conflicts = {}}
    end
    local workDir = cfg.workDir or getWorkingDirectory()
    local manifests = cfg.others or deps.installedManifests(workDir, cfg.mod)
    local list = {}
    for i, m in ipairs(manifests) do list[i] = m end
    list[#list + 1] = cfg.downgrade and deps.pinOwnFiles(release) or release
    local libDir = platform.libDir(workDir)
    local plan = deps.plan(list, {
        libDir = libDir,
        owner = cfg.mod,
        readMeta = cfg.readMeta,
        hashOf = cfg.hashOf or function(path)
            return deps.fileHash(libDir .. path:gsub('/', '\\'), workDir)
        end,
        force = cfg.force and cfg.mod or nil,
    })
    deps.flushHashCache()
    return plan
end

--[[
    pinOwnFiles(manifest) -> a copy whose requirements on the mod's own files
    (lib/<mod>/...) are exact, for going backwards: an older entry must not
    run against newer modules of its own. Shared libraries keep `>=`.
]]
function deps.pinOwnFiles(manifest)
    local own = manifest.mod .. '/'
    local copy = {}
    for k, v in pairs(manifest) do copy[k] = v end
    copy.requires = {}
    for path, range in pairs(manifest.requires) do
        local file = manifest.files[path]
        if path:sub(1, #own) == own and file and file.version then
            copy.requires[path] = '=' .. file.version
        else
            copy.requires[path] = range
        end
    end
    return copy
end

--[[
    installRelease(cfg, onDone) - an update, for every mod.

    cfg.manifest   the NEW release's manifest (update.json `modules`, decoded)
    cfg.mod, cfg.scriptPath, cfg.workDir, cfg.log, cfg.beforeInstall
    cfg.force      REINSTALL: also refetch this mod's own files that already
                   fit (see plan); the entry is always refetched
    cfg.downgrade  going back to an older release: this mod's own files are
                   pinned to that release's copies (see pinOwnFiles)

    Plans against every other installed mod plus the new manifest, refuses on
    a conflict (naming it), then stages the libraries, the new manifest.lua
    and the entry together; the entry installs last. onDone(ok, message).
]]
function deps.installRelease(cfg, onDone)
    local m, bad = deps.checkManifest(cfg.manifest)
    if not m then onDone(false, 'invalid release manifest: ' .. tostring(bad)) return end
    if m.mod ~= cfg.mod then onDone(false, 'manifest is for ' .. m.mod) return end
    local wrong = deps.wrongArch(m)
    if wrong then onDone(false, wrong) return end
    -- the shared runtime has no entry: its files and manifest are the release
    local entryless = m.mod == deps.RUNTIME and m.entry == nil
    if not m.entryUrl and not entryless then onDone(false, 'manifest has no entryUrl') return end

    local plan = deps.planRelease(cfg)
    local workDir = cfg.workDir or getWorkingDirectory()
    local libDir = platform.libDir(workDir)
    if not plan.ok then
        local lines = {}
        for _, c in ipairs(plan.conflicts) do lines[#lines + 1] = deps.describeConflict(c) end
        onDone(false, 'the update cannot be installed without breaking a requirement: ' .. table.concat(lines, '; '))
        return
    end

    local items = {}
    for _, f in ipairs(plan.fetch) do
        items[#items + 1] = {url = f.url, target = libDir .. f.path:gsub('/', '\\'), sha256 = f.sha256}
    end
    if not entryless then
        items[#items + 1] = {url = m.entryUrl, target = cfg.scriptPath, entry = true, sha256 = m.entrySha256}
    end

    deps.applyPlan(items, {
        log = cfg.log,
        beforeInstall = cfg.beforeInstall,
        validate = function(item, staged)
            if not item.entry then return true end
            local text = readAll(staged) or ''
            if not text:find(m.version, 1, true) then return false, 'entry does not carry ' .. m.version end
            return true
        end,
    }, function(ok, message, count)
        if ok then
            createDirectory(libDir .. cfg.mod)
            deps.writeManifest(libDir .. cfg.mod .. '\\manifest.lua', m)
        end
        onDone(ok, message, count)
    end)
end

return deps
