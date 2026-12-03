-- Data-only, frame-buffered ordering for the central overlay renderer.
local M = { _VERSION = '0.5.3' }
local MOD = 4294967296
local arity = {box = 6, boxBorder = 8, texture = 7, textureUV = 11, text = 5, line = 6, circle = 5}
local function finite(n)
    return type(n) == 'number' and n == n and math.abs(n) < math.huge
end
-- Paint order is (priority, name, path, owner, index). Within one stream that
-- is (layer, index), fixed per packet; collect() merges the streams.
local function byLayer(a, b)
    if a.layer ~= b.layer then return a.layer < b.layer end
    return a.index < b.index
end
local function inPaintOrder(rows)
    for i = 2, #rows do
        if rows[i].layer < rows[i - 1].layer then
            local sorted = {}
            for k = 1, #rows do sorted[k] = rows[k] end
            table.sort(sorted, byLayer)
            return sorted
        end
    end
    return rows
end
local function streamBefore(a, b)
    if a.name ~= b.name then return a.name < b.name end
    if a.path ~= b.path then return a.path < b.path end
    return a.owner < b.owner
end

-- Font specs are shared by every row that names the same face and never
-- edited (the painter copies args before it writes a handle in): one table
-- per (name, size, flags) instead of one per text row per packet.
local fontSpecs, fontSpecCount = {}, 0
local function fontSpec(name, size, flags)
    local bySize = fontSpecs[name]
    local byFlags = bySize and bySize[size]
    local spec = byFlags and byFlags[flags]
    if spec then return spec end
    if fontSpecCount >= 256 then fontSpecs, fontSpecCount = {}, 0 end
    bySize = fontSpecs[name]
    if not bySize then bySize = {}; fontSpecs[name] = bySize end
    byFlags = bySize[size]
    if not byFlags then byFlags = {}; bySize[size] = byFlags end
    spec = {name, size, flags}
    byFlags[flags], fontSpecCount = spec, fontSpecCount + 1
    return spec
end

-- A validated copy of command `c`, made once and handed to collect() as is: it
-- carries its stream and position, and collect() fills in `priority`.
local function row(c, index, owner, path, name, backend)
    assert(type(c) == 'table' and arity[c.op], 'unknown overlay primitive')
    local args = {}
    for j = 1, arity[c.op] do
        local v = c.args[j]
        if j == 1 and c.op == 'text' then
            assert(type(v) == 'table' and type(v[1]) == 'string'
                and finite(v[2]) and v[2] > 0 and finite(v[3]))
            args[j] = fontSpec(v[1], v[2], v[3])
        elseif (j == 1 and (c.op == 'texture' or c.op == 'textureUV'))
            or (j == 2 and c.op == 'text') then
            assert(type(v) == 'string')
            args[j] = v
        else
            assert(finite(v), 'non-finite overlay coordinate or colour')
            args[j] = v
        end
    end
    assert(c.layer == nil or finite(c.layer))
    -- Text only, both optional: `align` makes args[3] the ANCHOR (0 left,
    -- 0.5 centre, 1 right) so the host aligns with the renderer that
    -- draws it; `tag` asks for that width back (EXPORTS.widths).
    local align, tag
    if c.op == 'text' then
        assert(c.align == nil or (finite(c.align) and c.align >= 0 and c.align <= 1))
        assert(c.tag == nil or finite(c.tag))
        align, tag = c.align, c.tag
    end
    return {op = c.op, args = args, layer = c.layer or 0, align = align, tag = tag,
        backend = backend, name = name, path = path, owner = owner, index = index}
end

