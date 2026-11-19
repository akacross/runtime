--[[
    akacross.render - the text conventions every mod shares: MoonLoader's
    font flag bits, `{RRGGBB}` tag stripping and one alignment convention.
    Fonts, measuring and drawing are akacross.draw's (mimgui).

    `{RRGGBB}` tags are consumed, not drawn: measure plain() text so widths
    match what is drawn. Alignment is by name ('center'), never by number
    (mods disagree: 0/1/2, 1/2/3); the numeric tables are exported to index
    with your own convention.
]]

local M = { _VERSION = '0.6.0', _COMPAT = '0.6.0' }

-- No natives: kept so callers of the old seams keep working.
function M.rebind() return M end
function M.setup() return M end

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
-- Text
-- ---------------------------------------------------------------------------
-- Strip the `{RRGGBB}` tags. `find` first: most strings have none, and gsub
-- allocates either way.
function M.plain(text)
    if type(text) ~= 'string' then return '' end
    if not text:find('{', 1, true) then return text end
    return (text:gsub('{%x+}', ''))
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

return M
