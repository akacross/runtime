--[[
    akacross.render - MoonLoader's D3D font layer: one font cache, one
    measurement, one alignment convention.

    renderCreateFont allocates a D3D font nothing reclaims, so handles are
    refcounted and deduped: two elements on `Arial 9 bold+border` share one
    font, toggling a flag off and on re-acquires the same handle, and a font
    is released when its last holder lets go. swap() acquires the new spec
    before releasing the old (an unchanged spec is never recreated; a failed
    create keeps the working font).

    `{RRGGBB}` tags are consumed, not drawn: measure plain() text so widths
    match what is drawn. Alignment is by name ('center'), never by number
    (mods disagree: 0/1/2, 1/2/3); the numeric tables are exported to index
    with your own convention. Natives are injected (defaults from _G; the
    tests pass fakes).

    Current mods measure and draw through akacross.draw (mimgui). The font
    cache, measure and draw stay for mods built on runtime 1.0.2 or earlier
    (autobind 1.8.32b75, hud 1.4.53, hitinformer 2.1.1, badge 0.4.8).
]]

local M = { _VERSION = '0.5.1' }

-- ---------------------------------------------------------------------------
-- Natives
-- ---------------------------------------------------------------------------
-- A plain index, not rawget: moondev fronts _G with a metatable.
local function bind(name)
    local ok, fn = pcall(function() return _G[name] end)
    if ok and type(fn) == 'function' then return fn end
    return nil
end

-- An explicit list: `{createFont = nil}` is an empty table to pairs().
local NATIVE_KEYS = {'createFont', 'releaseFont', 'drawText', 'textLength', 'textHeight'}

local natives = {}

--- Re-read the natives out of _G. Called at load, and again by setup().
function M.rebind()
    natives.createFont  = bind('renderCreateFont')
    natives.releaseFont = bind('renderReleaseFont')
    natives.drawText    = bind('renderFontDrawText')
    natives.textLength  = bind('renderGetFontDrawTextLength')
    natives.textHeight  = bind('renderGetFontDrawHeight')
    return M
end
M.rebind()

--- setup{createFont =, drawText =, ...} - override any native. Anything
--- omitted keeps whatever _G had. This is the test seam.
function M.setup(opts)
    for _, key in ipairs(NATIVE_KEYS) do
        if opts and opts[key] then natives[key] = opts[key] end
    end
    return M
end

-- ---------------------------------------------------------------------------
-- Flags
-- ---------------------------------------------------------------------------
--- MoonLoader's font_flag values, by name (no dependency needed to read a
--- config written in these names).
M.FLAGS = {
    BOLD      = 0x1,
    ITALICS   = 0x2,
    BORDER    = 0x4,
    SHADOW    = 0x8,
    UNDERLINE = 0x10,
    STRIKEOUT = 0x20,
}

-- Explicit: a stable iteration order.
M.FLAG_NAMES = {'BOLD', 'ITALICS', 'BORDER', 'SHADOW', 'UNDERLINE', 'STRIKEOUT'}

-- A config flag is a boolean or a new.bool cdata, and the cdata is truthy even
-- holding false: the [0] test lives here.
local function truthy(v)
    if v == nil or v == false then return false end
    if v == true then return true end
    local ok, b = pcall(function() return v[0] end)
    if ok then return b == true or b == 1 end
    return true   -- some other non-nil value: treat presence as set
end
M.truthy = truthy

--- flags{BOLD = <bool|cdata>, ...} -> the summed flag bits. Unknown keys are
--- ignored; a missing key is off.
function M.flags(t)
    local kind = type(t)
    if kind ~= 'table' and kind ~= 'cdata' then return 0 end
    local sum = 0
    local names, values = M.FLAG_NAMES, M.FLAGS
    for i = 1, #names do
        local name = names[i]
        local field
        if kind == 'table' then
            -- Lower case too: cdata configs say BOLD, JSON configs `bold`.
            field = t[name]
            if field == nil then field = t[name:lower()] end
        else
            -- a cdata struct raises on a field it does not have
            local ok, v = pcall(function() return t[name] end)
            field = ok and v or nil
        end
        if truthy(field) then sum = sum + values[name] end
    end
    return sum
end

