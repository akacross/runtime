--[[
    akacross.scale - resolution-aware UI scaling ("UIScale"), one per Lua
    state; autobind.ui.scale re-exports it. Leaf module (requires only
    mimgui). Design: docs/RESPONSIVE_UI_PLAN.md.

    One uniform zoom anchored at 1920x1080 (= 1.0), grow-only and clamped,
    times the user's slider and the OS DPI. Only sizes pass through here;
    positions stay relative. f/i allocate nothing (render paths); the vector
    helpers allocate an ImVec2 (load time and rebuilds only).
]]

local M = { _VERSION = '0.1.4' }
-- Logs through akacross.log when it loads, else print.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('uiscale') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[uiscale] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end


local imgui = require('akacross.mimgui')

-- The design resolution: the factor is exactly 1.0 here.
local REF_W, REF_H = 1920.0, 1080.0

-- The resolution factor is grow-only: smaller screens keep the 1080p design.
local AUTO_MIN, AUTO_MAX = 1.0, 5.0
-- Bounds on the final factor: the slider may go below 1.0; auto x slider x dpi
-- stays sane (the font atlas grows with it, ~8K texels near the ceiling).
local ABS_MIN, ABS_MAX = 0.5, 5.0

-- Readability floor for baked fonts, in physical pixels; bites only below 1.0x.
-- 6 lets the smallest menu face (12 px) follow the slider's 0.5 minimum, so
-- text keeps shrinking with its widgets; small 8-11 px faces still clamp.
local MIN_FONT_PX = 6

local userMult = 1.0    -- Settings "UI scale" slider (1.0 = auto only)
local dpi      = 1.0    -- OS DPI from mimgui.GetDpiScale(); folded in at init
local factor = nil      -- cached final factor (lazy; nil = needs compute)
local version = 0       -- bumped on every factor change (cache invalidation)
local rebuilds = {}     -- callbacks that recompute scaled constants on change

local floor, ceil, min = math.floor, math.ceil, math.min

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- The screen size: the entry's screenRes, else the native, else the reference
-- (the plain-luajit smoke has no native).
local function screenSize()
    local sr = rawget(_G, 'screenRes')
    if sr and sr.x and sr.x > 0 then
        return sr.x, sr.y
    end
    if type(getScreenResolution) == 'function' then
        local ok, w, h = pcall(getScreenResolution)
        if ok and w and w > 0 then
            return w, h
        end
    end
    return REF_W, REF_H
end

local function compute()
    local w, h = screenSize()
    -- The binding axis wins (ultrawide does not over-scale), grow-only.
    local auto = clamp(min(w / REF_W, h / REF_H), AUTO_MIN, AUTO_MAX)
    factor = clamp(auto * userMult * dpi, ABS_MIN, ABS_MAX)
    version = version + 1
    return factor
end

-- Fire the rebuild callbacks (each recomputes a group of scaled constants),
-- pcall'd one by one. Not on the initial lazy compute: callbacks register
-- later.
local function fireRebuilds()
    for i = 1, #rebuilds do
        local ok, err = pcall(rebuilds[i])
        if not ok then L.error('rebuild callback error: %s', tostring(err)) end
    end
end

--- Current scale factor (lazy-computed, cached).
function M.get()
    return factor or compute()
end

--- The RESOLUTION factor alone (no slider, no DPI), for elements with their own
--- size control (the driving speedometer).
function M.auto()
    local w, h = screenSize()
    return clamp(min(w / REF_W, h / REF_H), AUTO_MIN, AUTO_MAX)
end

--- Register a callback that rebuilds a group of scaled constants. Register at
--- each constant's definition, so registration order is dependency order.
--- Returns the callback.
function M.onRebuild(fn)
    rebuilds[#rebuilds + 1] = fn
    return fn
end

--- Recompute after the UI-scale slider moves (or a resolution change): sets the
--- user multiplier and fires every rebuild. -> the new factor.
function M.recompute(mult)
    if mult then userMult = mult end
    compute()
    fireRebuilds()
    return factor
end

--- Fold in the OS DPI scale (mimgui.GetDpiScale(), known from OnInitialize);
--- fires rebuilds.
function M.setDpi(d)
    dpi = (d and d > 0) and d or 1.0
    compute()
    fireRebuilds()
    return factor
end

--- Current user multiplier - for seeding the slider and persisting to config.
function M.userMult()
    return userMult
end

--- Version counter, bumped whenever the factor changes (for cache keys).
function M.version()
    if not factor then compute() end
    return version
end

-- Scalar helpers (no allocation - safe to call every frame) -----------------

--- Scaled float.
function M.f(v)
    return v * (factor or compute())
end

--- Scaled and rounded to the nearest integer (crisp pixel edges).
function M.i(v)
    local s = v * (factor or compute())
    if s >= 0 then return floor(s + 0.5) end
    return ceil(s - 0.5)
end

-- Vector helpers (ALLOCATE an ImVec2 - load-time / rebuild only) -------------

--- New ImVec2 scaled on both axes.
function M.v2(x, y)
    local s = factor or compute()
    return imgui.ImVec2(x * s, y * s)
end

-- Aliases of v2/f, named for intent at call sites.
M.size    = M.v2   -- window / child / widget size
M.spacing = M.v2   -- ItemSpacing / gaps
M.padding = M.v2   -- WindowPadding / FramePadding
M.pos     = M.v2   -- cursor / element offset (relative, not absolute screen)
M.icon    = M.f    -- icon pixel size
M.width   = M.f    -- widget width / column width

--- Font pixel size with the readability floor (MIN_FONT_PX); a no-op at
--- factor >= 1.0.
function M.font(px)
    local s = px * (factor or compute())
    if s < MIN_FONT_PX then return MIN_FONT_PX end
    return s
end

--- Clamp a size vector to `frac` (default 0.95) of the screen on each axis, in
--- place; returns it.
function M.clampToScreen(vec, frac)
    frac = frac or 0.95
    local w, h = screenSize()
    local maxW, maxH = w * frac, h * frac
    if vec.x > maxW then vec.x = maxW end
    if vec.y > maxH then vec.y = maxH end
    return vec
end

return M
