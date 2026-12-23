-- The 64-bit release manifest of a mod, or of the shared runtime, made from its
-- 32-bit one. A 32-bit install never asks for what this writes, and a 64-bit one
-- (ReSAMP, libraries in lib64) never installs anything else.
--
--     luajit tools/manifest64.lua <mod> --root DIR [options]
--
-- Run it right after lib/akacross/test/manifest.lua wrote the 32-bit manifest,
-- on the same tree, then commit both under the one tag they name.
--
--   --root DIR          the release clone: <DIR>/lib/<mod>/manifest.lua is read
--   --runtime-root DIR  the shared runtime's tree at the tag the mod was built
--                       on (default: this repository)
--   --out FILE          default <root>/lib64/<mod>/manifest.lua
--   --update-json FILE  default <root>/update64.json
--   --lastversion V     the version this one replaces (default: the one in the
--                       update64.json being replaced)
--   --check             check only, write nothing
--   --verify            write nothing; exit 1 unless the two files already there
--                       are what this would write (publish.py runs it on a tag)
--
--     luajit tools/manifest64.lua --built-in
--
-- prints the libraries ReSAMP brings itself, one per line (release.py leaves
-- them out of the 64-bit zip).
--
-- WHAT CHANGES
--   * arch = 'x64';
--   * a file with a 64-bit version (lib64/<path>) is that one;
--   * a DLL without one (and its license text), and the libraries ReSAMP has its
--     own of, are left out;
--   * the runtime's files that exist for 64-bit only are added;
--   * the rest is the same Lua, from lib/.
--
-- WHAT IT REFUSES
--   a tree whose files are not the ones the 32-bit manifest hashed; an entry or a
--   runtime that does not know about the 64-bit game; a DLL that is not x64.
io.stdout:setvbuf('line')

-- ReSAMP's MoonLoader brings these itself (resource/moonloader/lib, or built in).
local BUILT_IN = {}
for name in ([[mimgui samp sampapi SFlua RakLua socket ssl lanes iconv mime ltn12 encoding inicfg memory
               moonloader sampfuncs vector3d vkeys windows lfs cjson game signature_scanner]]):gmatch('%S+') do
    BUILT_IN[name] = true
