-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.textsize - ImFont:CalcTextSizeA memoised, for labels drawn every
    frame (the fastmap compass, the driving speedometer). Each call returned a
    new ImVec2; a remembered size is two numbers in a table.

        local w, h = textsize.size(font, px, text)

    Same arguments the callers used: max width 9999, no wrapping. Keyed by the
    face (the ImFont* address), the pixel size and the string.

    A face re-baked under the same address (an atlas rebuild, a font swap
    landing on freed memory) is caught by measuring again every VERIFY_EVERY
    lookups per face: a size that no longer matches drops that face's memo.
    flush() drops everything (callers wire it to scale.onRebuild).
]]
local M = { _VERSION = '0.1.0' }

M.MAX_ENTRIES = 512    -- per face; past it the face starts over
M.VERIFY_EVERY = 60    -- lookups per face between re-measurements
M.MAX_FACES = 32

local faces = {}       -- {font = ImFont*, byPx = {[px] = {w = {}, h = {}}}, n, calls}

local function faceOf(font)
    for i = 1, #faces do
        local f = faces[i]
        if f.font == font then return f end   -- pointer compare: no allocation
    end
    local f = {font = font, byPx = {}, n = 0, calls = 0}
    faces[#faces + 1] = f
    if #faces > M.MAX_FACES then table.remove(faces, 1) end
    return f
end

local function fresh(f, px)
    local t = {w = {}, h = {}}
    f.byPx[px] = t
    return t
end

--- size(font, px, text) -> width, height, as font:CalcTextSizeA(px, 9999, 0, text).
function M.size(font, px, text)
    local f = faceOf(font)
    local t = f.byPx[px] or fresh(f, px)
    local w = t.w[text]
    f.calls = f.calls + 1
    if w ~= nil and f.calls % M.VERIFY_EVERY ~= 0 then
        return w, t.h[text]
    end
    local m = font:CalcTextSizeA(px, 9999.0, 0.0, text)
    local mw, mh = m.x, m.y
    if w ~= nil then
        if w ~= mw or t.h[text] ~= mh then
            -- re-baked: everything remembered for this face is suspect
            f.byPx, f.n = {}, 0
            t = fresh(f, px)
            f.n = 1
        end
    else
        if f.n >= M.MAX_ENTRIES then
            f.byPx, f.n = {}, 0
            t = fresh(f, px)
        end
        f.n = f.n + 1
    end
    t.w[text], t.h[text] = mw, mh
    return mw, mh
end

--- Forget every size (a UI scale or resolution change, fonts rebuilt).
function M.flush()
    faces = {}
end

return M
