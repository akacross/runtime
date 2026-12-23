-- The 32-bit and the 64-bit game never take each other's files.
--
--     luajit tools/arch_test.lua            both games
--
-- Runs the real akacross.updater and akacross.deps against a fake moonloader
-- folder and a fake download server; each game is its own process
-- (AKACROSS_ARCH, see akacross.platform). Every URL asked for is recorded.
io.stdout:setvbuf('line')
local here = debug.getinfo(1, 'S').source:sub(2):match('(.*[/\\])') or './'
local arch = ...
if not arch then
    local bad = 0
    for _, a in ipairs({'x86', 'x64'}) do
        local r = os.execute(("AKACROSS_ARCH=%s luajit '%sarch_test.lua' %s"):format(a, here, a))
        if r ~= 0 and r ~= true then bad = bad + 1 end
    end
    os.exit(bad == 0 and 0 or 1)
end
package.path = here .. '../lib/?.lua;' .. here .. '../lib/?/init.lua;' .. package.path

local passed, failed = 0, 0
local function ok(cond, what)
    if cond then passed = passed + 1 else failed = failed + 1; io.write(('  FAIL (%s): %s\n'):format(arch, what)) end
end
local function eq(a, b, what) ok(a == b, ('%s (got %s, want %s)'):format(what, tostring(a), tostring(b))) end

-- ------------------------------------------------------------ the fake game
local realOpen, realRemove, realRename = io.open, os.remove, os.rename
local function unix(p) return (tostring(p):gsub('\\', '/')) end
io.open = function(p, m) return realOpen(unix(p), m) end
os.remove = function(p) return realRemove(unix(p)) end
os.rename = function(a, b) return realRename(unix(a), unix(b)) end
local realLoadfile = loadfile
loadfile = function(p) return realLoadfile(unix(p)) end
local function read(p) local f = io.open(p, 'rb'); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function mkdir(p) os.execute(("mkdir -p '%s'"):format(unix(p))) end
local function write(p, s) mkdir(unix(p):match('^(.*)/')); local f = assert(io.open(p, 'wb')); f:write(s); f:close() end

