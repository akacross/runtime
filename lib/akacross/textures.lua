--[[
    akacross.textures - the shared asynchronous ImGui texture loader. Disk
    reads run in one reader lane per loader (fed over its linda: a lane per
    read kept ~4 MB of address space each until the GC ran, and lanes
    aborted the game); D3D texture creation stays on the render thread, one
    per pump. The feature module supplies policy: whether an asset is ready,
    where its DDS/PNG lives, how to fetch a missing lazy one.

      path(name, exists) may return `path, offset, size`: a byte range of
                   the file (fastmap's tile packs).
      want(name, priority) orders the creations, lowest first (default 0);
                   wanting a queued name again updates it.
      cancel(name) forgets a request; a read under way finishes and is
                   dropped.
      release(name) frees a loaded texture now (from the main loop, never
                   while a frame that drew it is being built).
      decode = {maxSize = n | function() return n end}: a PNG or JPEG is
                   decoded in the read lane (WIC), box-filtered to at most
                   maxSize per side and handed over as an uncompressed DDS
                   (D3DX decoding took 157 ms per radio cover). Each axis
                   scales on its own. A file WIC cannot decode goes to D3DX;
                   the sync fallback never decodes.
      buffers = true: a ranged read (path returns offset and size) is copied
                   by the reader lane into a reused FFI buffer instead of
                   coming back as a Lua string, and the texture is created
                   from that buffer. Without lanes, with decode, or if the
                   buffer cannot be had, it reads as before. Opt-in.
]]

local M = { _VERSION = '0.4.0' }
-- Logs through akacross.log when it loads, else print.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('assets') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[assets] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end

local Loader = {}
Loader.__index = Loader

local function defaultExists(path)
    if type(doesFileExist) == 'function' then return doesFileExist(path) end
    local f = path and io.open(path, 'rb')
    if f then f:close(); return true end
    return false
end

-- Image bytes -> an A8R8G8B8 DDS no larger than maxSize a side, or nil and
-- why. Runs in the read lane: everything it needs is required here.
local function decode(bytes, maxSize)
    local ok, result = pcall(function()
        local ffi = require('ffi')
        pcall(ffi.cdef, [[
            typedef struct { unsigned long d1; unsigned short d2, d3; unsigned char d4[8]; } AKX_WICGUID;
            long __stdcall CoInitializeEx(void *, unsigned long);
            void __stdcall CoUninitialize(void);
            long __stdcall WICCreateImagingFactory_Proxy(unsigned int, void **);
        ]])
        local ole, wic = ffi.load('ole32'), ffi.load('windowscodecs')
        -- vtable slot `index` of a COM object, called with the object first
        local function call(obj, index, signature, ...)
            local fn = ffi.cast('long (__stdcall *)(void *' .. signature .. ')', ffi.cast('void ***', obj)[0][index])
            return fn(obj, ...)
        end
        local held, out = {}, ffi.new('void *[1]')
        local function get(what, hr)
            if hr < 0 then error(('%s (0x%08X)'):format(what, hr % 4294967296), 0) end
            held[#held + 1] = out[0]
            return out[0]
        end
        local initialized = ole.CoInitializeEx(nil, 0) >= 0
        local done, pixels = pcall(function()
            local factory = get('no WIC factory', wic.WICCreateImagingFactory_Proxy(0x237, out))
            local stream = get('CreateStream failed', call(factory, 14, ', void **', out))
            local buffer = ffi.new('uint8_t[?]', #bytes)
            ffi.copy(buffer, bytes, #bytes)
            local hr = call(stream, 16, ', void *, unsigned long', buffer, #bytes)   -- InitializeFromMemory
            if hr < 0 then error('InitializeFromMemory failed', 0) end
            local decoder = get('no decoder for it', call(factory, 4, ', void *, const void *, int, void **', stream, nil, 1, out))
            local frame = get('GetFrame failed', call(decoder, 13, ', unsigned int, void **', 0, out))
            local converter = get('CreateFormatConverter failed', call(factory, 10, ', void **', out))
            local bgra = ffi.new('AKX_WICGUID', 0x6fddc324, 0x4e03, 0x4bfe, {0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f})
            hr = call(converter, 8, ', void *, const AKX_WICGUID *, int, void *, double, int', frame, bgra, 0, nil, 0, 0)
            if hr < 0 then error('conversion to BGRA failed', 0) end
            local w, h = ffi.new('unsigned int[1]'), ffi.new('unsigned int[1]')
            if call(converter, 3, ', unsigned int *, unsigned int *', w, h) < 0 then error('GetSize failed', 0) end
            local sw, sh = tonumber(w[0]), tonumber(h[0])
            if sw < 1 or sh < 1 or sw > 8192 or sh > 8192 then error(('%dx%d is out of range'):format(sw, sh), 0) end
            local src = ffi.new('uint8_t[?]', sw * sh * 4)
            hr = call(converter, 7, ', const void *, unsigned int, unsigned int, uint8_t *', nil, sw * 4, sw * sh * 4, src)
            if hr < 0 then error('CopyPixels failed', 0) end
            return {src = src, sw = sw, sh = sh}
        end)
        for i = #held, 1, -1 do call(held[i], 2, '') end   -- Release
        if initialized then ole.CoUninitialize() end
        if not done then error(pixels, 0) end
        local src, sw, sh = pixels.src, pixels.sw, pixels.sh
        -- each axis: the largest power of two within the source and maxSize
        local function side(n) local p = 1; while p * 2 <= n and p * 2 <= maxSize do p = p * 2 end; return p end
        local dw, dh = side(sw), side(sh)
        local dst = ffi.new('uint8_t[?]', dw * dh * 4)
        local xs = ffi.new('int32_t[?]', dw + 1)
        for x = 0, dw do xs[x] = math.floor(x * sw / dw) end
        -- an area average, colour weighted by alpha so clear pixels do not bleed
        for y = 0, dh - 1 do
            local y0, y1 = math.floor(y * sh / dh), math.floor((y + 1) * sh / dh)
            for x = 0, dw - 1 do
                local x0, x1 = xs[x], xs[x + 1]
                local b, g, r, a = 0, 0, 0, 0
                for yy = y0, y1 - 1 do
                    local row = yy * sw * 4
                    for xx = x0, x1 - 1 do
                        local i = row + xx * 4
                        local pa = src[i + 3]
                        b, g, r, a = b + src[i] * pa, g + src[i + 1] * pa, r + src[i + 2] * pa, a + pa
                    end
                end
                local o = (y * dw + x) * 4
                if a > 0 then
                    dst[o], dst[o + 1], dst[o + 2] = math.floor(b / a + 0.5), math.floor(g / a + 0.5), math.floor(r / a + 0.5)
                end
                dst[o + 3] = math.floor(a / ((y1 - y0) * (x1 - x0)) + 0.5)
            end
        end
        local header = ffi.new('uint32_t[32]')
        header[0], header[1], header[2] = 0x20534444, 124, 0x100F   -- 'DDS ', size, CAPS|HEIGHT|WIDTH|PITCH|PIXELFORMAT
        header[3], header[4], header[5], header[7] = dh, dw, dw * 4, 1   -- one level
        header[19], header[20], header[22] = 32, 0x41, 32                -- RGB | ALPHAPIXELS, 32 bits
        header[23], header[24], header[25], header[26] = 0x00FF0000, 0x0000FF00, 0x000000FF, 0xFF000000
        header[27] = 0x1000                                              -- DDSCAPS_TEXTURE
        return ffi.string(header, 128) .. ffi.string(dst, dw * dh * 4)
    end)
    if ok then return result end
    return nil, tostring(result)
end
M._decode = decode   -- for the tests

-- Runs in a lane (io and its arguments only) and, with a stand-in linda, as
-- the sync fallback. A short range read is an error (never half a DDS).
local function worker(linda, key, path, offset, size, maxBytes, maxSize, bufAddr, bufCap)
    local t0 = os.clock()
    local file, err = io.open(path, 'rb')
    if not file then linda:send(key, {error = tostring(err)}); return end
    local bytes
    if offset then
        local at = file:seek('set', offset)
        bytes = at == offset and file:read(size) or nil
    else
        bytes = file:read(maxBytes and maxBytes + 1 or '*a')
    end
    file:close()
    if not bytes or #bytes == 0 then
        linda:send(key, {error = 'empty file'})
        return
    end
    if size and #bytes ~= size then
        linda:send(key, {error = ('short read: %d of %d bytes'):format(#bytes, size)})
        return
    end
    if maxBytes and #bytes > maxBytes then
        linda:send(key, {error = ('file exceeds %d byte limit'):format(maxBytes)})
        return
    end
    local readMs = (os.clock() - t0) * 1000
    -- buffers: the bytes go into the requester's buffer (it keeps the buffer
    -- until this answer arrives), so the game thread never gets the string.
    -- Only a plain ranged read; anything else answers as before.
    if bufAddr and not maxSize and #bytes <= (bufCap or 0) then
        local okFfi, ffi = pcall(require, 'ffi')
        if okFfi then
            ffi.copy(ffi.cast('uint8_t *', bufAddr), bytes, #bytes)
            linda:send(key, {size = #bytes, readMs = readMs, inBuffer = true})
            return
        end
    end
    if maxSize and bytes:sub(1, 4) ~= 'DDS ' then
        t0 = os.clock()
        local dds, err = decode(bytes, maxSize)
        local decodeMs = (os.clock() - t0) * 1000
        -- what WIC cannot read still goes to D3DX, as before 0.3.0
        linda:send(key, {bytes = dds or bytes, readMs = readMs, decodeMs = decodeMs, decodeError = err})
        return
    end
    linda:send(key, {bytes = bytes, readMs = readMs})
end

-- The reader lane: read requests off the linda in order, each answered on its
-- own key, until the script's state closes.
local function reader(linda)
    while true do
        local _, request = linda:receive(1.0, 'read')
        if request then
            local ok, err = pcall(worker, linda, request.key, request.path, request.offset, request.size,
                request.maxBytes, request.maxSize, request.buf, request.cap)
            if not ok then linda:send(request.key, {error = tostring(err)}) end
        end
    end
end

M._worker = worker   -- for the tests

-- buffers: free FFI buffers kept for reuse, at most this many (others go to
-- the GC). A buffer is only handed out again once its read has answered.
local BUFFER_KEEP, BUFFER_STEP = 8, 65536
-- Every buffer a read may still write into, held here as well as by its
-- loader: a loader dropped while its lane is mid-read cannot free one.
local inFlight = {}
local ffiM do
    local ok, f = pcall(require, 'ffi')
    ffiM = ok and f or nil
end

--- UVs of cell `id` in a grid atlas, or nil when the id is not in it:
--- `atlas_sizes = {{W, H}, ...}` (one per page; the grid is laid out on the
--- first), `cell_size = {w, h}`, optional `padding` and `first_id`. Ids run
--- across, then down, then onto the next page. Builds no table.
function M.atlasRect(a, id)
    local p = a.padding or 0
    local cw, ch = a.cell_size[1], a.cell_size[2]
    local first = a.atlas_sizes[1]
    local cols = math.floor((first[1] + p) / (cw + p))
    local per = cols * math.floor((first[2] + p) / (ch + p))
    local rel = id - (a.first_id or 0)
    if rel < 0 or per <= 0 then return nil end
    local sizes = a.atlas_sizes[math.floor(rel / per) + 1]
    if not sizes then return nil end
    local idx = rel % per
    local x = p + (idx % cols) * (cw + p)
    local y = p + math.floor(idx / cols) * (ch + p)
    local W, H = sizes[1], sizes[2]
    return x / W, y / H, (x + cw) / W, (y + ch) / H
end

function M.new(opts)
    assert(type(opts) == 'table', 'akacross.textures: options required')
    assert(type(opts.textures) == 'table', 'akacross.textures: textures table required')
    assert(type(opts.path) == 'function', 'akacross.textures: path(name) required')
    local imgui = opts.imgui
    if not imgui then imgui = require('akacross.mimgui') end
    return setmetatable({
        imgui = imgui,
        textures = opts.textures,
        maxBytes = opts.maxBytes,
        asyncOnly = opts.asyncOnly == true,
        syncOnly = opts.syncOnly == true,
        path = opts.path,
        ready = opts.ready or function() return true end,
        fetch = opts.fetch,
        decode = type(opts.decode) == 'table' and opts.decode or nil,
        exists = opts.exists or defaultExists,
        debug = opts.debug or function(message) L.line(message) end,
        -- optional: false when the per-texture "read ... ms" line would go nowhere,
        -- so it is not formatted (a few hundred bytes of garbage a texture)
        traceOn = opts.traceOn,
        buffers = opts.buffers == true and ffiM ~= nil,
        pool = {},           -- free {buf, cap, addr} for buffers mode
        queue = {}, reading = {}, retiredReads = {}, pending = {}, failed = {}, fetching = {}, sequence = 0,
        linda = nil, laneGen = nil, reader = nil,
    }, Loader)
end

-- A buffer of at least `size` bytes from the pool, or a new one rounded up to
-- BUFFER_STEP; nil when one cannot be made (the read then comes back as a
-- string).
function Loader:_takeBuffer(size)
    local pool = self.pool
    for i = #pool, 1, -1 do
        local b = pool[i]
        if b.cap >= size then
            table.remove(pool, i)
            return b
        end
    end
    local cap = math.ceil(size / BUFFER_STEP) * BUFFER_STEP
    local ok, buf = pcall(ffiM.new, 'uint8_t[?]', cap)
    if not ok then return nil end
    return {buf = buf, cap = cap, addr = tonumber(ffiM.cast('uintptr_t', buf))}
end

-- Back to the pool: only once nothing can still write into it (its read has
-- answered, or the reader lane has died).
function Loader:_giveBuffer(b)
    if not b then return end
    inFlight[b] = nil
    if #self.pool < BUFFER_KEEP then self.pool[#self.pool + 1] = b end
end

function Loader:_syncRead(name, path, offset, size)
    local result
    worker({send = function(_, _, value) result = value end}, name, path, offset, size, self.maxBytes)
    if result and result.bytes then
        self.pending[name] = {bytes = result.bytes, readMs = result.readMs, sync = true}
    else
        self.failed[name] = true
        self.debug(('%s: file read failed (sync): %s'):format(name, tostring(result and result.error)))
    end
end

function Loader:_startRead(name, path, offset, size)
    if self.syncOnly then
        self:_syncRead(name, path, offset, size)
        return
    end
    self.sequence = self.sequence + 1
    local readKey = 'tex_' .. name .. '_' .. self.sequence
    if self.laneGen == nil then
        local ok, err = pcall(function()
            local lanes = require('lanes')
            if lanes.configure then pcall(lanes.configure) end
            self.linda = lanes.linda()
            self.laneGen = lanes.gen('*', {
                package = {path = package.path, cpath = package.cpath},
            }, reader)
        end)
        if not ok then
            self.laneGen = false
            self.debug('texture loader: lanes unavailable, sync fallback (' .. tostring(err) .. ')')
        end
    end

    -- a reader that died (it should not: each read is pcall'd) is replaced
    local lane = self.reader
    if lane and (lane.status == 'error' or lane.status == 'cancelled' or lane.status == 'done') then lane = nil end
    if self.laneGen and not lane then
        local ok, started = pcall(self.laneGen, self.linda)
        if ok then
            lane, self.reader = started, started
        else
            -- Said once: a lane that will not start does not start later.
            self.laneGen = false
            self.debug('texture loader: lane start failed, sync from now on (' .. tostring(started) .. ')')
        end
    end
    if lane then
        local maxSize = self.decode and self.decode.maxSize
        if type(maxSize) == 'function' then maxSize = maxSize() end
        maxSize = tonumber(maxSize)
        if maxSize and maxSize < 1 then maxSize = nil end
        local buffer = self.buffers and offset and size and not maxSize and self:_takeBuffer(size) or nil
        if buffer then inFlight[buffer] = true end
        self.linda:send('read', {key = readKey, path = path, offset = offset, size = size,
            maxBytes = self.maxBytes, maxSize = maxSize,
            buf = buffer and buffer.addr or nil, cap = buffer and buffer.cap or nil})
        self.reading[name] = {key = readKey, lane = lane, buffer = buffer}
        return
    end
    if self.asyncOnly then
        self.failed[name] = true
        self.debug(('%s: asynchronous file read unavailable'):format(name))
        return
    end
    self:_syncRead(name, path, offset, size)
end

function Loader:want(name, priority)
    if self.textures[name] == nil and not self.failed[name] then self.queue[name] = priority or 0 end
end

function Loader:cancel(name)
    self.queue[name] = nil
    local pending = self.pending[name]
    if pending and pending.buffer then self:_giveBuffer(pending.buffer) end
    self.pending[name] = nil
    if self.reading[name] then
        self.reading[name].name = name
        self.retiredReads[#self.retiredReads + 1] = self.reading[name]
        self.reading[name] = nil
    end
end

function Loader:isBusy(name)
    if self.reading[name] or self.pending[name] or self.queue[name] then return true end
    for _, request in ipairs(self.retiredReads) do if request.name == name then return true end end
    return false
end

function Loader:release(name)
    local texture = self.textures[name]
    self:cancel(name)
    self.failed[name] = nil
    self.textures[name] = nil
    if texture ~= nil and type(self.imgui.ReleaseTexture) == 'function' then
        if type(self.imgui.IsInitialized) == 'function' and not self.imgui.IsInitialized() then return end
        local ok, err = pcall(self.imgui.ReleaseTexture, texture)
        if not ok then self.debug(('%s: release failed: %s'):format(name, tostring(err))) end
    end
end

function Loader:pump()
    for name in pairs(self.queue) do
        if self.textures[name] ~= nil or self.failed[name] then
            self.queue[name] = nil
        elseif not self.reading[name] and not self.pending[name] then
            if not self.ready(name) then
                if self.fetch and not self.fetching[name] then
                    self.fetching[name] = true
                    local function done() self.fetching[name] = nil end
                    if not self.fetch(name, done) then self.fetching[name] = nil end
                end
            else
                local path, offset, size = self.path(name, self.exists)
                if path then self:_startRead(name, path, offset, size) end
            end
        end
    end

    if self.linda then
        for name, request in pairs(self.reading) do
            local key, value = self.linda:receive(0, request.key)
            if key and value then
                self.reading[name] = nil
                if not self.queue[name] or self.failed[name] then
                    -- cancelled while the lane was reading: drop the bytes
                    self:_giveBuffer(request.buffer)
                elseif value.inBuffer and request.buffer then
                    self.pending[name] = {buffer = request.buffer, size = value.size, readMs = value.readMs or 0}
                elseif value.bytes then
                    self:_giveBuffer(request.buffer)
                    self.pending[name] = {bytes = value.bytes, readMs = value.readMs or 0,
                        decodeMs = value.decodeMs, decodeError = value.decodeError}
                else
                    self:_giveBuffer(request.buffer)
                    self.failed[name] = true
                    self.debug(('%s: read failed: %s'):format(name, tostring(value.error)))
                end
            elseif request.lane and (request.lane.status == 'error' or request.lane.status == 'cancelled') then
                -- the lane has stopped: nothing writes into its buffer now
                self:_giveBuffer(request.buffer)
                self.reading[name] = nil
                if self.queue[name] then self.failed[name] = true end
                self.debug(('%s: asynchronous file read %s'):format(name, request.lane.status))
            end
        end
        for i = #self.retiredReads, 1, -1 do
            local request = self.retiredReads[i]
            local key = self.linda:receive(0, request.key)
            if key or (request.lane and (request.lane.status == 'error' or request.lane.status == 'cancelled')) then
                self:_giveBuffer(request.buffer)
                table.remove(self.retiredReads, i)
            end
        end
    end

    -- One creation per render tick: the most urgent read that has arrived.
    local name, data, best
    for n, d in pairs(self.pending) do
        local priority = self.queue[n] or 0
        if not name or priority < best then name, data, best = n, d, priority end
    end
    if not name then return end
    self.pending[name] = nil
    local src, n
    if data.buffer then src, n = data.buffer.buf, data.size else src, n = data.bytes, #data.bytes end
    local t0 = os.clock()
    local ok, texture = pcall(self.imgui.CreateTextureFromFileInMemory, src, n)
    local createMs = (os.clock() - t0) * 1000
    -- D3DX has read the bytes by the time it returns
    if data.buffer then self:_giveBuffer(data.buffer) end
    if ok and texture then
        self.textures[name] = texture
        if not self.traceOn or self.traceOn() then
            local decoded = ''
            if data.decodeError then decoded = (', WIC: %s - D3DX'):format(data.decodeError)
            elseif data.decodeMs then decoded = (', decode %.0f ms'):format(data.decodeMs) end
            self.debug(('%s: read %.0f ms (%s)%s, create %.0f ms, %.0f KB'):format(
                name, data.readMs or 0, data.sync and 'sync' or 'worker', decoded, createMs, n / 1024))
        end
    else
        self.failed[name] = true
        self.debug(('%s: texture creation failed after %.0f ms'):format(name, createMs))
    end
end

return M