-- flagsFromArray(arr, names) -> flag bits, for positional config (hud stores
-- {true, true, true, true} against {BOLD, ITALICS, BORDER, SHADOW}). Separate
-- from flags(): an empty array and an empty map look the same. `names`
-- defaults to FLAG_NAMES (MoonLoader's font_flag order); a shorter array
-- leaves the trailing flags off.
function M.flagsFromArray(arr, names)
    if type(arr) ~= 'table' then return 0 end
    names = names or M.FLAG_NAMES
    local sum, values = 0, M.FLAGS
    for i = 1, #names do
        if truthy(arr[i]) then
            local value = values[names[i]]
            if value then sum = sum + value end
        end
    end
    return sum
end

-- ---------------------------------------------------------------------------
-- The font cache
-- ---------------------------------------------------------------------------
-- spec key -> {font =, refs =, key =, name =, size =, flags =}
local specs = {}
-- font handle -> the same entry, so release() is O(1) from what the caller holds
local holders = {}
-- font handle -> line height, constant for the handle's life.
local heights = {}

-- A serializable font description, never the native handle itself; written
-- into `into` when given.
function M.describe(font, into)
    local e = holders[font]
    if not e then return nil end
    local d = into or {}
    d[1], d[2], d[3] = e.name, e.size, e.flags
    return d
end

local function keyOf(name, size, flags)
    return name .. '\0' .. size .. '\0' .. flags
end

-- acquire(name, size, flags) -> font handle or nil. Deduped: the same spec
-- returns the same handle with one more reference. Hand every handle back to
-- release (or swap).
function M.acquire(name, size, flags)
    if type(name) ~= 'string' or name == '' then return nil end
    size = math.floor(tonumber(size) or 0)
    if size < 1 then return nil end
    flags = math.floor(tonumber(flags) or 0)

    local key = keyOf(name, size, flags)
    local entry = specs[key]
    if entry then
        entry.refs = entry.refs + 1
        return entry.font
    end

    if not natives.createFont then return nil end
    local ok, font = pcall(natives.createFont, name, size, flags)
    if not ok or font == nil then return nil end

    entry = {font = font, refs = 1, key = key, name = name, size = size, flags = flags}
    specs[key] = entry
    holders[font] = entry
    return font
end

--- Drop one reference; true when it was the last and the D3D font was released.
--- A handle this module did not hand out is ignored, never released.
function M.release(font)
    local entry = font ~= nil and holders[font] or nil
    if not entry then return false end
    entry.refs = entry.refs - 1
    if entry.refs > 0 then return false end
    specs[entry.key], holders[font], heights[font] = nil, nil, nil
    if natives.releaseFont then pcall(natives.releaseFont, font) end
    return true
end

-- swap(old, name, size, flags) -> the handle to hold from now on. Acquire first,
-- release second: an unchanged spec returns the same handle (nothing destroyed
-- or created), and a failed create leaves the caller the old, working handle.
function M.swap(old, name, size, flags)
    local font = M.acquire(name, size, flags)
    if font == nil then return old end
    if font == old then
        M.release(font)   -- undo the extra reference; refs cannot reach zero here
        return old
    end
    if old ~= nil then M.release(old) end
    return font
end

--- Release everything, whatever the refcounts. Script teardown only.
function M.releaseAll()
    local n = 0
    for font in pairs(holders) do
        if natives.releaseFont then pcall(natives.releaseFont, font) end
        n = n + 1
    end
    specs, holders, heights = {}, {}, {}
    return n
end

--- {specs =, refs =, fonts =} for a diagnostic command; specs climbing with
--- menu use alone would be a leak.
function M.stats()
    local nSpecs, nRefs = 0, 0
    for _, entry in pairs(specs) do
        nSpecs = nSpecs + 1
        nRefs = nRefs + entry.refs
    end
    return {specs = nSpecs, refs = nRefs, fonts = nSpecs}
end

-- ---------------------------------------------------------------------------
-- Text
-- ---------------------------------------------------------------------------
-- Strip the `{RRGGBB}` tags. `find` first: most strings have none, and gsub
-- allocates either way.
function M.plain(text)
    if type(text) ~= 'string' then return '' end
    if not text:find('{', 1, true) then return text end
    return (text:gsub('{%x+}', ''))
end

--- Pixel width of `text` in `font`. Pass the PLAIN string: see plain().
function M.measure(font, text)
    if font == nil or not natives.textLength then return 0 end
    if type(text) ~= 'string' or text == '' then return 0 end
    local ok, len = pcall(natives.textLength, font, text)
    return (ok and tonumber(len)) or 0
end

-- Line height, memoized per handle. A 0 is not cached: some Wine/MoonLoader
-- builds answer 0 outside the present path, and a cached 0 left elements
-- created at startup ungrabbable.
function M.height(font)
    if font == nil then return 0 end
    local h = heights[font]
    if h then return h end
    if not natives.textHeight then return 0 end
    local ok, v = pcall(natives.textHeight, font)
    h = (ok and tonumber(v)) or 0
    if h > 0 then heights[font] = h end
    return h
end

-- ---------------------------------------------------------------------------
-- Alignment
-- ---------------------------------------------------------------------------
--- Word -> the fraction of the text width to subtract from x.
M.ALIGN = {
    left = 0.0, center = 0.5, centre = 0.5, right = 1.0,
}

--- The two numeric conventions in this family, to index yourself.
M.ALIGN_BY_INDEX0 = {[0] = 0.0, [1] = 0.5, [2] = 1.0}   -- badge.lua
M.ALIGN_BY_INDEX1 = {[1] = 0.0, [2] = 0.5, [3] = 1.0}   -- hud.lua

--- alignFactor('center') -> 0.5. Unknown or missing names are left-aligned.
function M.alignFactor(name)
    if type(name) ~= 'string' then return 0.0 end
    return M.ALIGN[name] or 0.0
end

-- ---------------------------------------------------------------------------
-- Drawing
-- ---------------------------------------------------------------------------
-- draw(font, text, x, y, color) -> drew? x and y are final: the caller aligns
-- (it already knows the width). `color` defaults to -1, the base the inline
-- tags modify.
function M.draw(font, text, x, y, color)
    if font == nil or not natives.drawText then return false end
    if type(text) ~= 'string' or text == '' then return false end
    natives.drawText(font, text, x, y, color or -1)
    return true
end

-- drawAligned(font, text, x, y, color, factor, width) -> drew? For callers with
-- nothing cached; without `width` the plain text is measured here.
function M.drawAligned(font, text, x, y, color, factor, width)
    if font == nil then return false end
    if type(text) ~= 'string' or text == '' then return false end
    local offset = 0
    factor = factor or 0
    if factor ~= 0 then
        offset = (width or M.measure(font, M.plain(text))) * factor
    end
    return M.draw(font, text, x - offset, y, color)
end

return M