local TMP = os.tmpname(); realRemove(TMP); mkdir(TMP)
local WD
local threads = {}
lua_thread = {create = function(fn, ...)
    local co, args = coroutine.create(fn), {...}
    threads[#threads + 1] = {co = co, args = args}
    return {}
end}
function wait() coroutine.yield() end
local function pump()
    for _ = 1, 20000 do
        if #threads == 0 then return end
        local t = table.remove(threads, 1)
        local good, err = coroutine.resume(t.co, unpack(t.args))
        if not good then error('thread: ' .. tostring(err)) end
        t.args = {}
        if coroutine.status(t.co) ~= 'dead' then threads[#threads + 1] = t end
    end
end
function getWorkingDirectory() return WD end
function createDirectory(p) mkdir(p); return true end
function doesFileExist(p) return read(p) ~= nil end
do -- findFirstFile over a folder's names
    local lists = {}
    function findFirstFile(pattern)
        local names, p = {}, io.popen(("ls -1 '%s' 2>/dev/null"):format(unix(pattern):gsub('%*$', '')))
        for n in p:lines() do names[#names + 1] = n end
        p:close()
        if #names == 0 then return nil end
        lists[#lists + 1] = {names = names, at = 1}
        return #lists, names[1]
    end
    function findNextFile(h) local l = lists[h]; l.at = l.at + 1; return l.names[l.at] end
    function findClose() end
end

-- JSON is only a transport here: the fake server's update files are Lua tables
-- by name, behind a `{` so the updater hands them to decodeJson.
local documents = {}
function decodeJson(text) return documents[text:match('^{(.-)}$')] or error('not json') end

local server, asked = {}, {}
function downloadUrlToFile(url, path, callback)
    asked[#asked + 1] = url
    write(path, server[url] or '<html>404</html>')
    callback(1, 6); callback(1, 58)
    return 1
end

local deps, updater, hash, platform
local HOST = 'https://updates.akacross.com/akacross/'
local GAME = {x86 = {lib = 'lib', json = 'update.json', bits = '32-bit'}, x64 = {lib = 'lib64', json = 'update64.json', bits = '64-bit'}}
local OTHER = arch == 'x86' and 'x64' or 'x86'
local mine, theirs = GAME[arch], GAME[OTHER]
local DLL = {x86 = assert(read(here .. '../lib/akacross/net.dll')), x64 = assert(read(here .. '../lib64/crypto_lua.dll'))}

local function file(a, version, url, bytes)
    server[url] = bytes
    return {version = version, url = url, sha256 = hash.sha256(bytes), size = #bytes}
end
-- one release of mod `demo`: an entry, a Lua file both games share, a DLL per game
local function release(a, version, dll)
    local tag = HOST .. 'demo/-/raw/v' .. version .. '/'
    local entry = ("script_version('%s') -- demo"):format(version)
    server[tag .. 'demo.lua'] = entry
    return {
        schema = 1, mod = 'demo', version = version, arch = a == 'x64' and 'x64' or nil,
        entry = 'demo.lua', entryUrl = tag .. 'demo.lua', entrySha256 = hash.sha256(entry),
        files = {
            ['demo/core.lua'] = file(a, version, tag .. 'lib/demo/core.lua', ("return {_VERSION = '%s'}"):format(version)),
            ['demo/native.dll'] = file(a, nil, tag .. GAME[a].lib .. '/demo/native.dll', dll or DLL[a]),
        },
        requires = {['demo/core.lua'] = '>=' .. version, ['demo/native.dll'] = ''},
    }
end
local function publish(a, version, manifestArch)
    local name = ('doc-%s-%s'):format(a, version)
    documents[name] = {version = version, modules = release(manifestArch or a, version), files = {'demo/core.lua'}}
    server[HOST .. 'demo/-/raw/main/' .. GAME[a].json] = '{' .. name .. '}'
end
local function reset()
    server, asked, threads, documents = {}, {}, {}, {}
    WD = ('%s/%d'):format(TMP, math.random(1e9)); mkdir(WD)
    for name in pairs(package.loaded) do if name:find('^akacross') then package.loaded[name] = nil end end
    platform, hash = require('akacross.platform'), require('akacross.hash')
    deps, updater = require('akacross.deps'), require('akacross.updater')
end
local said
local function flow(version)
    said = {}
    write(WD .. '/demo.lua', ("script_version('%s')"):format(version))
    return updater.release{label = 'Demo', mod = 'demo', version = version, scriptPath = WD .. '\\demo.lua',
        repo = HOST .. 'demo', runtime = false, reload = function() said.reloaded = true end,
        say = function(t) said[#said + 1] = t end}
end
local function installManifest(m) mkdir(WD .. '/' .. mine.lib .. '/demo'); deps.writeManifest(WD .. '/' .. mine.lib .. '/demo/manifest.lua', m) end
local function lib(p) return WD .. '/' .. mine.lib .. '/' .. p end
local function sync(version)
    local reloaded = false
    local started = deps.boot and deps.sync{label = 'DEMO', mod = 'demo', version = version, reload = function() reloaded = true end,
        manifestUrls = {HOST .. 'demo/-/raw/v' .. version .. '/' .. mine.lib .. '/demo/manifest.lua'},
        baseUrl = HOST .. 'demo/-/raw/v' .. version .. '/' .. mine.lib .. '/', markerDir = WD .. '\\config\\demo',
        dependencies = {{name = 'demo.core'}}, log = function() end}
    pump()
    return started, reloaded
end
-- nothing asked for belongs to the other game
local function clean(what)
    for _, url in ipairs(asked) do
        local wrong = url:find('/' .. theirs.json, 1, true)
            or (arch == 'x86' and url:find('/lib64/', 1, true))
            or (arch == 'x64' and (url:find('/lib/.+%.dll$') or url:find('/lib/[^/]+/manifest%.lua$') or url:find('%.txt$')))
        ok(not wrong, what .. ' asked for the other game\'s ' .. url)
    end
end
local printed = print
local function quiet(fn) print = function() end; local r = {pcall(fn)}; print = printed; if not r[1] then ok(false, tostring(r[2])) end end

-- ------------------------------------------------------------------ the game
reset()
eq(platform.ARCH, arch, 'the game')
eq(platform.LIB, mine.lib, 'its library folder')
eq(platform.UPDATE_JSON, mine.json, 'its release file')
eq(deps.dllArch(here .. '../lib/akacross/net.dll'), 'x86', 'a 32-bit DLL is recognised')
eq(deps.dllArch(here .. '../lib64/crypto_lua.dll'), 'x64', 'a 64-bit DLL is recognised')
eq(deps.dllArch(here .. '../lib/akacross/deps.lua'), nil, 'Lua is no DLL')
ok(not deps.checkManifest({schema = 1, mod = 'demo', version = '1', files = {}, requires = {}, arch = 'arm'}), 'an unknown arch is refused')

-- --------------------------------------------------------------- the updater
quiet(function() -- both games published: each takes its own
    reset(); publish('x86', '2.0'); publish('x64', '2.0')
    local r = flow('1.0'); r:check(true); pump()
    eq(r.status, 'new_version', 'an update is found')
    r:install(false); pump()
    ok(said.reloaded, 'the update installs: ' .. tostring(said[#said]))
    eq(read(lib('demo/native.dll')), DLL[arch], 'with this game\'s DLL')
    ok(read(WD .. '/demo.lua'):find('2.0', 1, true), 'and the entry')
    local m = deps.loadManifest(lib('demo/manifest.lua'))
    eq(m and (m.arch or 'x86'), arch, 'and this game\'s manifest')
    ok(not read(WD .. '/' .. theirs.lib .. '/demo/native.dll'), 'the other folder stays empty')
    clean('an update')
end)
quiet(function() -- only the other game has a release
    reset(); publish(OTHER, '2.0')
    server[HOST .. 'demo/-/raw/main/demo.txt'] = arch == 'x64' and 'version: 2.0' or nil
    local r = flow('1.0'); r.installWhenFound = true; r:check(true); pump()
    ok(r.status == 'unpublished' or r.status == 'failed', 'nothing to update to: ' .. r.status)
    r:install(true); pump()
    ok(not said.reloaded and read(WD .. '/demo.lua'):find('1.0', 1, true), 'nothing is installed')
    clean('a check without a release')
end)
quiet(function() -- the other game's manifest under this game's name
    reset(); publish(arch, '2.0', OTHER)
    server[HOST .. 'demo/-/raw/main/demo.txt'] = 'version: 2.0'
    server[HOST .. 'demo/-/raw/main/demo.lua'] = "script_version('2.0')"
    local r = flow('1.0'); r.installWhenFound = true; r:check(true); pump()
    eq(r.status, 'unpublished', 'a release marked for the other game')
    ok(not said.reloaded and read(WD .. '/demo.lua'):find('1.0', 1, true), 'is not installed, nor its entry alone')
    local done, why
    deps.installRelease({manifest = release(OTHER, '2.0'), mod = 'demo', scriptPath = WD .. '\\demo.lua'}, function(a, b) done, why = a, b end)
    pump()
    eq(done, false, 'installRelease refuses it'); ok(tostring(why):find(theirs.bits, 1, true), 'and says why: ' .. tostring(why))
    ok(not deps.planRelease({manifest = release(OTHER, '2.0'), mod = 'demo'}).ok, 'planRelease too')
end)
if arch == 'x64' then quiet(function() -- a 64-bit release file that names no files
    reset(); documents.bare = {version = '2.0', files = {'demo/core.lua'}}
    server[HOST .. 'demo/-/raw/main/update64.json'] = '{bare}'
    server[HOST .. 'demo/-/raw/main/demo.lua'] = "script_version('2.0')"
    local r = flow('1.0'); r:check(true); pump()
    eq(r.status, 'unpublished', 'a 64-bit release without a manifest is none')
    r.content, r.status = {version = '2.0', files = {'demo/core.lua'}}, 'new_version'
    r:install(false); pump()
    ok(read(WD .. '/demo.lua'):find('1.0', 1, true), 'and its file list is not installed')
    clean('a bare 64-bit release')
end) end
quiet(function() -- the older flow (updater.new)
    reset(); publish(OTHER, '2.0')
    if arch == 'x64' then server[HOST .. 'demo/-/raw/main/demo.txt'] = 'version: 2.0' end
    write(WD .. '/demo.lua', "script_version('1.0')")
    local offered
    local u = updater.new{label = 'Demo', scriptPath = WD .. '\\demo.lua', version = '1.0', mod = 'demo', reload = function() end,
        versionFile = WD .. '\\config\\demo.txt', versionUrl = HOST .. 'demo/-/raw/main/demo.txt', scriptUrl = HOST .. 'demo/-/raw/main/demo.lua',
        manifestUrl = HOST .. 'demo/-/raw/main/update.json', onAvailable = function(v) offered = v end}
    u:check(true); pump()
    eq(offered, nil, 'updater.new offers nothing of the other game')
    if arch == 'x64' then u:install(); pump(); ok(read(WD .. '/demo.lua'):find('1.0', 1, true), 'and installs no bare entry') end
    clean('updater.new')
    server[HOST .. 'demo/-/raw/main/demo.lua'] = "script_version('2.0')"
    if arch == 'x64' then u:install(); pump(); ok(read(WD .. '/demo.lua'):find('1.0', 1, true), 'nor one the server has') end
    publish(arch, '2.0', OTHER); server[HOST .. 'demo/-/raw/main/demo.txt'] = 'version: 2.0'; u:check(true); pump()
    eq(offered, nil, 'updater.new ignores a release marked for the other game')
    asked = {}; publish(arch, '3.0'); u:check(true); pump()
    eq(offered, '3.0', 'updater.new offers this game\'s release'); clean('updater.new')
end)

-- ----------------------------------------------------------- the auto repair
quiet(function() -- a missing file and a DLL of the other game
    reset(); local m = release(arch, '1.0'); release(OTHER, '1.0'); installManifest(m)
    write(WD .. '/demo.lua', "script_version('1.0')")
    write(lib('demo/native.dll'), DLL[OTHER])
    local started, reloaded = sync('1.0')
    ok(started and reloaded, 'a repair runs')
    eq(#asked, 2, 'both files are fetched'); clean('a repair')
    eq(read(lib('demo/native.dll')), DLL[arch], 'the other game\'s DLL is replaced')
    ok(read(lib('demo/core.lua')), 'the missing file is back')
    asked = {}; started = sync('1.0')
    ok(not started and #asked == 0, 'and the next start has nothing to do')
end)
quiet(function() -- many mods miss one shared DLL and all fetch it at once
    reset()
    local shared = file(arch, nil, HOST .. 'runtime/-/raw/v1.0/' .. mine.lib .. '/shared.dll', DLL[arch])
    local mods, download, remove, open = {'one', 'two', 'three', 'four', 'five'}, downloadUrlToFile, os.remove, io.open
    for _, mod in ipairs(mods) do
        write(WD .. '/' .. mod .. '.lua', "script_version('1.0')")
        mkdir(WD .. '/' .. mine.lib .. '/' .. mod)
        deps.writeManifest(lib(mod .. '/manifest.lua'), {schema = 1, mod = mod, version = '1.0', arch = arch == 'x64' and 'x64' or nil,
            entry = mod .. '.lua', files = {['shared.dll'] = shared}, requires = {['shared.dll'] = ''}})
    end
    -- downloads land in two halves, each mod's a little later than the last
    local order = 0
    downloadUrlToFile = function(url, path, callback)
        asked[#asked + 1] = url; order = order + 1
        local late = order * 3
        lua_thread.create(function()
            for _ = 1, late do wait() end
            local bytes = server[url] or '<html>404</html>'
            write(path, bytes:sub(1, 5000)); wait(); wait(); write(path, bytes); wait(); callback(1, 6); callback(1, 58)
        end)
    end
    -- the first mod to get it loads it: from then on Windows keeps it as it is
    local locked = false
    os.remove = function(p) if locked and unix(p):find('/shared%.dll$') then return nil, 'locked' end return remove(p) end
    io.open = function(p, m) if locked and unix(p):find('/shared%.dll$') and m == 'wb' then return nil, 'locked' end return open(p, m) end
    local reloads, notices = {}, 0
    for _, mod in ipairs(mods) do
        package.loaded['akacross.deps'] = nil   -- every script has its own Lua state
        local own = require('akacross.deps')
        own.repairNotice = function() notices = notices + 1 end
        thisScript = function() return {name = mod, version = '1.0'} end
        own.sync{label = mod, mod = mod, version = '1.0', log = function() end, reload = function() reloads[mod] = true; locked = true end}
    end
    pump()
    downloadUrlToFile, os.remove, io.open, thisScript = download, remove, open, nil
    for _, mod in ipairs(mods) do ok(reloads[mod], 'mod ' .. mod .. ' is repaired and starts') end
    eq(notices, 0, 'no repair fails')
    eq(read(lib('shared.dll')), DLL[arch], 'the shared DLL is whole')
    local left = io.popen(("find '%s' -name '*.new' | wc -l"):format(WD)):read('*n')
    eq(left, 0, 'no staged copies are left')
end)
quiet(function() -- the server hands out the other game's DLL, hash and all
    reset(); installManifest(release(arch, '1.0', DLL[OTHER]))
    write(WD .. '/demo.lua', "script_version('1.0')")
    write(lib('demo/core.lua'), "return {_VERSION = '1.0'}")
    sync('1.0')
    eq(read(lib('demo/native.dll')), nil, 'a DLL of the other game is not installed')
    eq(io.popen(("find '%s' -name '*.new' | wc -l"):format(WD)):read('*n'), 0, 'nor left behind')
end)
quiet(function() -- the other game's manifest in this game's folder
    reset(); local m = release(OTHER, '1.0'); installManifest(m)
    m.assets = {['demo/a.png'] = {url = HOST .. 'assets/-/raw/main/a.png'}}; installManifest(m)
    write(WD .. '/demo.lua', "script_version('1.0')")
    ok(not deps.loadManifest(lib('demo/manifest.lua')), 'it is not read as ours')
    eq(#deps.installedManifests(WD), 0, 'nor planned with')
    sync('1.0'); clean('a start beside it')
    if arch == 'x64' then eq(#asked, 0, 'a 64-bit build of our own is left alone') end
    asked = {}; server[HOST .. 'assets/-/raw/main/a.png'] = 'png'
    ok(deps.syncAssets{mod = 'demo', version = '1.0'}, 'its pictures are the same in both games'); pump()
    eq(read(WD .. '/resource/demo/a.png'), 'png', 'and still fetched')
end)
quiet(function() -- an entry newer than its manifest fetches this game's manifest
    reset(); installManifest(release(arch, '0.9')); release(arch, '1.0')
    write(WD .. '/demo.lua', "script_version('1.0')")
    local reloads = 0
    deps.boot{mod = 'demo', repo = HOST .. 'demo', ref = 'v1.0', version = '1.0', label = 'DEMO', dependencies = {},
        workDir = WD, reload = function() reloads = reloads + 1 end, log = function() end}
    pump()
    eq(asked[1], HOST .. 'demo/-/raw/v1.0/' .. mine.lib .. '/demo/manifest.lua', 'boot asks for this game\'s manifest'); clean('boot')
end)
quiet(function() -- akacross.platform itself missing: still the right game
    reset(); package.loaded['akacross.platform'], package.loaded['akacross.deps'], package.loaded['akacross.updater'] = {}, nil, nil
    local host = jit.arch == 'x64' and 'x64' or 'x86'
    eq(require('akacross.deps').platform.ARCH, host, 'deps falls back to LuaJIT\'s own answer')
    eq(require('akacross.updater').platform.LIB, GAME[host].lib, 'updater too')
end)

print = printed
os.execute(("rm -rf '%s'"):format(TMP))
print(('arch %s: %d passed, %d failed'):format(arch, passed, failed))
os.exit(failed == 0 and 0 or 1)
