--[[
    akacross.draw_imgui - the ImDrawList backend for akacross.draw.

    akacross.draw loads it and it is the only backend. Geometry, textures and
    text all go into imgui's batched draw list, so z-order is call order. It
    can round corners (caps.rounding).

    Text: a font family resolves to a FILE through akacross.fonts (bold and
    italics pick another file); border, shadow, underline and strikeout are
    drawn here. ImGui cannot remove one face, so faces are deduped by file and
    size, a new size of a baked face waits SETTLE_S before it bakes (drawn
    meanwhile with the nearest baked size), and once COMPACT_DEAD faces nobody
    holds are in the atlas, akacross.font_atlas rebuilds it with the live ones
    only (see "Compaction"). A face that bakes with no glyphs is refused (see
    "A baked face that cannot draw"). Metrics differ slightly from GDI's.
]]

local M = { _VERSION = '0.7.1' }
-- Logs through akacross.log when it loads, else print.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('draw_imgui') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[draw_imgui] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end


local ffi = require('ffi')
local bit = require('bit')
local imgui = require('akacross.mimgui')
local fontsM = require('akacross.fonts')
-- akacross.draw loads this module and this module registers with it: whichever
-- loads first, each finds the other in package.loaded instead of requiring it
-- again (a loop under MoonLoader's require, a recursion under moondev's).
package.loaded['akacross.draw_imgui'] = M
local draw = package.loaded['akacross.draw']
if type(draw) ~= 'table' then draw = require('akacross.draw') end

local band, bor, rshift, lshift = bit.band, bit.bor, bit.rshift, bit.lshift
local floor = math.floor

-- ---------------------------------------------------------------------------
-- Colour
-- ---------------------------------------------------------------------------
-- ARGB (akacross.draw, the configs) -> ImU32 (ABGR). bit.bor
-- returns a signed number; `% 2^32` makes it the unsigned value C expects.
local function toImU32(argb)
    if argb == nil then argb = -1 end
    local a = band(rshift(argb, 24), 0xFF)
    local r = band(rshift(argb, 16), 0xFF)
    local g = band(rshift(argb, 8), 0xFF)
    local b = band(argb, 0xFF)
    return bor(lshift(a, 24), lshift(b, 16), lshift(g, 8), r) % 4294967296
end
M.toImU32 = toImU32   -- for the host test