--[[
    The flat wire format (overlay_client's encodeFlat), parsed straight into
    rows with no table per field:
      list  := cmd (',' cmd)*          ('' is the empty list)
      patch := index ',' cmd (',' index ',' cmd)*
      cmd   := op ',' layer ',' align ',' tag ',' count (',' arg){count}
      arg   := number | '#' len '#' bytes | '@' len '@' name ',' size ',' flags
    align and tag are empty when absent; '@' is a font, one arg.
]]
-- Lists sized up front (LuaJIT's table.new): a copy filled into an empty table
-- grew it 1, 2, 4 ... and left each smaller array as garbage.
local newTable do
    local ok, fn = pcall(require, 'table.new')
    newTable = ok and fn or function() return {} end
end
local src, pos, len = '', 1, 0
local sub, find, byte = string.sub, string.find, string.byte
-- A number read in place, with no substring (a changing coordinate made a
-- new string per field per patch): an optional '-', digits and at most one
-- '.', the form tostring() gives the values clients send. Exact: at most 15
-- digits fit a double, and one correctly rounded division matches tonumber.
-- nil for anything else (an op name, '1e-05', 'inf'): the caller falls back.
local function number(s, i, j)
    if byte(s, i) == 45 then
        if i == j then return nil end
        local n = number(s, i + 1, j)
        return n and -n
    end
    if j - i > 14 then return nil end
    local n, scale, dot, digits = 0, 1, false, 0
    for k = i, j do
        local c = byte(s, k)
        if c >= 48 and c <= 57 then
            n, digits = n * 10 + (c - 48), digits + 1
            if dot then scale = scale * 10 end
        elseif c == 46 and not dot then dot = true
        else return nil end
    end
    if digits == 0 then return nil end
    return n / scale
end
M._number = number
local scratchFont = {}
local function field()
    assert(pos <= len, 'truncated overlay packet')
    local c = byte(src, pos)
    if c == 35 or c == 64 then   -- '#' string, '@' font
        local e = assert(find(src, c == 35 and '#' or '@', pos + 1, true), 'bad overlay string')
        local n = e > pos + 1 and number(src, pos + 1, e - 1)
        if not n then n = assert(tonumber(sub(src, pos + 1, e - 1)), 'bad overlay string') end
        local v = sub(src, e + 1, e + n)
        assert(#v == n, 'truncated overlay packet')
        pos = e + n + 2
        if c == 35 then return v end
        -- row() copies it, so one table serves every font
        local font = scratchFont
        font[1] = v; font[2] = field(); font[3] = field()
        return font
    end
    local e = find(src, ',', pos, true) or len + 1
    local start = pos
    pos = e + 1
    if e == start then return nil end
    local v = number(src, start, e - 1)
    if v ~= nil then return v end
    v = sub(src, start, e - 1)
    return tonumber(v) or v
end
local scratch = {args = {}}
local function nextCommand()
    local c, args = scratch, scratch.args
    c.op, c.layer, c.align, c.tag = field(), field(), field(), field()
    local n = field()
    assert(type(n) == 'number' and n >= 0 and n <= 16, 'bad overlay argument count')
    for j = 1, n do args[j] = field() end
    for j = n + 1, #args do args[j] = nil end
    return c
end
local function parse(s)
    src, pos, len = s, 1, #s
end

function M.new()
    local q = {streams = {}, priorities = {}}

    local function stream(self, owner, path, name)
        local key = owner .. ':' .. name
        local s = self.streams[key]
        if not s or s.path ~= path then
            s = {owner = owner, path = path, name = name, frames = {}}
            self.streams[key] = s
        end
        return s
    end

    -- Keep both sides of the frame boundary, even if the producer is called
    -- before the host. Never overwrite the previous frame early.
    local function store(s, frame, packet, seq)
        for f in pairs(s.frames) do
            if f ~= frame and f ~= (frame - 1) % MOD then s.frames[f] = nil end
        end
        s.frames[frame] = packet
        s.last, s.seq = packet, seq
        return true
    end

    local function checkHeader(owner, path, name, frame, priority, backend)
        assert(finite(owner) and type(path) == 'string' and type(name) == 'string')
        assert(finite(frame) and frame >= 0 and frame < MOD and frame % 1 == 0)
        assert(finite(priority) and (backend == 'native' or backend == 'imgui'))
    end

    -- submit(..., commands[, seq]): `seq` numbers the packet for patch().
    function q:submit(owner, path, name, frame, priority, backend, commands, seq)
        checkHeader(owner, path, name, frame, priority, backend)
        local rows = {}
        if type(commands) == 'string' then
            parse(commands)
            while pos <= len do
                assert(#rows < 4096)
                rows[#rows + 1] = row(nextCommand(), #rows + 1, owner, path, name, backend)
            end
        else
            assert(type(commands) == 'table' and #commands <= 4096)
            for i, c in ipairs(commands) do rows[i] = row(c, i, owner, path, name, backend) end
        end
        return store(stream(self, owner, path, name), frame,
            {priority = priority, backend = backend, commands = rows, order = inPaintOrder(rows)}, seq)
    end

    -- patch(..., base, seq, changes) -> true when packet `base` is still this
    -- stream's last one: the new packet is it with the commands in `changes`
    -- (flat, or {index, command, index, command, ...}) replaced; the others
    -- are shared. False: submit in full.
    function q:patch(owner, path, name, frame, priority, backend, base, seq, changes)
        checkHeader(owner, path, name, frame, priority, backend)
        local s = self.streams[owner .. ':' .. name]
        if not s or s.path ~= path or s.seq == nil or s.seq ~= base then return false end
        local last = s.last
        local flat = type(changes) == 'string'
        if not last or last.backend ~= backend or not (flat or type(changes) == 'table') then return false end
        local old = last.commands
        local rows = newTable(#old, 0)
        for i = 1, #old do rows[i] = old[i] end
        if flat then parse(changes) end
        local k = 1
        while (flat and pos <= len) or (not flat and k <= #changes) do
            local i = flat and field() or changes[k]
            if type(i) ~= 'number' or rows[i] == nil or i % 1 ~= 0 then return false end
            rows[i] = row(flat and nextCommand() or changes[k + 1], i, owner, path, name, backend)
            k = k + 2
        end
        return store(s, frame,
            {priority = priority, backend = backend, commands = rows, order = inPaintOrder(rows)}, seq)
    end

    -- keep(owner, path, name, frame) -> true when the stream's last packet now
    -- also stands for `frame` (no JSON, no decode). False: submit in full. A
    -- stuck stream's last packet stands however long ago it came.
    function q:keep(owner, path, name, frame)
        local s = self.streams[owner .. ':' .. name]
        if not s or s.path ~= path then return false end
        local previous = (frame - 1) % MOD
        local packet = s.frames[frame] or s.frames[previous] or (s.sticky and s.last)
        if not packet then return false end
        s.frames[frame] = packet
        for f in pairs(s.frames) do
            if f ~= frame and f ~= previous then s.frames[f] = nil end
        end
        return true
    end

    -- stick(owner, path, name) -> true when the stream's last packet is painted
    -- from now until release(), each newer packet replacing it: a producer that
    -- sleeps between recordings (mimgui SLEEP) keeps it once, not per frame.
    function q:stick(owner, path, name)
        local s = self.streams[owner .. ':' .. name]
        if not s or s.path ~= path or not s.last then return false end
        s.sticky = true
        return true
    end

    -- release(owner, path, name): the producer has nothing to draw; the
    -- stream is dropped now (a sticky one would stay).
    function q:release(owner, path, name)
        local key = owner .. ':' .. name
        local s = self.streams[key]
        if s and s.path == path then self.streams[key] = nil end
        return true
    end

    -- collect() returns the SAME table while every stream's packet and layer
    -- are unchanged, so the painter detects an unchanged frame by identity.
    local lastResult, lastPackets, lastLayers, lastCount = nil, {}, {}, -1
    -- the /perf reasons, one string per kind and stream name (made once)
    local reasons = {}
    local function reason(kind, name)
        local byName = reasons[kind]
        if not byName then byName = {}; reasons[kind] = byName end
        name = tostring(name)
        local r = byName[name]
        if not r then r = kind .. name; byName[name] = r end
        return r
    end
    -- the merge's cursor per stream: stream, base priority, ordered rows, next
    local heads, bases, lists, at = {}, {}, {}, {}

    function q:collect(frame, live)
        local previous = (frame - 1) % MOD
        local same, count = lastResult ~= nil, 0
        -- why the last collect() had to rebuild (q.lastMiss), for /perf rows
        local why = lastResult == nil and 'first' or nil
        for key, s in pairs(self.streams) do
            if not live(s.owner, s.path) then
                self.streams[key] = nil
                same = false
                why = why or reason('stream gone ', s.name)
            else
                for f in pairs(s.frames) do
                    if f ~= frame and f ~= previous then s.frames[f] = nil end
                end
                local packet = s.frames[previous] or (s.sticky and s.last) or nil
                if packet then
                    count = count + 1
                    local layer = self.priorities[s.name] or packet.priority
                    if lastPackets[count] ~= packet then
                        same = false
                        why = why or reason('new packet ', s.name)
                    elseif lastLayers[count] ~= layer then
                        same = false
                        why = why or reason('layer ', s.name)
                    end
                    lastPackets[count], lastLayers[count] = packet, layer
                end
            end
        end
        if same and count == lastCount then
            self.lastMiss = nil
            return lastResult
        end
        self.lastMiss = why or ('streams %d -> %d'):format(lastCount, count)
        lastCount = count
        for i = count + 1, #lastPackets do lastPackets[i], lastLayers[i] = nil, nil end

        -- A new list of the packets' own rows (the painter knows an unchanged
        -- row by identity), merged from each stream's ordered rows.
        local k = 0
        for _, s in pairs(self.streams) do
            local packet = s.frames[previous] or (s.sticky and s.last) or nil
            if packet and packet.order[1] then
                k = k + 1
                heads[k], bases[k], lists[k], at[k] = s, self.priorities[s.name] or packet.priority, packet.order, 1
            end
        end
        local total = 0
        for j = 1, k do total = total + #lists[j] end
        local result, n = newTable(total, 0), 0
        while true do
            local best, bestPriority
            for j = 1, k do
                local c = lists[j][at[j]]
                if c then
                    local p = bases[j] + c.layer
                    if not best or p < bestPriority
                       or (p == bestPriority and streamBefore(heads[j], heads[best])) then
                        best, bestPriority = j, p
                    end
                end
            end
            if not best then break end
            local c = lists[best][at[best]]
            at[best] = at[best] + 1
            c.priority = bestPriority
            n = n + 1
            result[n] = c
        end
        for j = 1, k do heads[j], lists[j] = nil, nil end
        lastResult = result
        return result
    end

    function q:remove(owner)
        for key, s in pairs(self.streams) do
            if s.owner == owner then self.streams[key] = nil end
        end
    end
    return q
end
return M
