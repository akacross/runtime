--[[
    akacross.fonts - a Windows font FAMILY NAME to a .ttf file on disk, for
    ImGui (AddFontFromFileTTF wants a path; GDI took a family and always
    returned something). hud's own default asks for 'Aerial', so exact
    matching alone is not enough.

    It reads the Fonts directory, not the registry (no ffi): Microsoft's
    filenames are the family's stem without spaces plus a style suffix
    (arial arialbd ariali arialbi, verdana verdanab verdanai verdanaz, ...).
    A font whose file is named nothing like its family is not found by name.

    resolve() falls through aliases, a prefix match, fonts every Windows
    install has, then any file - never a SYMBOL font (Webdings, Symbol, icon
    packs) as a substitute: ImGui bakes those to zero glyphs and crashes
    drawing them. A directory with nothing else resolves to nil (no text).
]]

local M = { _VERSION = '0.1.4' }
-- Logs through akacross.log when it loads, else print.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('fonts') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[fonts] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end


-- ---------------------------------------------------------------------------
-- Environment
-- ---------------------------------------------------------------------------
-- Injected (setup), like the natives in akacross.render and akacross.draw:
-- getFolderPath(0x14) is CSIDL_FONTS, lfs walks it, and the host tests have
-- neither.
local env = {
    dir = nil,      -- the fonts directory, with its trailing separator
    list = nil,     -- function() -> array of filenames in it
    lfs = nil,      -- the lfs module, or something shaped like it
    read = nil,     -- function(path, bytes, from) -> `bytes` of a file from offset `from`
}

local function defaultDir()
    local ok, path = pcall(function() return _G['getFolderPath'](0x14) end)
    if ok and type(path) == 'string' and path ~= '' then
        if not path:find('[\\/]$') then path = path .. '\\' end
        return path
    end
    return nil
end

