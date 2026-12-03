-- Resource ownership and replay. The host calls prepare BEFORE NewFrame;
-- paint runs inside its otherwise empty mimgui frame.
local M = {_VERSION = '0.6.1', MAX_CACHED = 64}
-- Every command is painted with ImGui, whichever backend name its producer
-- sent (an older producer may still say 'native').
function M.new(im, imgui)
    local backends = {imgui = im}
    local cache = {}
    local p = {}

    -- Widths of what is drawn: an aligned text command carries its anchor, and
    -- the width is measured here, with the faces the host bakes, and memoised
    -- per font and string (two levels: no key string built per lookup). The
    -- memo is also dropped every couple of seconds (a face can be re-baked
    -- under the same handle).
    local widthMemo, memoSize, memoFrames = {}, 0, 0
    local function drawnWidth(backend, key, handle, text)
        local byText = widthMemo[key]
        local w = byText and byText[text]
        if w then return w end
        local plain = text:find('{', 1, true) and text:gsub('{%x%x%x%x%x%x}', '') or text
        local ok, measured = pcall(backend.measure, handle, plain)
        w = ok and tonumber(measured) or 0
        if memoSize > 512 then widthMemo, memoSize = {}, 0 end
        byText = widthMemo[key]
        if not byText then byText = {}; widthMemo[key] = byText end
        byText[text], memoSize = w, memoSize + 1
        return w
    end

    -- The same list as last frame (overlay_queue returns the same table) is not
    -- prepared again; every 120th frame still goes the long way for the memo.
    local lastIn, lastPrepared, lastWidths
    -- marks the resources this prepare used; the rest are released
    local stamp = 0

    -- The cache key of a font spec: overlay_queue hands out one spec table per
    -- face and never edits it, so the key is built once per spec.
    local fontKeys = setmetatable({}, {__mode = 'k'})
    local function fontKey(target, spec)
        local key = fontKeys[spec]
        if key == nil or key[1] ~= target then
            key = {target, target .. ':font:' .. table.concat(spec, '\0')}
            fontKeys[spec] = key
        end
        return key[2]
    end
    -- "<owner>:<name>", once per row (a row never changes stream)
    local function streamOf(c)
        local stream = c.streamKey
        if not stream then stream = c.owner .. ':' .. c.name; c.streamKey = stream end
        return stream
    end
    local function widthsOf(widths, stream)
        local w = widths[stream]
        if not w then w = {}; widths[stream] = w end
        return w
    end
    local idle = {}
    -- Lists sized up front (LuaJIT's table.new): filling an empty table grew
    -- it 1, 2, 4 ... 64 and left each smaller array as garbage.
    local okNew, newTable = pcall(require, 'table.new')
    if not okNew then newTable = function() return {} end end
    -- The widths come from two sets used in turn: the host reads the set it
    -- was handed until the next prepare, while the other is refilled. A
    -- stream's table is emptied and kept (with its room), not replaced.
    local widthSets, widthAt = {{}, {}}, 1

    function p:prepare(commands)
        if commands == lastIn and memoFrames + 1 < 120 then
            memoFrames = memoFrames + 1
            im.prepare()
            return lastPrepared, lastWidths
        end
        -- A resource that failed to load is retried next frame, so a frame that
        -- dropped a command is never reused.
        local omitted = false
        -- A new list each time: what an earlier call returned stays as it was.
        local prepared = newTable(#commands, 0)
        widthAt = 3 - widthAt
        local widths = widthSets[widthAt]
        for _, w in pairs(widths) do
            for tag in pairs(w) do w[tag] = nil end
        end
        local n = 0
        memoFrames = memoFrames + 1
        -- A row (overlay_queue keeps one per command and never edits it) keeps
        -- what it was prepared as, reused while its target and resource hold;
        -- the memo's reset re-prepares them all.
        local fresh = memoFrames >= 120
        if fresh then widthMemo, memoSize, memoFrames = {}, 0, 0 end
        stamp = stamp + 1
        for _, c in ipairs(commands) do
            local target = 'imgui'
            local entry = c.prepared
            if entry and not fresh and entry.backend == target
               and (entry.key == nil or (cache[entry.key] == entry.resource and entry.resource.handle ~= nil)) then
                if entry.resource then entry.resource.usedAt = stamp end
                if c.tag and entry.width and c.owner and c.name then
                    widthsOf(widths, streamOf(c))[c.tag] = entry.width
                end
                n = n + 1
                prepared[n] = entry
            else
                entry = nil
                local backend = backends[target]
                -- sized up front, as `prepared` is: grown from empty it left
                -- the 1-, 2- and 4-slot arrays behind for every changed row
                local args = newTable(#c.args, 0)
                for i, v in ipairs(c.args) do args[i] = v end
                -- A producer that drew natively sent square corners; keep them.
                if c.backend == 'native' then
                    if c.op == 'box' then args[6] = 0
                    elseif c.op == 'boxBorder' then args[8] = 0 end
                end
                local kind, key, resource, width
                if c.op == 'text' then
                    kind = 'font'
                    key = fontKey(target, args[1])
                elseif c.op == 'texture' or c.op == 'textureUV' then
                    kind = 'texture'
                    key = target .. ':texture:' .. args[1]
                end
                if key then
                    resource = cache[key]
                    if not resource or resource.handle == nil then
                        local handle
                        if kind == 'font' then handle = backend.acquireFont(unpack(args[1]))
                        else handle = backend.loadTexture(args[1]) end
                        resource = {handle = handle, backend = backend, kind = kind}
                        cache[key] = resource
                    end
                    resource.usedAt = stamp
                    args[1] = resource.handle
                    if resource.handle == nil then args = nil end
                    if args and kind == 'font' and (c.align or c.tag) and backend.measure then
                        width = drawnWidth(backend, key, resource.handle, args[2])
                        if c.align then args[3] = args[3] - width * c.align end
                        if c.tag and c.owner and c.name then
                            widthsOf(widths, streamOf(c))[c.tag] = width
                        end
                    end
                end
                if args then
                    entry = {backend = target, op = c.op, args = args, key = key, resource = resource, width = width}
                    n = n + 1
                    prepared[n] = entry
                else omitted = true end
                c.prepared = entry
            end
        end
        -- Unused resources stay loaded: a font or texture that comes back (a
        -- hit after a quiet spell, a weapon icon) is not loaded again. Past
        -- MAX_CACHED the least recently used go; a failed load is retried.
        local kept, idleN = 0, 0
        for key, r in pairs(cache) do
            if r.handle == nil and r.usedAt ~= stamp then cache[key] = nil
            else
                kept = kept + 1
                if r.usedAt ~= stamp then idleN = idleN + 1; idle[idleN] = key end
            end
        end
        for i = idleN + 1, #idle do idle[i] = nil end
        if idleN > 0 and kept > M.MAX_CACHED then
            table.sort(idle, function(a, b) return cache[a].usedAt < cache[b].usedAt end)
            for i = 1, math.min(idleN, kept - M.MAX_CACHED) do
                local r = cache[idle[i]]
                if r.kind == 'font' then r.backend.releaseFont(r.handle)
                else r.backend.releaseTexture(r.handle) end
                cache[idle[i]] = nil
            end
        end
        for i = 1, idleN do idle[i] = nil end
        im.prepare()
        if omitted then lastIn = nil
        else lastIn, lastPrepared, lastWidths = commands, prepared, widths end
        return prepared, widths
    end

    -- One function for the life of the painter (a closure per paint was
    -- garbage every built frame); the list it walks is set just before.
    local paintList
    local function paintAll()
        local list = paintList
        for i = 1, #list do
            local c = list[i]
            im[c.op](unpack(c.args))
        end
    end

    function p:paint(commands)
        if #commands == 0 then return end
        paintList = commands
        im.withDrawList(imgui.GetBackgroundDrawList(), paintAll)
        paintList = nil
        -- One NewFrame/EndFrame pair, owned entirely by mimgui.
    end

    function p:release()
        for key, r in pairs(cache) do
            if r.handle ~= nil then
                if r.kind == 'font' then r.backend.releaseFont(r.handle)
                else r.backend.releaseTexture(r.handle) end
            end
            cache[key] = nil
        end
        lastIn, lastPrepared, lastWidths = nil, nil, nil   -- its handles are gone
        widthMemo, memoSize = {}, 0
    end
    return p
end
return M
