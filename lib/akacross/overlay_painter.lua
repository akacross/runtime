-- Resource ownership and replay. The host calls prepare BEFORE NewFrame;
-- paint runs inside its otherwise empty mimgui frame.
local M = {_VERSION = '0.6.0', MAX_CACHED = 64}
-- Every command is painted with ImGui, whichever backend name its producer
-- sent (an older producer may still say 'native').
function M.new(im, imgui)
    local backends = {imgui = im}
    local cache = {}
    local p = {}

    -- Widths of what is drawn: an aligned text command carries its anchor, and
    -- the width is measured here, with the faces the host bakes, and memoised
    -- per font and string. The memo is also dropped every
    -- couple of seconds (a face can be re-baked under the same handle).
    local widthMemo, memoSize, memoFrames = {}, 0, 0
    local function drawnWidth(backend, key, handle, text)
        local k = key .. '\0' .. text
        local w = widthMemo[k]
        if w then return w end
        local plain = text:find('{', 1, true) and text:gsub('{%x%x%x%x%x%x}', '') or text
        local ok, measured = pcall(backend.measure, handle, plain)
        w = ok and tonumber(measured) or 0
        if memoSize > 512 then widthMemo, memoSize = {}, 0 end
        widthMemo[k], memoSize = w, memoSize + 1
        return w
    end

    -- The same list as last frame (overlay_queue returns the same table) is not
    -- prepared again; every 120th frame still goes the long way for the memo.
    local lastIn, lastPrepared, lastWidths
    -- marks the resources this prepare used; the rest are released
    local stamp = 0

    function p:prepare(commands)
        if commands == lastIn and memoFrames + 1 < 120 then
            memoFrames = memoFrames + 1
            im.prepare()
            return lastPrepared, lastWidths
        end
        -- A resource that failed to load is retried next frame, so a frame that
        -- dropped a command is never reused.
        local omitted = false
        local prepared, widths = {}, {}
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
                    local stream = c.owner .. ':' .. c.name
                    widths[stream] = widths[stream] or {}
                    widths[stream][c.tag] = entry.width
                end
                prepared[#prepared + 1] = entry
            else
                entry = nil
                local backend = backends[target]
                local args = {}
                for i, v in ipairs(c.args) do args[i] = v end
                -- A producer that drew natively sent square corners; keep them.
                if c.backend == 'native' then
                    if c.op == 'box' then args[6] = 0
                    elseif c.op == 'boxBorder' then args[8] = 0 end
                end
                local kind, key, resource, width
                if c.op == 'text' then
                    kind = 'font'
                    key = target .. ':font:' .. table.concat(args[1], '\0')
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
                            local stream = c.owner .. ':' .. c.name
                            widths[stream] = widths[stream] or {}
                            widths[stream][c.tag] = width
                        end
                    end
                end
                if args then
                    entry = {backend = target, op = c.op, args = args, key = key, resource = resource, width = width}
                    prepared[#prepared + 1] = entry
                else omitted = true end
                c.prepared = entry
            end
        end
        -- Unused resources stay loaded: a font or texture that comes back (a
        -- hit after a quiet spell, a weapon icon) is not loaded again. Past
        -- MAX_CACHED the least recently used go; a failed load is retried.
        local kept, idle = 0, nil
        for key, r in pairs(cache) do
            if r.handle == nil and r.usedAt ~= stamp then cache[key] = nil
            else
                kept = kept + 1
                if r.usedAt ~= stamp then idle = idle or {}; idle[#idle + 1] = key end
            end
        end
        if idle and kept > M.MAX_CACHED then
            table.sort(idle, function(a, b) return cache[a].usedAt < cache[b].usedAt end)
            for i = 1, math.min(#idle, kept - M.MAX_CACHED) do
                local r = cache[idle[i]]
                if r.kind == 'font' then r.backend.releaseFont(r.handle)
                else r.backend.releaseTexture(r.handle) end
                cache[idle[i]] = nil
            end
        end
        im.prepare()
        if omitted then lastIn = nil
        else lastIn, lastPrepared, lastWidths = commands, prepared, widths end
        return prepared, widths
    end

    function p:paint(commands)
        if #commands == 0 then return end
        im.withDrawList(imgui.GetBackgroundDrawList(), function()
            for _, c in ipairs(commands) do im[c.op](unpack(c.args)) end
        end)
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