-- lfs.dir returns an iterator AND the directory handle it reads; the iterator
-- needs the handle as its argument, hence `for name in iter, state`.
local function defaultList()
    local dir = env.dir
    if not dir then return {} end

    local lfs = env.lfs
    if lfs == nil then
        local okLfs, mod = pcall(require, 'lfs')
        lfs = okLfs and mod or false
        env.lfs = lfs
    end
    if type(lfs) ~= 'table' or type(lfs.dir) ~= 'function' then return {} end

    local okIter, iter, state = pcall(lfs.dir, dir)
    if not okIter or type(iter) ~= 'function' then return {} end

    local names = {}
    local okWalk = pcall(function()
        for name in iter, state do
            if type(name) == 'string' then names[#names + 1] = name end
        end
    end)
    if not okWalk then return {} end
    return names
end

-- `bytes` of a file from offset `from` (default 0), or nil. Capped: a name
-- table is a few KB, a .ttc tens of MB.
local function defaultRead(path, bytes, from)
    local f = io.open(path, 'rb')
    if not f then return nil end
    if from and from > 0 then
        local okSeek, pos = pcall(f.seek, f, 'set', from)
        if not okSeek or pos ~= from then f:close(); return nil end
    end
    local ok, data = pcall(f.read, f, bytes)
    f:close()
    if not ok or type(data) ~= 'string' then return nil end
    return data
end

env.dir = defaultDir()
env.list = defaultList
env.read = defaultRead

-- setup{dir =, list =, lfs =} - override any of them (the test seam).
-- `list = false` restores the real walker, so a test can run it over a fake lfs.
function M.setup(opts)
    if opts then
        if opts.dir ~= nil then env.dir = opts.dir end
        if opts.list == false then env.list = defaultList
        elseif opts.list ~= nil then env.list = opts.list end
        if opts.lfs ~= nil then env.lfs = opts.lfs end
        if opts.read == false then env.read = defaultRead
        elseif opts.read ~= nil then env.read = opts.read end
    end
    M.rescan()
    return M
end

-- ---------------------------------------------------------------------------
-- The stem index
-- ---------------------------------------------------------------------------
-- normalised stem -> filename: lower case, no spaces, no extension. Font
-- extensions only (the directory also holds .fon bitmaps and desktop.ini).
local FONT_EXT = {ttf = true, otf = true, ttc = true}

local stems = nil     -- built lazily; nil means "not scanned yet"
local anyFile = nil   -- the first font file seen, for the last-resort fallback
-- The picker's list ("The name INSIDE the file"), dropped with the index; up
-- here because rescan clears it.
local families = nil
local familySkipped = 0

local function normalise(name)
    if type(name) ~= 'string' then return '' end
    return (name:lower():gsub('[%s_%-]', ''))
end

--[[
    Fonts with no Latin or Cyrillic: Webdings, Wingdings, Symbol, Marlett, and
    icon fonts mods drop beside them (fa-solid-900.ttf). ImGui bakes one to a
    face with zero glyphs and AddText then dereferences a null FallbackGlyph.
    So one is never chosen as a substitute (prefix match, fallback chain, last
    resort); a family that names one exactly is still honoured, and
    akacross.draw_imgui refuses the empty bake on its side.
]]
M.SYMBOL_STEMS = {
    webdings = true, wingdings = true, wingdings2 = true, wingdings3 = true,
    wingding = true, wingdng2 = true, wingdng3 = true,   -- the 8.3 names Windows ships
    symbol = true, marlett = true, mtextra = true, opensymbol = true,
    bookshelfsymbol7 = true, bssym7 = true, msoutlook = true,
    segoemdl2assets = true, segmdl2 = true, segoefluenticons = true,
    holomdl2assets = true, segoeuiemoji = true, segoeuisymbol = true,
    seguiemj = true, seguisym = true,
}

-- Icon fonts by naming habit, matched against the normalised stem
-- (`fa-solid-900.ttf` -> `fasolid900`).
M.SYMBOL_PATTERNS = {
    'fontawesome', '^fasolid', '^fabrands', '^faregular', '^falight',
    'materialicons', 'materialsymbols', 'icomoon', 'glyphicons', 'codicon',
    'nerdfont', 'fontello', 'iconfont', 'octicons', 'feathericons',
}

--- Is this normalised stem a face that cannot draw a word?
local function isSymbolStem(stem)
    if M.SYMBOL_STEMS[stem] then return true end
    for i = 1, #M.SYMBOL_PATTERNS do
        if stem:find(M.SYMBOL_PATTERNS[i]) then return true end
    end
    return false
end
M.isSymbolStem = isSymbolStem   -- exported for the test; nothing else needs it

local function rescan()
    stems, anyFile = {}, nil
    -- The family list is derived from the index, so it cannot outlive it.
    families, familySkipped = nil, 0
    if not env.dir or not env.list then return end
    local okList, names = pcall(env.list)
    if not okList or type(names) ~= 'table' then return end
    for i = 1, #names do
        local name = names[i]
        local stem, ext = name:match('^(.*)%.([^.]+)$')
        if stem and FONT_EXT[ext:lower()] then
            local key = normalise(stem)
            -- First wins: the listing has no reliable order, and a family must
            -- not switch files between sessions.
            if key ~= '' and not stems[key] then stems[key] = name end
            -- The last resort must be able to draw a letter.
            if not anyFile and not isSymbolStem(key) then anyFile = name end
        end
    end
end

--- Re-read the directory. Called by setup(); a caller with a font installed
--- mid-session can call it too.
function M.rescan()
    rescan()
    -- An empty index means every family resolves to nil: said once, with
    -- the path.
    if not next(stems) and not M._warnedEmpty then
        M._warnedEmpty = true
        L.warn(('no font files found in %s - text will not draw')
            :format(tostring(env.dir)))
    end
    -- Files, but none with letters (see isSymbolStem): also said once.
    if next(stems) and not anyFile and not M._warnedSymbolOnly then
        M._warnedSymbolOnly = true
        L.warn(('%s holds only symbol and icon fonts - none of '
               .. 'them can draw text, so no family will resolve')
            :format(tostring(env.dir)))
    end
    return M
end

local function index()
    if stems == nil then rescan() end
    return stems
end

local function pathOf(filename)
    if not filename then return nil end
    return (env.dir or '') .. filename
end

-- ---------------------------------------------------------------------------
-- Aliases
-- ---------------------------------------------------------------------------
-- Known misspellings that GDI substituted silently (hud's default 'Aerial').
-- Literal on purpose: a fuzzy matcher would pick faces nobody chose.
M.ALIASES = {
    aerial      = 'arial',
    ariel       = 'arial',
    arail       = 'arial',
    tahome      = 'tahoma',
    verdanna    = 'verdana',
    couriernew  = 'cour',
    timesnewroman = 'times',
    segoe       = 'segoeui',
    trebuchetms = 'trebuc',
}

-- Families every Windows install has, in order. Arial first: what GDI
-- substitutes toward.
M.FALLBACKS = {'arial', 'tahoma', 'verdana', 'segoeui', 'trebuc', 'times', 'cour'}

-- ---------------------------------------------------------------------------
-- Style suffixes
-- ---------------------------------------------------------------------------
-- Per style a list tried in order (Verdana Bold is `verdanab`, Arial Bold
-- `arialbd`), ending in '' so a family without that style draws upright.
local SUFFIXES = {
    regular    = {''},
    bold       = {'bd', 'b', 'bold', ''},
    italic     = {'i', 'it', 'italic', ''},
    bolditalic = {'bi', 'z', 'bdi', 'bolditalic', ''},
}

local function styleKey(bold, italic)
    if bold and italic then return 'bolditalic' end
    if bold then return 'bold' end
    if italic then return 'italic' end
    return 'regular'
end

-- The base stem: exact, else the longest indexed stem the family starts with
-- (`consolas` -> `consola`), at least four characters long.
local function baseStem(family)
    local map = index()
    local key = normalise(family)
    if key == '' then return nil end
    if map[key] then return key, 'exact' end

    local alias = M.ALIASES[key]
    if alias and map[alias] then return alias, 'alias' end

    -- A prefix match is a guess, so it never lands on a symbol face
    -- (`Wingdings Pro` starts with `wingdings`).
    local best
    for stem in pairs(map) do
        if #stem >= 4 and #stem <= #key and key:sub(1, #stem) == stem
           and not isSymbolStem(stem) then
            if not best or #stem > #best then best = stem end
        end
    end
    if best then return best, 'prefix' end
    return nil
end

-- ---------------------------------------------------------------------------
-- The name INSIDE the file
-- ---------------------------------------------------------------------------
--[[
    A picker needs real family names, not stems: `trebuc` stored in a config
    would reach GDI, which matches family names and would substitute. The name
    comes from the file's sfnt `name` table (nameID 1, what GDI selects on),
    by plain string arithmetic. Lazy and cached - hundreds of file opens -
    until rescan.
]]
local MAX_DIR_BYTES = 64 * 1024      -- header + table directory; a huge overestimate
local MAX_NAME_BYTES = 128 * 1024    -- a `name` table with every language in it

local function u16(str, i)
    local a, b = str:byte(i), str:byte(i + 1)
    if not b then return nil end
    return a * 256 + b
end

local function u32(str, i)
    local a, b = u16(str, i), u16(str, i + 2)
    if not b then return nil end
    return a * 65536 + b
end

-- UTF-16BE (platforms 3 and 0) to the ASCII a family name is made of; other
-- characters become '?'.
local function fromUTF16BE(str)
    local out = {}
    for i = 1, #str - 1, 2 do
        local c = str:byte(i) * 256 + str:byte(i + 1)
        if c == 0 then break end
        out[#out + 1] = (c >= 32 and c < 127) and string.char(c) or '?'
    end
    return table.concat(out)
end

local function fromLatin1(str)
    local out = {}
    for i = 1, #str do
        local c = str:byte(i)
        if c == 0 then break end
        out[#out + 1] = (c >= 32 and c < 127) and string.char(c) or '?'
    end
    return table.concat(out)
end

-- How much a name record is wanted (nil: no use). Windows/UCS-2/en-US, what
-- GDI reads, wins outright.
local function recordScore(platformID, encodingID, languageID)
    if platformID == 3 and encodingID == 1 and languageID == 0x0409 then return 100 end
    if platformID == 3 and encodingID == 1 then return 80 end
    if platformID == 3 and encodingID == 10 then return 70 end
    if platformID == 0 then return 60 end
    if platformID == 1 and languageID == 0 then return 40 end   -- Mac Roman, English
    if platformID == 1 then return 20 end
    return nil
end

-- The `name` table's offset and length from the sfnt table directory: plain
-- TrueType (0x00010000), OpenType/CFF (`OTTO`), or a collection (`ttcf`, font
-- 0 taken).
local function nameTableRange(read, path)
    local head = read(path, MAX_DIR_BYTES)
    if type(head) ~= 'string' or #head < 12 then return nil end

    local base = 0
    if head:sub(1, 4) == 'ttcf' then
        -- tag(4) majorVersion(2) minorVersion(2) numFonts(4) offsets(4 each):
        -- numFonts at byte 8, the first offset at 12 (Lua 9 and 13).
        local count = u32(head, 9)
        if not count or count < 1 then return nil end
        base = u32(head, 13)
        if not base or base + 12 > #head then return nil end
    end

    local tag = head:sub(base + 1, base + 4)
    local version = u32(head, base + 1)
    if not (tag == 'OTTO' or tag == 'true' or tag == 'typ1' or version == 0x00010000) then
        return nil
    end

    local numTables = u16(head, base + 5)
    if not numTables or numTables < 1 or numTables > 512 then return nil end

    for i = 0, numTables - 1 do
        local rec = base + 12 + i * 16
        if rec + 16 > #head then return nil end
        if head:sub(rec + 1, rec + 4) == 'name' then
            local offset, length = u32(head, rec + 9), u32(head, rec + 13)
            if offset and length and length >= 6 and length <= MAX_NAME_BYTES then
                return offset, length
            end
            return nil
        end
    end
    return nil
end

--[[
    familyOf(path) -> family, subfamily
    nameID 1 is the family, nameID 2 the style: all four Arial files say
    `Arial`, so the subfamily is what picks out the regular face.
]]
local function familyOf(path)
    local read = env.read
    if type(read) ~= 'function' then return nil end

    local okRange, offset, length = pcall(nameTableRange, read, path)
    if not okRange or not offset then return nil end

    -- The name table alone, seeked to: in a CJK font it sits after the
    -- glyphs (a read from byte 0 was 115 MB for Source Han Sans).
    local okData, tbl = pcall(read, path, length, offset)
    if not okData or type(tbl) ~= 'string' or #tbl < 6 then return nil end

    local count, stringOffset = u16(tbl, 3), u16(tbl, 5)
    if not count or not stringOffset or count > 4096 then return nil end

    local best = {}
    for i = 0, count - 1 do
        local rec = 6 + i * 12
        if rec + 12 > #tbl then break end
        local platformID = u16(tbl, rec + 1)
        local encodingID = u16(tbl, rec + 3)
        local languageID = u16(tbl, rec + 5)
        local nameID     = u16(tbl, rec + 7)
        local len        = u16(tbl, rec + 9)
        local off        = u16(tbl, rec + 11)

        if (nameID == 1 or nameID == 2) and len and len > 0 then
            local score = recordScore(platformID, encodingID, languageID)
            local slot = best[nameID]
            if score and (not slot or score > slot.score) then
                local from = stringOffset + off + 1
                local raw = tbl:sub(from, from + len - 1)
                if #raw == len then
                    local text = (platformID == 1) and fromLatin1(raw) or fromUTF16BE(raw)
                    -- An empty decode never replaces a held name.
                    if text ~= '' then best[nameID] = {score = score, text = text} end
                end
            end
        end
    end

    local family = best[1] and best[1].text
    if not family then return nil end
    return family, best[2] and best[2].text or nil
end

--[[
    Everything a picker can safely offer, sorted by name: a family is listed
    only if M.file(name) resolves to the very file the name came from. The
    stem matcher gets some wrong otherwise (Arial Black, ariblk.ttf, would
    resolve to arial.ttf; Lucida Console, lucon.ttf, to the fallback). The
    text box still accepts anything.
]]
local REGULAR = {regular = true, book = true, roman = true, normal = true,
                 standard = true, [''] = true}

local function buildFamilies()
    -- The index first: a scan drops the family list, so asking in the other
    -- order emptied the list being built.
    local map = index()
    families, familySkipped = {}, 0

    -- Sorted, so the representative file per family does not depend on hash
    -- order (and a family is not offered one session and dropped the next).
    local ordered = {}
    for stem in pairs(map) do ordered[#ordered + 1] = stem end
    table.sort(ordered)

    -- Best candidate per family name: the regular face if one turns up, else
    -- the first.
    local byName = {}
    for i = 1, #ordered do
        local stem = ordered[i]
        local filename = map[stem]
        if not isSymbolStem(stem) then
            local family, subfamily = familyOf(pathOf(filename))
            -- A family that calls itself a symbol face is refused, whatever its
            -- file is named (`font.ttf` holding Font Awesome).
            if family and family ~= '' and not isSymbolStem(normalise(family)) then
                -- The regular face wins whatever order the files arrive in:
                -- M.file(name) resolves to the regular file, so holding a bold
                -- one would fail the round trip below.
                local regular = REGULAR[(subfamily or ''):lower()] or false
                local held = byName[family]
                if not held or (regular and not held.regular) then
                    byName[family] = {name = family, stem = stem,
                                      file = filename, regular = regular}
                end
            elseif not family then
                familySkipped = familySkipped + 1
            end
        end
    end

    -- Judged against the representative face; a family with no regular face
    -- at all is judged by the one it has.
    for name, rec in pairs(byName) do
        local path, exact = M.file(name, false, false)
        if exact and path == pathOf(rec.file) then
            families[#families + 1] = rec
        else
            familySkipped = familySkipped + 1
        end
    end

    table.sort(families, function(a, b) return a.name < b.name end)
    return families
end

-- An array of {name =, stem =, file =}, sorted by name. Cheap per frame: one
-- scan until a rescan.
function M.families()
    -- buildFamilies assigns the cache itself; after a raise an empty list is
    -- the honest answer.
    if families == nil then
        local okBuild, err = pcall(buildFamilies)
        if not okBuild then
            families = {}
            -- Cached until a rescan, so say why now.
            L.warn(('could not list font families: %s'):format(tostring(err)))
        end
    end
    return families
end

--- Just the names, for a combo that wants strings.
function M.familyNames()
    local out = {}
    local list = M.families()
    for i = 1, #list do out[i] = list[i].name end
    return out
end

-- Is this one of the names the picker offers? A config may hold anything; a
-- combo needs to know whether to show a selection.
function M.isListedFamily(family)
    local key = normalise(family)
    if key == '' then return false end
    local list = M.families()
    for i = 1, #list do
        if normalise(list[i].name) == key then return true end
    end
    return false
end

-- ---------------------------------------------------------------------------
-- Resolution
-- ---------------------------------------------------------------------------
-- file(family, bold, italic) -> path, exact. `exact` is false when a fallback
-- was used. nil only when the directory holds no usable font.
function M.file(family, bold, italic)
    local map = index()
    local suffixes = SUFFIXES[styleKey(bold, italic)]

    local base, how = baseStem(family)
    local exact = base ~= nil

    if not base then
        how = 'fallback'
        for i = 1, #M.FALLBACKS do
            if map[M.FALLBACKS[i]] then base = M.FALLBACKS[i]; break end
        end
    end

    if base then
        for i = 1, #suffixes do
            local name = map[base .. suffixes[i]]
            if name then return pathOf(name), exact, how end
        end
    end

    -- Nothing matched a name. Anything that is a font beats no text at all.
    if anyFile then return pathOf(anyFile), false, 'anything' end
    return nil, false, 'none'
end

-- resolve(family, flags) -> path, exact. `flags` is akacross.render's bit
-- field (what renderCreateFont took); only BOLD and ITALICS pick a file, the
-- other flags are drawn effects.
local BOLD, ITALICS = 0x1, 0x2

-- Every family asked for and what it got; a family that did not resolve to
-- itself is said once. resolved() is what a diagnostic prints.
local resolved = {}

-- Keyed by family and style: one family resolves to four files.
local STYLE_NAME = {[0] = '', ' bold', ' italic', ' bold italic'}

function M.resolve(family, flags)
    flags = tonumber(flags) or 0
    -- No bit library needed for two bits, and this module stays dependency-free.
    local bold    = (flags % (BOLD * 2)) >= BOLD
    local italic  = (flags % (ITALICS * 2)) >= ITALICS
    local path, exact, how = M.file(family, bold, italic)

    local style = (bold and 1 or 0) + (italic and 2 or 0)
    local key = normalise(family) .. '\0' .. style
    if resolved[key] == nil then
        resolved[key] = {family = family, style = STYLE_NAME[style],
                         path = path, exact = exact, how = how}
        -- Said once per family, not per style.
        local warnKey = normalise(family)
        if not exact and path and not M._warnedFamily[warnKey] then
            M._warnedFamily[warnKey] = true
            L.info(('%q is not installed - using %s')
                :format(tostring(family), path:match('[^\\/]+$') or path))
        end
    end
    return path, exact
end
M._warnedFamily = {}

--- family+style key -> {family =, style =, path =, exact =}. For a diagnostic.
function M.resolved() return resolved end

--- Every indexed stem, sorted. For a diagnostic command, and for a test to say
--- what it thinks is installed.
function M.list()
    local map = index()
    local out = {}
    for stem in pairs(map) do out[#out + 1] = stem end
    table.sort(out)
    return out
end

--- The directory being read, for the same reason.
function M.directory() return env.dir end

--- An array of lines describing what this module knows. For a diagnostic
--- command; the caller decides where they go.
function M.report()
    local lines = {}
    local n = #M.list()
    lines[#lines + 1] = ('fonts: %d files indexed in %s')
        :format(n, tostring(env.dir))
    if n == 0 then
        lines[#lines + 1] = '  NOTHING INDEXED - no text can draw through ImGui'
    end
    -- How it resolved: `alias`, `prefix` and `fallback` mean the family is
    -- not installed under that name, so the game's renderer substitutes its
    -- own choice and the two renderers draw different typefaces.
    local NOTE = {
        exact    = '',
        alias    = '   (alias - the game renderer picks its OWN substitute, so they will differ)',
        prefix   = '   (prefix match - the game renderer substitutes separately, so they may differ)',
        fallback = '   (NOT INSTALLED - the game renderer substitutes separately, so they will differ)',
        anything = '   (NOT INSTALLED - last resort)',
    }
    local rows = {}
    for _, r in pairs(resolved) do
        rows[#rows + 1] = ('  %-22s -> %s%s'):format(
            r.family .. r.style,
            tostring(r.path and r.path:match('[^\\/]+$') or 'NOTHING'),
            NOTE[r.how or 'exact'] or '')
    end
    table.sort(rows)
    for i = 1, #rows do lines[#lines + 1] = rows[i] end
    return lines
end

return M
