--[[
    akacross.overlay_toasts - one toast stack for every mod, kept by the host
    (each mod's akacross.notifications stacks from the same corner).

    Once a frame per mod with toasts (strings cross Lua states):

        report   "<id>:<room>,<id>:<room>,..."   this mod's toasts, any order
        answer   "<id>:<offset>,..."             distance from the corner

    `room` is the pixels a toast takes with the gap after it (less while it
    leaves); `offset` is the summed room of every NEWER toast in that corner,
    from any mod. "Newer" is the order the host first saw each toast (mods'
    ImGui clocks do not compare). A mod that stops reporting stops taking room
    after STALE game frames. Each report replaces that mod's set; an empty
    one retires it.
]]
local M = {_VERSION = '0.1.1'}

local STALE = 2 -- game frames a report stays valid

local Stack = {}
Stack.__index = Stack

function M.new()
    return setmetatable({
        owners = {},  -- script id -> {path, frame, corner, items = {{id, room, seq}}}
        seqs = {},    -- script id -> {toast id -> seq}
        nextSeq = 0,
    }, Stack)
end

local function fresh(owner, frame, live, sid)
    return frame - owner.frame <= STALE and (not live or live(sid, owner.path))
end

--- Record a mod's toasts and answer where each goes. `live(id, path)`: is the
--- script still running.
function Stack:report(sid, path, frame, corner, report, live)
    local known = self.seqs[sid] or {}
    local seqs, items = {}, {}
    for id, room in tostring(report or ''):gmatch('(%d+):([^,]+)') do
        id, room = tonumber(id), tonumber(room)
        if id and room and room == room and room >= 0 and room < 1e5 then
            local seq = known[id]
            if not seq then
                self.nextSeq = self.nextSeq + 1
                seq = self.nextSeq
            end
            seqs[id] = seq
            items[#items + 1] = {id = id, room = room, seq = seq}
        end
    end
    if #items == 0 then
        self:remove(sid)
        return ''
    end
    self.seqs[sid] = seqs
    self.owners[sid] = {path = path, frame = frame, corner = tostring(corner), items = items}

    -- everyone in this corner whose report is current, this mod included
    local all = {}
    for other, owner in pairs(self.owners) do
        if owner.corner == tostring(corner) and (other == sid or fresh(owner, frame, live, other)) then
            for _, item in ipairs(owner.items) do all[#all + 1] = item end
        end
    end

    local out = {}
    for i, item in ipairs(items) do
        local offset = 0
        for _, other in ipairs(all) do
            if other.seq > item.seq then offset = offset + other.room end
        end
        out[i] = ('%d:%.1f'):format(item.id, offset)
    end
    return table.concat(out, ',')
end

function Stack:remove(sid)
    self.owners[sid] = nil
    self.seqs[sid] = nil
end

return M