end
if ... == '--built-in' then
    local names = {}
    for name in pairs(BUILT_IN) do names[#names + 1] = name end
    table.sort(names)
    print(table.concat(names, '\n'))
    os.exit(0)
end

local here = debug.getinfo(1, 'S').source:sub(2):match('(.*[/\\])') or './'
package.path = here .. '../lib/akacross/?.lua;' .. here .. '../lib/?.lua;' .. package.path
local deps = require('akacross.deps')
local hash = require('akacross.hash')

local mod, opt = (...), {}
do
    local args, i = {select(2, ...)}, 1
    while i <= #args do
        local name = args[i]:match('^%-%-(.+)$')
        if name == 'check' or name == 'verify' then opt[name] = true; i = i + 1
        elseif name and args[i + 1] then opt[name:gsub('%-', '_')] = args[i + 1]; i = i + 2
        else mod = nil; break end
    end
end
if not mod or mod:sub(1, 1) == '-' or not opt.root then
    print('usage: luajit tools/manifest64.lua <mod> --root DIR [--runtime-root DIR] [--out FILE] [--update-json FILE] [--lastversion V] [--check | --verify]')
    os.exit(2)
end
local ROOT = opt.root:gsub('/$', '') .. '/'
local RUNTIME_ROOT = (opt.runtime_root or (here .. '..')):gsub('/$', '') .. '/'
local RUNTIME = mod == deps.RUNTIME

local function read(path)
    local f = io.open(path, 'rb'); if not f then return nil end
    local s = f:read('*a'); f:close(); return s
end
local problems = {}
local function problem(fmt, ...) problems[#problems + 1] = fmt:format(...) end

-- The runtime's 64-bit files: lib64/ without the sources in lib64/native.
local function runtimeFiles64()
    local list = {}
    local p = assert(io.popen(("cd '%s' && find lib64 -type f -not -path 'lib64/native/*' -not -name manifest.lua")
        :format(RUNTIME_ROOT:gsub("'", "'\\''"))))
    for line in p:lines() do list[#list + 1] = (line:gsub('^lib64/', '')) end
    p:close()
    table.sort(list)
    return list
end

local source = ROOT .. 'lib/' .. mod .. '/manifest.lua'
local m, bad = deps.loadManifest(source, true)
if not m then print(('manifest64: %s: %s'):format(source, tostring(bad))) os.exit(2) end
if (m.arch or 'x86') ~= 'x86' then print('manifest64: ' .. source .. ' is not the 32-bit manifest') os.exit(2) end

local function treeOf(rel) return rel:sub(1, 9) == 'akacross/' and RUNTIME_ROOT or ROOT end

-- where the runtime's files come from: its URLs up to lib/
local runtimeBase
for rel, f in pairs(m.files) do
    if rel:sub(1, 9) == 'akacross/' and type(f.url) == 'string' and f.url:sub(-#rel - 4) == 'lib/' .. rel then
        runtimeBase = f.url:sub(1, -#rel - 5)
        break
    end
end
if not runtimeBase then problem('%s names no runtime file: no URL to take its 64-bit files from', source) end

local out = {arch = 'x64', files = {}, requires = {}}
for k, v in pairs(m) do if out[k] == nil then out[k] = v end end

local function put64(rel, path, url, requirement)
    local meta = deps.fileMeta(path) or {}
    local sha, size = hash.file(path)
    out.files[rel] = {version = meta.version, compat = meta.compat, url = url, sha256 = sha, size = size}
    out.requires[rel] = requirement
end

-- the sources and license texts beside a DLL that is left out
local dllFolders = {}
for rel in pairs(m.files) do
    if rel:lower():find('%.dll$') and not read(treeOf(rel) .. 'lib64/' .. rel) then dllFolders[rel:match('^(.*/)') or ''] = true end
end
local function paperwork(rel)
    local folder, name = rel:match('^(.*/)([^/]+)$')
    if not folder or rel:sub(1, 9) == 'akacross/' then return false end
    return (dllFolders[folder] or folder:find('/native/$')) and (name == 'SOURCE.json' or name:find('%.txt$') or name:find('%.[ch]p?p?$')) and true
end

local dropped = {}
for rel, f in pairs(m.files) do
    local tree = treeOf(rel)
    local over = tree .. 'lib64/' .. rel
    if read(over) then
        put64(rel, over, (f.url:sub(1, -#rel - 5)) .. 'lib64/' .. rel, m.requires[rel])
    elseif rel:lower():find('%.dll$') or BUILT_IN[rel:match('^[^/%.]+')] or paperwork(rel) then
        dropped[#dropped + 1] = rel
    else
        if hash.file(tree .. 'lib/' .. rel) ~= f.sha256 then
            problem('lib/%s is not the file the 32-bit manifest was made from', rel)
        end
        out.files[rel], out.requires[rel] = f, m.requires[rel]
    end
end
if runtimeBase then
    for _, rel in ipairs(runtimeFiles64()) do
        -- a mimgui build comes whole or not at all: most of its Lua is in lib/
        local build = rel:match('^akacross/mimgui/v[%d_]+/')
        if not out.files[rel] and (not build or out.files[build .. 'init.lua']) then put64(rel, RUNTIME_ROOT .. 'lib64/' .. rel, runtimeBase .. 'lib64/' .. rel, '') end
    end
end

-- ------------------------------------------------------------------- checks
if not out.files['akacross/platform.lua'] then
    problem('no akacross/platform.lua: the runtime this was built on does not know the 64-bit game')
elseif not (read(RUNTIME_ROOT .. 'lib/akacross/platform.lua') or ''):find('M.ARCH', 1, true) then
    problem('akacross/platform.lua is too old to tell the releases apart')
end
if not RUNTIME then
    local entry = read(ROOT .. m.entry)
    if not entry then problem('cannot read %s', m.entry)
    else
        if hash.file(ROOT .. m.entry) ~= m.entrySha256 then
            problem('%s is not the file the 32-bit manifest was made from', m.entry)
        end
        if entry:find('local function bootstrapDeps', 1, true)
            and not entry:find("not (jit and jit.arch == 'x64') and bootstrapDeps()", 1, true) then
            problem('%s runs the 32-bit bootstrap in every game: it is not ported to 64-bit', m.entry)
        end
    end
end
for rel, f in pairs(out.files) do
    local path = treeOf(rel) .. (f.url:find('/lib64/' .. rel, 1, true) and 'lib64/' or 'lib/') .. rel
    if not read(path) then path = RUNTIME_ROOT .. 'lib64/' .. rel end
    local arch = deps.dllArch(path)
    if arch and arch ~= 'x64' then problem('%s is a DLL for %s, not x64', path, arch) end
    if not f.sha256 then problem('%s has no hash', rel) end
end
local okShape, why = deps.checkManifest(out)
if not okShape then problem('the result is not a manifest: %s', tostring(why)) end

table.sort(problems); table.sort(dropped)
for _, p in ipairs(problems) do print('  FAIL  ' .. p) end
local count = 0
for _ in pairs(out.files) do count = count + 1 end
print(('manifest64 %s %s: %d file(s), %d left out, %d problem(s)'):format(mod, tostring(m.version), count, #dropped, #problems))
if #problems > 0 then os.exit(1) end
if opt.check then os.exit(0) end

-- ------------------------------------------------------------------ writing
local function mkdirFor(path)
    local dir = path:match('^(.*)/[^/]+$')
    if dir then os.execute(("mkdir -p '%s'"):format((dir:gsub("'", "'\\''")))) end
end
local function encode(v, indent)
    local t = type(v)
    if t == 'string' then
        return '"' .. v:gsub('[%c"\\]', function(c) return ('\\u%04x'):format(c:byte()) end) .. '"'
    elseif t == 'number' or t == 'boolean' then return tostring(v)
    elseif t ~= 'table' then return 'null' end
    local inner, list, open, close = indent .. '    ', {}, '{', '}'
    if #v > 0 then
        open, close = '[', ']'
        for i, x in ipairs(v) do list[i] = inner .. encode(x, inner) end
    else
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys)
        for i, k in ipairs(keys) do list[i] = inner .. encode(k, inner) .. ': ' .. encode(v[k], inner) end
    end
    if #list == 0 then return '{}' end
    return open .. '\n' .. table.concat(list, ',\n') .. '\n' .. indent .. close
end

local outPath = opt.out or (ROOT .. 'lib64/' .. mod .. '/manifest.lua')
local jsonPath = opt.update_json or (ROOT .. 'update64.json')
local before = read(jsonPath) or ''
-- a top-level string of that file: the only ones four spaces in
local function header(key) return before:match('\n    "' .. key .. '": "([^"]+)"') end
if opt.verify then
    local wrong = {}
    if read(outPath) ~= deps.manifestText(out) then wrong[#wrong + 1] = outPath end
    if header('version') ~= m.version or header('arch') ~= 'x64'
        or not before:find('\n    "modules": ' .. encode(out, '    ') .. ',\n', 1, true) then
        wrong[#wrong + 1] = jsonPath
    end
    for _, path in ipairs(wrong) do print('  FAIL  ' .. path .. (read(path) and ' is not made from this tree: run manifest64.lua again' or ' is missing')) end
    os.exit(#wrong == 0 and 0 or 1)
end
-- as lib/akacross/test/manifest.lua has it: the version this one replaces, and
-- autobind's is kept (it is main's, not beta's)
local previous, last = header('version'), header('lastversion')
mkdirFor(outPath); mkdirFor(jsonPath)
assert(deps.writeManifest(outPath, out), 'cannot write ' .. outPath)
local f = assert(io.open(jsonPath, 'wb'))
f:write(encode({
    arch = 'x64', version = m.version, updatedBy = 'akacross',
    lastversion = opt.lastversion or ((mod == 'autobind' or previous == m.version) and last) or previous,
    date = os.date('%m/%d/%y'), time = os.date('%H:%M'), timestamp = os.time(), modules = out,
}, '') .. '\n')
f:close()
print(('  -> %s\n  -> %s'):format(outPath, jsonPath))