-- ---------------------------------------------------------------------------
-- Scratch
-- ---------------------------------------------------------------------------
-- Reused ImVec2s: the C functions take them by value, so nothing is allocated
-- per call. The UVs are passed explicitly because mimgui's AddImage would
-- allocate its defaults.
local Vec2 = imgui.ImVec2
local pA, pB = Vec2(0, 0), Vec2(0, 0)
local pC, pD = Vec2(0, 0), Vec2(0, 0)
local uvA, uvB = Vec2(0, 0), Vec2(1, 1)
local uvC, uvD = Vec2(1, 1), Vec2(0, 1)
-- Filled by the raw CalcTextSizeA (mimgui's wrapper allocates one per call).
local sizeOut = Vec2(0, 0)

local function at(v, x, y)
    v.x, v.y = x, y
    return v
end

-- ---------------------------------------------------------------------------
-- Frame state
-- ---------------------------------------------------------------------------
-- This frame's draw list, nil outside one: every draw checks it, since an old
-- ImDrawList* points at memory imgui has recycled.
local list = nil

local drawPass, visible = nil, nil
local sub = nil

-- ---------------------------------------------------------------------------
-- Geometry
-- ---------------------------------------------------------------------------
-- What a consumer checks before offering the control (akacross.draw's
-- CAPABILITIES).
M.caps = {rounding = true, atlas = true}

-- Empty rects draw nothing: AddRectFilled would AA-expand a zero-width quad
-- into a visible sliver (an empty bar's fill).
local function degenerate(w, h)
    return not (w > 0) or not (h > 0)   -- also catches nan
end

function M.box(x, y, w, h, color, rounding)
    if list == nil or degenerate(w, h) then return end
    list:AddRectFilled(at(pA, x, y), at(pB, x + w, y + h), toImU32(color), rounding or 0)
end

--[[
    The border is a RING inside the rect and the fill sits in its hole, as
    renderDrawBoxWithBorder draws it: a translucent fill must blend over the
    game, not over the border colour. AddRect strokes centred on its path, so
    the path is inset by half the border. Fill first, ring over it, so the
    opaque side covers the AA seam.
]]
function M.boxBorder(x, y, w, h, color, bsize, bcolor, rounding)
    if list == nil or degenerate(w, h) then return end
    bsize = bsize or 0
    rounding = rounding or 0

    -- Concentric corners: the inner radius is the outer minus the inset, or
    -- the border thickens through every corner. imgui clamps the radius itself.
    local inner = rounding - bsize
    if inner < 0 then inner = 0 end
    -- A border thick enough to meet in the middle leaves no hole to fill.
    if not degenerate(w - bsize * 2, h - bsize * 2) then
        list:AddRectFilled(at(pA, x + bsize, y + bsize),
                           at(pB, x + w - bsize, y + h - bsize), toImU32(color), inner)
    end

    if bsize > 0 then
        local half = bsize / 2
        local ringRadius = rounding - half
        if ringRadius < 0 then ringRadius = 0 end
        list:AddRect(at(pA, x + half, y + half),
                     at(pB, x + w - half, y + h - half),
                     toImU32(bcolor), ringRadius, bsize)
    end
end

function M.line(x1, y1, x2, y2, thickness, color)
    if list == nil then return end
    list:AddLine(at(pA, x1, y1), at(pB, x2, y2), toImU32(color), thickness or 1)
end

-- Filled. segments 0: imgui picks a count for the radius.
function M.circle(x, y, radius, segments, color)
    if list == nil or not (radius > 0) then return end
    list:AddCircleFilled(at(pA, x, y), radius, toImU32(color), segments or 0)
end

-- ---------------------------------------------------------------------------
-- Textures
-- ---------------------------------------------------------------------------
--[[
    A lazy handle: `path` asked for, `tex` the D3D texture, `id` it cast to
    ImTextureID once (ffi.cast allocates). The texture is created on first
    draw, inside the frame callback: CreateTextureFromFile needs mimgui's
    renderer, which does not exist yet when consumers load their icons.
]]
local function resolveTexture(handle)
    if handle.id ~= nil then return handle.id end
    if handle.failed then return nil end

    local ok, tex = pcall(imgui.CreateTextureFromFile, handle.path)
    if not ok or tex == nil then
        -- Written off, not retried: inside a frame the renderer is up, so the
        -- file really will not load.
        handle.failed = true
        return nil
    end
    handle.tex = tex
    if type(tex) == 'cdata' then
        local castOk, id = pcall(ffi.cast, 'void*', tex)
        handle.id = castOk and id or tex
    else
        handle.id = tex
    end
    return handle.id
end

function M.loadTexture(path)
    if type(path) ~= 'string' or path == '' then return nil end
    return {path = path, tex = nil, id = nil, failed = false}
end

function M.releaseTexture(handle)
    if type(handle) ~= 'table' then return false end
    if handle.tex ~= nil then pcall(imgui.ReleaseTexture, handle.tex) end
    handle.tex, handle.id, handle.failed = nil, nil, false
    return true
end

-- One cell of an atlas: the same draw with UVs (hud's weapon icons are one
-- DXT5 sheet).
local uvCellA, uvCellB = Vec2(0, 0), Vec2(1, 1)
function M.textureUV(handle, x, y, w, h, angle, color, u0, v0, u1, v1)
    if list == nil or type(handle) ~= 'table' or degenerate(w, h) then return false end
    local id = resolveTexture(handle)
    if id == nil then return false end
    uvCellA.x, uvCellA.y = u0 or 0, v0 or 0
    uvCellB.x, uvCellB.y = u1 or 1, v1 or 1
    list:AddImage(id, at(pA, x, y), at(pB, x + w, y + h), uvCellA, uvCellB, toImU32(color))
    return true
end

-- Rotation is about the rect's centre, as renderDrawTexture does it.
function M.texture(handle, x, y, w, h, angle, color)
    if list == nil or type(handle) ~= 'table' or degenerate(w, h) then return end
    local id = resolveTexture(handle)
    if id == nil then return end
    local col = toImU32(color)

    if not angle or angle == 0 then
        list:AddImage(id, at(pA, x, y), at(pB, x + w, y + h), uvA, uvB, col)
        return
    end

    local rad = math.rad(angle)
    local cos, sin = math.cos(rad), math.sin(rad)
    local cx, cy = x + w / 2, y + h / 2
    local hw, hh = w / 2, h / 2
    local function corner(v, dx, dy)
        return at(v, cx + dx * cos - dy * sin, cy + dx * sin + dy * cos)
    end
    -- Corner order matches the UVs below: top-left, top-right, bottom-right,
    -- bottom-left.
    list:AddImageQuad(id,
        corner(pA, -hw, -hh), corner(pB, hw, -hh),
        corner(pC, hw, hh),   corner(pD, -hw, hh),
        at(uvA, 0, 0), at(uvB, 1, 0), at(uvC, 1, 1), at(uvD, 0, 1), col)
    -- The two shared UVs are used unrotated by the common path above, so they
    -- go back to what it expects.
    at(uvA, 0, 0); at(uvB, 1, 1)
end

-- ---------------------------------------------------------------------------
-- The font atlas
-- ---------------------------------------------------------------------------
--[[
    Two levels: an ENTRY is one baked face (file + pixel size), shared by every
    element at that face; a HANDLE is what a caller holds - an entry plus the
    drawn flags (border, shadow, underline, strikeout), which do not change
    the glyphs.
]]
local BOLD, ITALICS = 0x1, 0x2
local BORDER, SHADOW, UNDERLINE, STRIKEOUT = 0x4, 0x8, 0x10, 0x20
local DRAW_FLAGS = BORDER + SHADOW + UNDERLINE + STRIKEOUT

-- A backstop between compactions. Past it, an ask gets the closest face
-- already baked.
local MAX_FONTS = 64
-- 1.92+ draws any size from one face: one ImFont per file, sized per draw.
-- No settle, no compaction, no texture rebuild; 1.72 bakes per size.
local DYNAMIC = (pcall(ffi.typeof, 'ImFontBaked'))
local fileFaces = {}  -- file -> ImFont*, DYNAMIC only
-- A new size of a face that is already baked waits this long before it bakes,
-- so a slider or a wheel resize does not bake every size it passes.
local SETTLE_S = 0.35
-- Faces in the atlas that no held entry uses (a size left behind, a re-bake's
-- old face). At this many, the atlas is rebuilt before the next bake.
local COMPACT_DEAD = 8

local entries = {}    -- file\0size -> {file, size, imfont, refs, height, key}
local handles = {}    -- file\0size\0flags -> {entry, flags, refs, key}
local pending = {}    -- entries wanting a bake
-- Files that baked with no glyphs ("A baked face that cannot draw"), keyed by
-- file: coverage does not depend on the size, so no other size retries one.
local glyphless = {}
local baked = 0
-- Faces this module added to the atlas since it was last cleared.
local atlasFaces = 0
local compactions = 0
local cappedWarned = false

-- imgui keeps a pointer to the glyph ranges for the atlas's life (mimgui does
-- the same with its defaultGlyphRanges).
local glyphRanges = nil

local function closestEntry(file, size)
    local best, bestGap
    for _, e in pairs(entries) do
        -- `usable` and not merely baked: at the cap, the face handed out is the
        -- one that gets drawn with, and a glyph-less one faults.
        if e.imfont ~= nil and e.usable then
            local gap = math.abs((e.bakeSize or e.configSize) - size)
                        + (e.file == file and 0 or 1000)
            if not bestGap or gap < bestGap then best, bestGap = e, gap end
        end
    end
    return best
end

--[[
    The bake size is what GDI makes of the config size, not the number
    itself: GDI resolves a size against the face it picked, ImGui scales the
    file to a pixel height. Configs were written against MoonLoader's GDI
    fonts, so text keeps that size.

      1. Line height: GDI's line height for this config size. Asked per size,
         never derived.
      2. Face: a family GDI substitutes is a different, wider typeface, so the
         same sample is measured through both and the width ratio scales every
         size of that face. One step converges (width is linear in
         size_pixels); it costs one unreferenced probe face per family.

    Each ask makes and frees a GDI font on a memory DC; answers are cached, so
    it is never per frame.
]]
-- ASCII only: GDI and the file must certainly have every character.
local SAMPLE = 'ABCabcdefgh0123'

local nativeMetrics = {}   -- family\0size\0flags -> {height =, width =}
local faceRatio = {}       -- family\0styleflags  -> native width / imgui width

local function faceKeyOf(family, flags)
    return family .. '\0' .. band(flags, BOLD + ITALICS)
end

-- GDI, which MoonLoader's own font layer was built on: CreateFontA at
-- -MulDiv(size, LOGPIXELSY, 72) and GetTextExtentPoint32A for the metrics.
-- Asked through a memory DC, so no D3D font is made. Absent outside Windows.
local gdi do
    pcall(ffi.cdef, [[
        typedef struct { long cx, cy; } AkGdiSize;
        void* __stdcall CreateCompatibleDC(void* hdc);
        int   __stdcall DeleteDC(void* hdc);
        int   __stdcall GetDeviceCaps(void* hdc, int index);
        void* __stdcall CreateFontA(int h, int w, int esc, int orient, int weight, unsigned long italic,
                                    unsigned long underline, unsigned long strike, unsigned long charset,
                                    unsigned long outPrec, unsigned long clipPrec, unsigned long quality,
                                    unsigned long pitch, const char* face);
        void* __stdcall SelectObject(void* hdc, void* obj);
        int   __stdcall DeleteObject(void* obj);
        int   __stdcall GetTextExtentPoint32A(void* hdc, const char* s, int n, AkGdiSize* out);
    ]])
    local ok, lib = pcall(ffi.load, 'gdi32')
    gdi = ok and lib or nil
end

-- setMetrics(fn): fn(family, size, flags) -> height, width (or nil) replaces
-- the GDI ask. The host tests' seam.
local metricsFn
function M.setMetrics(fn)
    metricsFn = fn
    nativeMetrics = {}
end

-- What GDI makes of this spec. Cached; a failed ask is not.
local function nativeOf(family, size, flags)
    local key = family .. '\0' .. size .. '\0' .. flags
    local m = nativeMetrics[key]
    if m then return m end

    m = {height = 0, width = 0}
    if metricsFn then
        local h, w = metricsFn(family, size, flags, SAMPLE)
        m.height, m.width = tonumber(h) or 0, tonumber(w) or 0
    elseif gdi then
        pcall(function()
            local dc = gdi.CreateCompatibleDC(nil)
            if dc == nil then return end
            local px = -math.floor(size * gdi.GetDeviceCaps(dc, 90) / 72 + 0.5)   -- 90: LOGPIXELSY
            local font = gdi.CreateFontA(px, 0, 0, 0, band(flags, BOLD) ~= 0 and 700 or 400,
                band(flags, ITALICS) ~= 0 and 1 or 0, 0, 0, 1, 0, 0, 4, 2, family)
            if font ~= nil then
                local old = gdi.SelectObject(dc, font)
                local out = ffi.new('AkGdiSize')
                if gdi.GetTextExtentPoint32A(dc, SAMPLE, #SAMPLE, out) ~= 0 then
                    m.width, m.height = tonumber(out.cx), tonumber(out.cy)
                end
                gdi.SelectObject(dc, old)
                gdi.DeleteObject(font)
            end
            gdi.DeleteDC(dc)
        end)
    end
    if m.height > 0 then nativeMetrics[key] = m end
    return m
end

-- Decided at bake time (mimgui's before-frame hook, inside a live renderer),
-- not at acquire time, which can come before any frame. An entry carries the
-- request until then.
local function desiredBakeSize(entry)
    local m = nativeOf(entry.family, entry.configSize, entry.flags)

    -- No GDI answer (a host test, or no gdi32): the config size.
    local px = entry.configSize
    if m.height >= 1 and m.height <= 256 then px = m.height end

    local ratio = faceRatio[entry.faceKey]
    if ratio then px = px * ratio end

    px = floor(px + 0.5)
    if px < 1 then px = 1 end
    if px > 256 then px = 256 end
    return px
end

local function entryFor(family, configSize, flags, file, faceKey)
    local key = faceKey .. '\0' .. configSize
    local entry = entries[key]
    if entry then return entry end

    if baked >= MAX_FONTS then
        if not cappedWarned then
            cappedWarned = true
            L.warn(('%d baked fonts is the cap; reusing the closest')
                :format(MAX_FONTS))
        end
        return closestEntry(file, configSize)
    end

    entry = {file = file, family = family, configSize = configSize, flags = flags,
             faceKey = faceKey, key = key, askedAt = os.clock(),
             bakeSize = nil, imfont = nil, refs = 0, height = 0}
    entries[key] = entry
    pending[#pending + 1] = entry
    return entry
end

function M.acquireFont(family, size, flags)
    size = floor(tonumber(size) or 0)
    if size < 1 then return nil end
    flags = floor(tonumber(flags) or 0)

    local file = fontsM.resolve(family, flags)
    if not file then return nil end
    -- A file that already baked to nothing: "no such font", not another dead
    -- face in the atlas.
    if glyphless[file] then return nil end

    local entry = entryFor(family, size, flags, file, faceKeyOf(family, flags))
    if not entry then return nil end

    local hkey = entry.key .. '\0' .. band(flags, DRAW_FLAGS)
    local handle = handles[hkey]
    if handle then
        handle.refs = handle.refs + 1
        return handle
    end

    handle = {entry = entry, flags = flags, refs = 1, key = hkey}
    handles[hkey] = handle
    entry.refs = entry.refs + 1
    return handle
end

function M.releaseFont(handle)
    if type(handle) ~= 'table' or not handles[handle.key] then return false end
    handle.refs = handle.refs - 1
    if handle.refs > 0 then return false end
    handles[handle.key] = nil

    local entry = handle.entry
    entry.refs = entry.refs - 1
    -- An unbaked entry nothing holds is dropped, so a size drag (8 -> 30)
    -- never bakes its intermediate sizes. A baked entry stays: ImFontAtlas
    -- cannot remove one font.
    if entry.refs <= 0 and entry.imfont == nil then
        entries[entry.key] = nil
    end
    return true
end

function M.describeFont(handle, into)
    if handle and handle.entry then
        local d = into or {}
        d[1], d[2], d[3] = handle.entry.family, handle.entry.configSize, handle.flags
        return d
    end
end

function M.swapFont(old, family, size, flags)
    local handle = M.acquireFont(family, size, flags)
    if handle == nil then return old end
    if handle == old then
        M.releaseFont(handle)   -- undo the extra reference
        return old
    end
    if old ~= nil then M.releaseFont(old) end
    return handle
end

-- Callers gate on drawableOf; this answers 0 for anything it cannot measure.
-- FFI namespace indexing may throw (MoonLoader) or return nil (moondev).
-- Cache both ABI probes; never allocate an output vector in the hot path.
local okMeasure, measureOut = pcall(function() return imgui.lib.ImFont_CalcTextSizeA_nonUDT end)
if not okMeasure then measureOut = nil end
local measureValue
if not measureOut then
    local ok, fn = pcall(function() return imgui.lib.ImFont_CalcTextSizeA end)
    if ok then measureValue = fn end
    assert(measureValue, 'mimgui has no supported ImFont text measurement API')
end
local function measureRaw(font, size, text, from, to)
    if font == nil or text == nil or text == '' then return 0 end
    if type(size) ~= 'number' or not (size > 0) then return 0 end
    if measureOut then
        measureOut(sizeOut, font, size, 3.4028234663853e+38, 0, from or text, to, nil)
        return sizeOut.x
    end
    return measureValue(font, size, 3.4028234663853e+38, 0, from or text, to, nil).x
end

-- ---------------------------------------------------------------------------
-- A baked face that cannot draw
-- ---------------------------------------------------------------------------
--[[
    AddFontFromFileTTF succeeding means the file parsed, not that it has any
    of the requested glyphs: an icon font, Webdings or Symbol bakes to a valid
    ImFont* with zero glyphs. Its FallbackGlyph is then null, and the first
    AddText through it segfaults the game. So every bake is checked, after
    CreateFontsTexture (the glyph table is empty before the atlas build).
]]
-- '?' is ImGui's FallbackChar; the others are what a HUD draws.
local PROBE = {0x41, 0x61, 0x30, 0x3F}

-- Looked up once, through a pcall: indexing a symbol the DLL lacks raises, and
-- a build without it falls back to the measured check.
local findGlyph, findGlyphAsked = nil, false
local function glyphFinder()
    if not findGlyphAsked then
        findGlyphAsked = true
        local ok, fn = pcall(function() return imgui.lib.ImFont_FindGlyphNoFallback end)
        if ok and fn ~= nil then
            findGlyph = function(font, c) return fn(font, c) ~= nil end
        else
            -- 1.92 loads glyphs on demand: query the source face, not the old
            -- baked Glyphs vector. This also rejects symbol-only faces whose
            -- fallback character could otherwise give ASCII a non-zero width.
            local has, contains = pcall(function() return imgui.lib.ImFont_IsGlyphInFont end)
            if has and contains ~= nil then findGlyph = contains end
        end
    end
    return findGlyph
end

local function faceUsable(font)
    if font == nil then return false end

    -- The glyph count is cheaper than FFI calls, but it can only reject: a
    -- non-zero count is not yet a yes.
    local okCount, count = pcall(function() return tonumber(font.Glyphs.Size) end)
    if okCount and count and count <= 0 then return false end

    -- A symbol face can still map dingbats onto ASCII, so ask whether a basic
    -- ASCII codepoint actually rasterised.
    local find = glyphFinder()
    if find then
        local okFind, found = pcall(function()
            for i = 1, #PROBE do
                if find(font, PROBE[i]) then return true end
            end
            return false
        end)
        if okFind then return found end
    end

    -- Nothing to ask with. A sample of plain ASCII that measures to nothing is
    -- a face with none of it.
    return measureRaw(font, 16, SAMPLE) > 0
end

-- Drop every face that came back empty, warning once per file: a player who
-- typed Webdings into a font box must learn it was refused. (Clearing the key
-- being traversed is allowed by `next`.)
local function rejectGlyphless()
    for key, entry in pairs(entries) do
        if entry.imfont ~= nil and entry.usable == nil then
            if faceUsable(entry.imfont) then
                entry.usable = true
            else
                entry.usable = false
                entry.imfont = nil
                entry.height = 0
                entries[key] = nil
                if not glyphless[entry.file] then
                    glyphless[entry.file] = true
                    L.warn(('%s baked with no usable glyphs - '
                           .. '%q cannot be drawn with it and was dropped')
                        :format(entry.file:match('[^\\/]+$') or entry.file,
                                tostring(entry.family)))
                end
            end
        end
    end
end

-- The nearest usable baked size of the same file, for an entry still waiting
-- to bake. Cached on the entry while it stays usable.
local function standIn(entry)
    local stand = entry.stand
    if stand and stand.imfont ~= nil and stand.usable == true and entries[stand.key] == stand then
        return stand
    end
    local want, best, bestGap = entry.configSize, nil, nil
    for _, e in pairs(entries) do
        if e ~= entry and e.file == entry.file and e.imfont ~= nil and e.usable == true then
            local gap = math.abs(e.configSize - want)
            if not bestGap or gap < bestGap then best, bestGap = e, gap end
        end
    end
    entry.stand = best
    return best
end

-- The gate before AddTextFontPtr, which dereferences the face unchecked: only
-- `usable == true` (set once the texture is built) may draw or measure.
-- -> the face, the pixel size to draw it at, and the entry it stands for. An
-- entry waiting to bake draws with its stand-in scaled to its own size.
local function drawableOf(handle)
    if type(handle) ~= 'table' then return nil end
    local entry = handle.entry
    if entry == nil then return nil end
    if entry.imfont ~= nil and entry.usable == true then return entry.imfont, entry.bakeSize, entry end
    if entry.imfont ~= nil then return nil end
    local stand = standIn(entry)
    if stand == nil then return nil end
    return stand.imfont, desiredBakeSize(entry), entry, stand
end

-- An unopenable file hits IM_ASSERT(0) in AddFontFromFileTTF; a stat is cheaper
-- than relying on how cimgui was built.
local function fileExists(path)
    local ok, exists = pcall(function() return _G['doesFileExist'](path) end)
    if not ok then return true end   -- no native to ask: proceed as before
    return exists and true or false
end

-- Bake everything pending, then rebuild the texture once (one re-rasterise
-- and upload per frame that changed anything).
--[[
    Compaction. ImFontAtlas cannot drop one face, and mimgui rebuilds the
    whole texture from every face added, so faces left behind by a resize keep
    their glyphs forever: on 2026-11-23 a font size slider left 79 faces and
    8192 x 8192 and 8192 x 4096 atlases (384 MB), and DXVK ran out of memory.
    akacross.font_atlas clears and rebuilds the atlas (its menu faces, then
    atlasCleared() here, which keeps only held entries). Only one font_atlas in
    this state can do it: a second one's Clear() would free the first's faces.
]]
local function compactIfDead()
    if DYNAMIC then return false end   -- one face per file: nothing left behind
    local live = 0
    for _, e in pairs(entries) do
        if e.imfont ~= nil and e.refs > 0 then live = live + 1 end
    end
    if atlasFaces - live < COMPACT_DEAD then return false end
    local fontAtlas = package.loaded['akacross.font_atlas']
    if type(fontAtlas) ~= 'table' or not fontAtlas.compact then return false end
    local dead = atlasFaces - live
    if fontAtlas.compact() then
        compactions = compactions + 1
        L.line(('atlas rebuilt: %d faces nobody used are gone, %d kept'):format(dead, live))
        return true
    end
    return false
end

local function buildAtlas()
    if #pending == 0 then return end
    compactIfDead()

    -- Before NewFrame: adding a font while Fonts->Locked (NewFrame to EndFrame)
    -- is an assert.
    local atlas = imgui.GetIO().Fonts
    if glyphRanges == nil then
        local builder = imgui.ImFontGlyphRangesBuilder()
        builder:AddRanges(atlas:GetGlyphRangesCyrillic())   -- Latin comes with it
        glyphRanges = imgui.ImVector_ImWchar()
        builder:BuildRanges(glyphRanges)
    end

    local cfg = imgui.ImFontConfig()
    -- Small text (8-10 px) needs pixel snapping to stay legible.
    cfg.PixelSnapH = true

    local added = 0
    -- Kept apart from `pending` (cleared below): ratios are learned from these.
    local justBaked = {}
    -- New sizes still settling: back in the queue after this pass.
    local waiting = {}
    local now = os.clock()
    for i = 1, #pending do
        local entry = pending[i]
        if not DYNAMIC and entry.refs > 0 and entries[entry.key] == entry and entry.imfont == nil
           and now - (entry.askedAt or 0) < SETTLE_S and standIn(entry) then
            waiting[#waiting + 1] = entry
        elseif entry.refs > 0 and entries[entry.key] == entry and fileExists(entry.file) then
            -- The size is decided here, where the native layer answers. An
            -- entry already baked comes back once its face ratio is learned and
            -- is re-baked at the corrected size (the old face stays in the atlas).
            local want = desiredBakeSize(entry)
            -- Baked without a native answer: retried below.
            entry.uncalibrated = nativeOf(entry.family, entry.configSize, entry.flags).height <= 0
            local shared = DYNAMIC and fileFaces[entry.file]
            if shared and (entry.imfont == nil or entry.bakeSize ~= want) then
                entry.imfont, entry.bakeSize, entry.height, entry.stand = shared, want, 0, nil
                entry.usable = nil   -- checked with the new size below
                justBaked[#justBaked + 1] = entry
            elseif entry.imfont == nil or entry.bakeSize ~= want then
                local ok, font = pcall(atlas.AddFontFromFileTTF, atlas,
                    entry.file, want, cfg, glyphRanges[0].Data)
                if ok and font ~= nil then
                    if DYNAMIC then fileFaces[entry.file] = font end
                    entry.imfont = font
                    entry.bakeSize = want
                    entry.height = 0          -- re-measured below, at the new size
                    entry.stand = nil
                    baked = baked + 1
                    atlasFaces = atlasFaces + 1
                    added = added + 1
                    justBaked[#justBaked + 1] = entry
                elseif entry.imfont == nil then
                    -- The rasteriser refused the file: forget it. A failed
                    -- re-bake keeps the face that works.
                    entries[entry.key] = nil
                end
            end
        elseif entry.imfont == nil and entries[entry.key] == entry
               and not fileExists(entry.file) then
            entries[entry.key] = nil
        end
    end
    pending = waiting

    -- Baked without a native answer: up to five more passes (five frames).
    for _, entry in pairs(entries) do
        if entry.uncalibrated and entry.imfont ~= nil then
            entry.retries = (entry.retries or 0) + 1
            if entry.retries <= 5 then pending[#pending + 1] = entry end
        end
    end

    -- Learn each new face's width ratio, now that it can be measured.
    local learned = false
    for i = 1, #justBaked do
        local entry = justBaked[i]
        local nativeWidth = nativeOf(entry.family, entry.configSize, entry.flags).width
        if entry.imfont ~= nil and entry.faceKey and not faceRatio[entry.faceKey]
           and nativeWidth > 0 then
            local mine = measureRaw(entry.imfont, entry.bakeSize, SAMPLE)
            if mine > 0 then
                local ratio = nativeWidth / mine
                -- A ratio this far out is a bad measurement, not a face difference.
                if ratio > 0.25 and ratio < 4 and math.abs(ratio - 1) > 0.02 then
                    faceRatio[entry.faceKey] = ratio
                    learned = true
                    -- Everything baked for this face now wants a different
                    -- size, so it goes back in the queue for the next pass.
                    for _, other in pairs(entries) do
                        if other.faceKey == entry.faceKey then
                            pending[#pending + 1] = other
                        end
                    end
                else
                    faceRatio[entry.faceKey] = 1
                end
            end
        end
    end

    if added > 0 or learned or (DYNAMIC and #justBaked > 0) then
        if not DYNAMIC then
            imgui.InvalidateFontsTexture()
            imgui.CreateFontsTexture()
        end
        -- Only now are the glyph tables filled: drop empty faces before the
        -- height loop or a draw pass can use them.
        rejectGlyphless()
        -- Heights exist only now; draw.invalidate tells consumers to re-measure.
        for _, entry in pairs(entries) do
            if entry.imfont ~= nil and entry.height == 0 then
                -- Ascent - Descent: CalcTextSizeA's y is just the size asked for.
                local ok, h = pcall(function()
                    if DYNAMIC then
                        local b = entry.imfont:GetFontBaked(entry.bakeSize, -1)
                        return b.Ascent - b.Descent
                    end
                    return entry.imfont.Ascent - entry.imfont.Descent
                end)
                entry.height = (ok and h and h > 0) and h or entry.bakeSize
            end
        end
        draw.invalidate()
    end
end

function M.height(handle)
    if type(handle) ~= 'table' or not handle.entry then return 0 end
    local entry = handle.entry
    if entry.height > 0 then return entry.height end
    local _, size, _, stand = drawableOf(handle)
    if stand and stand.height > 0 and stand.bakeSize then return stand.height * size / stand.bakeSize end
    return 0
end

-- ---------------------------------------------------------------------------
-- Text
-- ---------------------------------------------------------------------------
-- ImGui reads UTF-8, SA-MP hands out cp1251. Pure ASCII passes through without
-- allocating; anything else goes through iconv when `encoding` is present.
local encoder = nil
do
    local ok, encoding = pcall(require, 'encoding')
    if ok and type(encoding) == 'table' and encoding.UTF8 then
        encoder = encoding.UTF8
    end
end

-- Remembered per string, two generations of up to MEMO_MAX each: the host
-- draws the same labels frame after frame, and a cp1251 one went through
-- iconv (a new string) every time. The answer for a string never changes.
local MEMO_MAX = 512
local function memo()
    local m = {new = {}, old = {}, n = 0}
    function m.get(k)
        local v = m.new[k]
        if v == nil then
            v = m.old[k]
            if v ~= nil then m.put(k, v) end
        end
        return v
    end
    function m.put(k, v)
        if m.n >= MEMO_MAX then m.old, m.new, m.n = m.new, {}, 0 end
        m.new[k], m.n = v, m.n + 1
    end
    return m
end
local utf8Memo = memo()

local function utf8ify(text)
    if not text:find('[\128-\255]') then return text end
    if not encoder then return text end
    local done = utf8Memo.get(text)
    if done then return done end
    local ok, out = pcall(encoder.encode, encoder, text, 'cp1251')
    if not (ok and type(out) == 'string') then out = text end
    utf8Memo.put(text, out)
    return out
end

-- A tagged string's runs, parsed once: {text or false, hex or false, ...}
-- in the order M.text walks them (the text already UTF-8; false where a run
-- is empty or there is no tag after it).
local runsMemo = memo()
local function runsOf(str)
    local runs = runsMemo.get(str)
    if runs then return runs end
    runs = {}
    local i, n = 1, #str
    while i <= n do
        local s, e, hex = str:find('{(%x%x%x%x%x%x)}', i)
        local chunk
        if not s then
            chunk = str:sub(i)
            i = n + 1
        else
            chunk = (s > i) and str:sub(i, s - 1) or nil
            i = e + 1
        end
        runs[#runs + 1] = (chunk and chunk ~= '') and utf8ify(chunk) or false
        runs[#runs + 1] = s and hex or false
    end
    runsMemo.put(str, runs)
    return runs
end

-- What M.measure measures for a tagged string: the tags stripped, UTF-8.
local strippedMemo = memo()

-- The border and shadow are black at the text's own alpha, so faded text fades
-- its outline too.
local function shadeOf(col)
    return band(col, 0xFF000000) % 4294967296
end

-- One run in one colour. The border is stamped at the four diagonals; the
-- shadow goes first so the border sits on it, as GDI composites them.
local function drawRun(font, size, text, x, y, col, flags, width)
    local shade = shadeOf(col)
    if band(flags, SHADOW) ~= 0 then
        list:AddTextFontPtr(font, size, at(pA, x + 1, y + 1), shade, text)
    end
    if band(flags, BORDER) ~= 0 then
        list:AddTextFontPtr(font, size, at(pA, x - 1, y - 1), shade, text)
        list:AddTextFontPtr(font, size, at(pA, x + 1, y - 1), shade, text)
        list:AddTextFontPtr(font, size, at(pA, x - 1, y + 1), shade, text)
        list:AddTextFontPtr(font, size, at(pA, x + 1, y + 1), shade, text)
    end
    list:AddTextFontPtr(font, size, at(pA, x, y), col, text)

    if band(flags, UNDERLINE) ~= 0 then
        local ly = y + size
        list:AddRectFilled(at(pA, x, ly), at(pB, x + width, ly + 1), col, 0)
    end
    if band(flags, STRIKEOUT) ~= 0 then
        local ly = y + size * 0.5
        list:AddRectFilled(at(pA, x, ly), at(pB, x + width, ly + 1), col, 0)
    end
end

-- `{RRGGBB}` replaces the RGB and keeps the alpha, as renderFontDrawText does.
local function runColour(base, hex)
    local alpha = base - (base % 0x1000000)
    return alpha + tonumber(hex, 16)
end

function M.text(handle, str, x, y, color)
    if list == nil then return false end
    if type(str) ~= 'string' or str == '' then return false end
    -- Not `entry.imfont ~= nil`: a baked face with no glyphs is non-nil and is
    -- the SIGSEGV. See drawableOf.
    local font, size = drawableOf(handle)
    if font == nil then return false end
    local flags = handle.flags
    local base = (color or -1) % 4294967296

    -- No tags is the common case, and it is one draw with no substrings.
    if not str:find('{', 1, true) then
        local text = utf8ify(str)
        local width = 0
        if band(flags, UNDERLINE + STRIKEOUT) ~= 0 then
            width = measureRaw(font, size, text)
        end
        drawRun(font, size, text, x, y, toImU32(base), flags, width)
        return true
    end

    local runs, col = runsOf(str), base
    for k = 1, #runs, 2 do
        local text, hex = runs[k], runs[k + 1]
        if text then
            local width = measureRaw(font, size, text)
            drawRun(font, size, text, x, y, toImU32(col), flags, width)
            x = x + width
        end
        if hex then col = runColour(base, hex) end
    end
    return true
end

-- The width of what is drawn: colour tags are stripped before measuring.
function M.measure(handle, str)
    if type(str) ~= 'string' or str == '' then return 0 end
    local font, size = drawableOf(handle)
    if font == nil then return 0 end

    local text = str
    if text:find('{', 1, true) then
        local stripped = strippedMemo.get(str)
        if not stripped then
            stripped = (text:gsub('{%x%x%x%x%x%x}', ''))
            strippedMemo.put(str, stripped)
        end
        text = stripped
    end
    if text == '' then return 0 end
    return measureRaw(font, size, utf8ify(text))
end

-- ---------------------------------------------------------------------------
-- The frame
-- ---------------------------------------------------------------------------
-- Without a pass a frame is still built while fonts wait to bake, so a font
-- acquired outside a pass (measured for the overlay host) gets its metrics.
local function frameCondition()
    if not drawPass then return #pending > 0 end
    if visible == nil then return true end
    local ok, on = pcall(visible)
    return ok and on and true or false
end

-- Before NewFrame: the one moment the font atlas is not being read.
local function frameBefore()
    local ok, err = pcall(buildAtlas)
    if not ok then
        L.error('atlas build error: %s', tostring(err))
        pending = {}
    end
end

-- The central owner calls prepare before NewFrame and replays into its own
-- draw list. No list or font pointer is ever shared with a producer state.
M.prepare = frameBefore

function M.withDrawList(target, pass)
    assert(list == nil, 'nested overlay draw list')
    list = target
    local ok, err = pcall(pass)
    list = nil
    if not ok then error(err, 0) end
end

local function frameDraw()
    -- This callback only runs between NewFrame and EndFrame, which is what
    -- makes it the one place a texture can safely be created.
    if not drawPass then return end
    list = imgui.GetBackgroundDrawList()
    local ok, err = pcall(drawPass)
    list = nil
    if not ok then
        -- One frame's pass raising must not take the imgui frame down with it -
        -- that would leave the renderer between NewFrame and EndFrame.
        L.error('draw pass error: %s', tostring(err))
    end
end

--[[
    Subscribed once, at load, and never removed: subscribing or unsubscribing
    from inside a settings window (itself drawn by mimgui's ipairs over its
    subscriptions) mutates the list being walked and crashed in lua51.dll.
    attach/detach only set `drawPass`; frameCondition is false without one.
    HideCursor, since this subscription is active whenever the HUD is shown
    (mimgui ANDs it across active subscriptions).
]]
-- mimgui SLEEP (akacross.draw's sleep(): ms until the pass is due, stick,
-- release). Not drawing: look again in SLEEP_MS, so a loaded backend with no
-- pass never keeps the script's updater awake.
local sleepFn, sleepOn, sleepStop
do
    local okSub, made = pcall(imgui.OnFrame, frameCondition, frameBefore, frameDraw)
    if okSub and made then
        sub = made
        sub.HideCursor = true
        sub.Sleep = function()
            if not sub._render then return draw.SLEEP_MS or 16 end
            return sleepFn and sleepFn() or 0
        end
        sub.OnSleep = function() return sleepOn ~= nil and sleepOn() end
        sub.OnStop = function() if sleepStop then sleepStop() end end
    end
end

function M.attach(pass, visiblePredicate)
    drawPass, visible = pass, visiblePredicate
end

-- mimgui HOLD for this subscription (loaders 1.7.3 / 1.92.8.1+): while
-- canHold() is true for every rendering subscription, no frame is built and
-- onHold() runs instead. nil clears it.
function M.hold(canHold, onHold)
    if sub then sub.CanHold, sub.OnHold = canHold, onHold end
end

-- mimgui SLEEP for this subscription: sleep() -> ms, onSleep() -> stuck,
-- onStop() when it stops drawing. nil clears them.
function M.sleep(sleep, onSleep, onStop)
    sleepFn, sleepOn, sleepStop = sleep, onSleep, onStop
end

--- Stop drawing. The subscription stays (see above).
function M.detach()
    drawPass, visible = nil, nil
    sleepFn, sleepOn, sleepStop = nil, nil, nil
    if sub then sub.CanHold, sub.OnHold = nil, nil end
end

--- Nothing: this backend draws inside imgui's frame.
function M.present() end

--- pending() -> true while text is waiting to be baked into the atlas: the
--- next frame has to be built (the bake runs before NewFrame), not held.
function M.pending() return #pending > 0 end

--[[
    atlasCleared() - someone cleared this state's atlas. akacross.font_atlas
    re-bakes the menu faces with Fonts:Clear() on every UI-scale commit (the
    Apply button, a resolution or DPI change), and Clear() frees every ImFont
    in the atlas, ours included. Each entry's pointer then dangles: the next
    measure or draw through it reads freed memory and faults cimguidx9
    (faults.log 2026-11-20 01:06:11, autobind's "Peds: 2" element). Forget
    every pointer and queue every held face again; the next before-frame
    bakes them, and until then drawableOf answers nil (nothing drawn, width
    0). A face nobody holds is forgotten, which is what compaction is for.
]]
function M.atlasCleared()
    baked, atlasFaces = 0, 0
    fileFaces = {}
    pending = {}
    for key, entry in pairs(entries) do
        entry.imfont, entry.usable, entry.bakeSize, entry.stand = nil, nil, nil, nil
        entry.height, entry.retries = 0, nil
        if entry.refs > 0 then
            pending[#pending + 1] = entry
        else
            entries[key] = nil
        end
    end
    draw.invalidate()
end

--- {entries =, baked =, handles =, pending =, specs =, refs =, live =,
--- atlasFaces =, compactions =} for diagnostics: specs are the distinct fonts
--- held, refs their holders, live the faces held.
function M.stats()
    local nEntries, nHandles, nRefs, nLive = 0, 0, 0, 0
    for _, e in pairs(entries) do
        nEntries = nEntries + 1
        if e.refs > 0 then nLive = nLive + 1 end
    end
    for _, h in pairs(handles) do nHandles = nHandles + 1; nRefs = nRefs + h.refs end
    return {entries = nEntries, baked = baked, handles = nHandles, pending = #pending,
            specs = nHandles, refs = nRefs, live = nLive, atlasFaces = atlasFaces, compactions = compactions}
end

--- An array of lines, appended to akacross.draw's report.
function M.report()
    local st = M.stats()
    local lines = {
        ('imgui atlas: %d baked, %d faces (%d in the atlas, %d rebuilds), %d handles, %d pending%s')
            :format(st.baked, st.entries, st.atlasFaces, st.compactions, st.handles, st.pending,
                    st.baked >= MAX_FONTS and ('   AT THE %d CAP'):format(MAX_FONTS) or ''),
        ('subscription: %s   drawing: %s')
            :format(sub and 'yes' or 'NO', drawPass and 'yes' or 'no'),
    }

    -- Faces, ratios and refusals are sorted apart and appended: one comparator
    -- over header and face lines is not a strict ordering.
    local faces = {}
    for _, entry in pairs(entries) do
        -- Holders: callers holding a font on this face (entry.refs counts handles).
        local holders = 0
        for _, handle in pairs(handles) do
            if handle.entry == entry then holders = holders + handle.refs end
        end
        faces[#faces + 1] = ('  %-20s cfg %2d -> baked %s  %s  %d holder(s)'):format(
            entry.file:match('[^\\/]+$') or entry.file, entry.configSize,
            tostring(entry.bakeSize or '-'),
            entry.imfont ~= nil and 'baked  ' or 'PENDING', holders)
    end
    table.sort(faces)
    for i = 1, #faces do lines[#lines + 1] = faces[i] end

    local ratios = {}
    for key, r in pairs(faceRatio) do
        local family, style = key:match('^(.*)%z(%d+)$')
        ratios[#ratios + 1] = ('  face %-16s style %-2s  width x%.3f%s'):format(
            tostring(family), tostring(style), r,
            math.abs(r - 1) < 0.02 and '   (same face in both)' or '   (substituted face - corrected)')
    end
    table.sort(ratios)
    for i = 1, #ratios do lines[#lines + 1] = ratios[i] end

    -- A refused face is gone from `entries`; list it so the report explains why.
    local rejects = {}
    for file in pairs(glyphless) do
        rejects[#rejects + 1] = ('  %-20s REFUSED - baked with no usable glyphs')
            :format(file:match('[^\\/]+$') or file)
    end
    table.sort(rejects)
    for i = 1, #rejects do lines[#lines + 1] = rejects[i] end

    local fontLines = fontsM.report()
    for i = 1, #fontLines do lines[#lines + 1] = fontLines[i] end
    return lines
end

-- ---------------------------------------------------------------------------
local ok, err = draw.register('imgui', M)
if not ok then
    L.error('%s', tostring(err))
end

return M
