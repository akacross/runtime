--[[
    akacross.overlay_windows - cross-script layering data for WINDOWS (the
    overlay host's bookkeeping). Data only: no ImGui, no natives.

    Occlusion is STRICT: only a strictly higher layer from ANOTHER script
    occludes; equal layers and a window's own script never do (two windows
    must never hide each other).

    One number space with the text queue (`/overlaylayer` reaches both),
    higher nearer the viewer. akacross.window's defaults:

        overlay  100    passive HUD-ish things: minimap, speedometer
        window   500    interactive menus
        top      900    claims the screen while it is up: the full map

    An override in `priorities` (the command, the JSON config) wins.
]]

local M = { _VERSION = '0.1.3' }

local MOD = 4294967296
-- A producer that stops declaring drops out after this many frames.
local STALE_FRAMES = 3
M.STALE_FRAMES = STALE_FRAMES

M.LAYER_OVERLAY, M.LAYER_WINDOW, M.LAYER_TOP = 100, 500, 900

local function finite(n)
    return type(n) == 'number' and n == n and math.abs(n) < math.huge
end

-- Age in frames, wrap included. The counter is the game's and does wrap.
local function age(now, then_)
    return (now - then_) % MOD
end

local function overlaps(a, b)
    if not a or not b then return false end
    if a.w <= 0 or a.h <= 0 or b.w <= 0 or b.h <= 0 then return false end
    return a.x < b.x + b.w and b.x < a.x + a.w
       and a.y < b.y + b.h and b.y < a.y + a.h
end
M._overlaps = overlaps

function M.new()
    local w = {entries = {}, priorities = {}}

    --[[
        declare(owner, path, stream, frame, layer, rect, visible)
        `rect` is {x, y, w, h} in screen pixels, or nil when not showing.
        visible = false retires the window this frame. `visible` is INTENT:
        a producer standing down because something covers it keeps declaring
        true, or it would flicker.
    ]]
    function w:declare(owner, path, stream, frame, layer, rect, visible)
        assert(finite(owner) and type(path) == 'string' and type(stream) == 'string')
        assert(finite(frame) and frame >= 0 and frame < MOD and frame % 1 == 0)
        assert(finite(layer), 'window layer must be a finite number')
        local box
        if visible and rect ~= nil then
            assert(type(rect) == 'table' and finite(rect.x) and finite(rect.y)
                and finite(rect.w) and finite(rect.h), 'window rect must be finite')
            box = {x = rect.x, y = rect.y, w = rect.w, h = rect.h}
        end
        local key = owner .. ':' .. stream
        self.entries[key] = {owner = owner, path = path, stream = stream,
            frame = frame, layer = layer, rect = box,
            visible = (visible and box ~= nil) and true or false}
        return true
    end

    --- The effective layer of an entry: an override beats what was declared.
    function w:layerOf(entry)
        return self.priorities[entry.stream] or entry.layer
    end

    -- touch(owner, frame): a held script (mimgui HOLD) declared nothing, but its
    -- last frame was painted again: renew its declarations with the paint.
    function w:touch(owner, frame)
        for _, e in pairs(self.entries) do
            if e.owner == owner then e.frame = frame end
        end
    end

    --- Drop everything a script owns. Called when it unloads.
    function w:remove(owner)
        for key, e in pairs(self.entries) do
            if e.owner == owner then self.entries[key] = nil end
        end
    end

    --- Live, non-stale entries; `live(owner, path)` drops a dead script.
    function w:active(frame, live)
        local out = {}
        for key, e in pairs(self.entries) do
            if live and not live(e.owner, e.path) then
                self.entries[key] = nil
            elseif age(frame, e.frame) <= STALE_FRAMES then
                out[#out + 1] = e
            end
        end
        return out
    end

    --[[
        pointOwner(frame, live, x, y, order, scriptLayer) -> owner, stream
        Which window is on top at a screen point (focus is per context, so
        overlapping menus all see the click). `order(owner)` is the
        compositor's tiebreak. `scriptLayer(owner)` is the layer the script's
        whole frame was painted at (its highest visible window), so ranking
        scripts by it and windows within one by their own layer answers with
        what is on screen.
    ]]
    function w:pointOwner(frame, live, x, y, order, scriptLayer)
        local best
        for _, e in ipairs(self:active(frame, live)) do
            if e.visible and e.rect
               and x >= e.rect.x and x < e.rect.x + e.rect.w
               and y >= e.rect.y and y < e.rect.y + e.rect.h then
                local layer = self:layerOf(e)
                local rank = scriptLayer and scriptLayer(e.owner) or layer
                local seq = order and order(e.owner) or 0
                if not best or rank > best.rank
                   or (rank == best.rank and seq > best.seq)
                   or (rank == best.rank and seq == best.seq and layer > best.layer)
                   or (rank == best.rank and seq == best.seq and layer == best.layer
                       and e.owner > best.owner) then
                    best = {owner = e.owner, stream = e.stream, rank = rank,
                            layer = layer, seq = seq}
                end
            end
        end
        if not best then return nil end
        return best.owner, best.stream
    end

    -- occluders(owner, stream, frame, live) -> what covers this window from
    -- other scripts, highest first. What to do about it is the producer's call.
    function w:occluders(owner, stream, frame, live)
        local key = owner .. ':' .. stream
        local me = self.entries[key]
        local out = {}
        if not me or not me.visible then return out end
        local mine = self:layerOf(me)
        for _, e in ipairs(self:active(frame, live)) do
            -- Never yourself, a sibling, or an equal layer.
            if e.owner ~= owner and e.visible and self:layerOf(e) > mine
               and overlaps(me.rect, e.rect) then
                out[#out + 1] = {stream = e.stream, layer = self:layerOf(e),
                    owner = e.owner, path = e.path}
            end
        end
        table.sort(out, function(a, b)
            if a.layer ~= b.layer then return a.layer > b.layer end
            if a.stream ~= b.stream then return a.stream < b.stream end
            return a.owner < b.owner
        end)
        return out
    end

    --- Everything visible, lowest layer first (what `/overlaylayer` lists).
    function w:resolve(frame, live)
        local out = {}
        for _, e in ipairs(self:active(frame, live)) do
            if e.visible then
                out[#out + 1] = {stream = e.stream, layer = self:layerOf(e),
                    owner = e.owner, path = e.path, rect = e.rect}
            end
        end
        table.sort(out, function(a, b)
            if a.layer ~= b.layer then return a.layer < b.layer end
            if a.stream ~= b.stream then return a.stream < b.stream end
            return a.owner < b.owner
        end)
        return out
    end

    return w
end

return M
