--[[
    akacross.textdraw - reading the SA-MP textdraw pool.

    sampev.onShowTextDraw is free but only sees textdraws created while it
    listens; a pool sweep sees everything but costs ~2300 native calls. watch()
    pairs them: the hook as the primary signal, a slow sweep as the
    reconcile. Natives are injected (defaults from _G; the tests pass a fake
    pool).
]]

local M = { _VERSION = '0.2.3' }
-- The default `log`: the script's logger (akacross.log), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('textdraw').line or print
end

-- 2048 server textdraws plus 256 player textdraws.
M.MAX_ID = 2303

-- An explicit list: `{exists = nil}` is an empty table to pairs(), and the pool
-- would read as empty.
local NATIVE_KEYS = {'exists', 'getString', 'getPos', 'getLetter', 'getBox',
                     'setLetter', 'setBox'}

local natives = {}

-- A plain index, not rawget: moondev fronts _G with a metatable, and rawget
-- would read every native as nil. A missing native falls back to `fallback`.
local function bind(name, fallback)
    local ok, fn = pcall(function() return _G[name] end)
    if ok and type(fn) == 'function' then return fn end
    return fallback
end

--- Re-read the natives from _G (at load and in setup()).
function M.rebind()
    natives.exists    = bind('sampTextdrawIsExists')
    natives.getString = bind('sampTextdrawGetString')
    natives.getPos    = bind('sampTextdrawGetPos')
    natives.getLetter = bind('sampTextdrawGetLetterSizeAndColor')
    natives.getBox    = bind('sampTextdrawGetBoxEnabledColorAndSize')
    natives.setLetter = bind('sampTextdrawSetLetterSizeAndColor')
    natives.setBox    = bind('sampTextdrawSetBoxColorAndSize')
    return M
end
M.rebind()

--- setup{exists =, getString =, getPos =, ...} - override any native. Anything
--- omitted keeps whatever _G had. This is the test seam.
function M.setup(opts)
    for _, key in ipairs(NATIVE_KEYS) do
        if opts and opts[key] then natives[key] = opts[key] end
    end
    return M
end

-- ---------------------------------------------------------------------------
-- Text
-- ---------------------------------------------------------------------------
-- SA-MP `~x~` tokens: colours (~r~ ~g~ ~b~ ~w~ ~y~ ~p~ ~l~), line break (~n~),
-- size (~h~), key names (~k~~VEHICLE_ENTER_EXIT~). Stripped, patterns need not
-- know the server's colours.
local TOKEN = '~[^~]*~'

--- Drop every formatting token. `~n~` goes too - use lines() to keep it.
function M.strip(s)
    if type(s) ~= 'string' then return '' end
    return (s:gsub(TOKEN, ''))
end

-- Split on `~n~`, then strip each piece (stripping first would remove the line
-- breaks). Empty lines are kept: they are layout.
function M.lines(s)
    local out = {}
    if type(s) ~= 'string' then return out end
    -- gmatch cannot express "and the tail after the last separator", so walk it
    local from = 1
    while true do
        local a, b = s:find('~n~', from, true)
        if not a then
            out[#out + 1] = M.strip(s:sub(from))
            break
        end
        out[#out + 1] = M.strip(s:sub(from, a - 1))
        from = b + 1
    end
    return out
end

-- ---------------------------------------------------------------------------
-- The pool
-- ---------------------------------------------------------------------------
function M.exists(id)
    if not natives.exists then return false end
    local ok, result = pcall(natives.exists, id)
    return ok and result == true
end

--- The raw string, tokens intact, or nil when the slot is empty.
function M.get(id)
    if not natives.getString or not M.exists(id) then return nil end
    local ok, text = pcall(natives.getString, id)
    if not ok or type(text) ~= 'string' then return nil end
    return text
end

--- x, y or nil.
function M.pos(id)
    if not natives.getPos then return nil end
    local ok, x, y = pcall(natives.getPos, id)
    if not ok or type(x) ~= 'number' then return nil end
    return x, y
end

--[[
    find(predicate, opts) -> list of {id =, text =, x =, y =}
    predicate(id, text, x, y) -> truthy to collect; `text` is raw (strip() it
    yourself when matching words).
        opts.from, opts.to   bound the sweep (default 0..MAX_ID)
        opts.limit           stop after this many matches
        opts.pos             false skips reading positions (half the calls)
]]
function M.find(predicate, opts)
    opts = opts or {}
    local from  = opts.from or 0
    local to    = opts.to or M.MAX_ID
    local limit = opts.limit
    local wantPos = opts.pos ~= false
    local found = {}

    for id = from, to do
        local text = M.get(id)
        if text then
            local x, y
            if wantPos then x, y = M.pos(id) end
            local ok, hit = pcall(predicate, id, text, x, y)
            if ok and hit then
                found[#found + 1] = {id = id, text = text, x = x, y = y}
                if limit and #found >= limit then return found end
            end
        end
    end
    return found
end

--- The first match, or nil. The shape almost every caller actually wants.
function M.first(predicate, opts)
    opts = opts or {}
    opts.limit = 1
    local found = M.find(predicate, opts)
    return found[1]
end

-- ---------------------------------------------------------------------------
-- Hiding
-- ---------------------------------------------------------------------------
--[[
    Blanking a textdraw a mod has replaced with its own drawing: letter size
    zeroed, never deleted, so its string stays readable. A box is zeroed
    separately (a boxed textdraw would leave its rectangle). Originals are
    remembered so restore() puts them back on unload.
]]
local hidden = {}

function M.isHidden(id) return hidden[id] ~= nil end

--- Everything currently blanked, as {id, ...}.
function M.hiddenIds()
    local out = {}
    for id in pairs(hidden) do out[#out + 1] = id end
    table.sort(out)
    return out
end

function M.hide(id)
    if hidden[id] or not M.exists(id) then return false end
    if not natives.setLetter then return false end

    local okL, lx, ly, colour = pcall(natives.getLetter, id)
    if not okL then return false end
    local okB, box, boxColour, bw, bh = pcall(natives.getBox, id)

    hidden[id] = {lx = lx, ly = ly, colour = colour,
                  box = okB and box or nil, boxColour = boxColour, bw = bw, bh = bh}

    pcall(natives.setLetter, id, 0, 0, colour)
    -- box off, size preserved, so restore only has to flip the flag back
    if okB and box and box ~= 0 and natives.setBox then
        pcall(natives.setBox, id, 0, boxColour, bw, bh)
    end
    return true
end

function M.restore(id)
    local was = hidden[id]
    if not was then return false end
    hidden[id] = nil
    -- Ids are reused within a session: best effort, never fatal.
    if M.exists(id) and natives.setLetter then
        pcall(natives.setLetter, id, was.lx, was.ly, was.colour)
        if was.box and was.box ~= 0 and natives.setBox then
            pcall(natives.setBox, id, was.box, was.boxColour, was.bw, was.bh)
        end
    end
    return true
end

function M.restoreAll()
    local n = 0
    for _, id in ipairs(M.hiddenIds()) do
        if M.restore(id) then n = n + 1 end
    end
    return n
end

-- blankRpc(data): blank a textdraw in the ShowTextDraw RPC, so it is never
-- drawn even once; `text` stays readable from the pool afterwards. Mutates and
-- returns the table, for `return {id, td.blankRpc(data)}`.
function M.blankRpc(data)
    if type(data) ~= 'table' then return data end
    data.letterWidth, data.letterHeight = 0, 0
    data.boxColor = 0
    data.backgroundColor = 0
    return data
end

-- ---------------------------------------------------------------------------
-- watch
-- ---------------------------------------------------------------------------
--[[
    watch(spec) -> watcher

    spec.match(id, text, x, y)   which textdraw is this about
    spec.onChange(text, id)      when the matched text changes, and once when
                                 first seen
    spec.onLost()                when the watched textdraw goes away
    spec.hz                      reconcile sweeps per second (default 2)
    spec.opts                    passed through to find() - `from`/`to`/`pos`

        local w = td.watch{match = ..., onChange = ...}
        function sampev.onShowTextDraw(id, data) w:feed(id, data.text) end
        -- and in the main loop:
        w:tick(os.clock())

    Both paths share one change detection: seen twice, onChange fires once.
]]
local Watcher = {}
Watcher.__index = Watcher

function M.watch(spec)
    return setmetatable({
        match    = spec.match or function() return false end,
        onChange = spec.onChange,
        onLost   = spec.onLost,
        interval = 1 / (spec.hz or 2),
        opts     = spec.opts,
        log      = spec.log or DEFAULT_LOG,
        id       = nil,
        text     = nil,
        lastSweep = -math.huge,
    }, Watcher)
end

function Watcher:_announce(id, text)
    if text == self.text and id == self.id then return false end
    self.id, self.text = id, text
    if self.onChange then
        local ok, err = pcall(self.onChange, text, id)
        if not ok then
            self.log(('akacross.textdraw: onChange failed: %s'):format(tostring(err)))
        end
    end
    return true
end

-- feed(id, text, x, y): from sampev.onShowTextDraw. The text and position come
-- from the RPC - the pool entry does not exist yet. Without x and y a
-- position-matching watcher cannot match.
function Watcher:feed(id, text, x, y)
    if type(text) ~= 'string' then return false end
    local ok, hit = pcall(self.match, id, text, x, y)
    if not ok or not hit then return false end
    return self:_announce(id, text)
end

-- tick(now): the rate-limited sweep. Finds a textdraw that already existed,
-- and notices changes sent by SetString (which sends no ShowTextDraw).
function Watcher:tick(now)
    if (now - self.lastSweep) < self.interval then return false end
    self.lastSweep = now

    -- Re-read the one we already hold before walking the whole pool for it.
    if self.id then
        local text = M.get(self.id)
        if text then
            local ok, hit = pcall(self.match, self.id, text, nil, nil)
            if ok and hit then return self:_announce(self.id, text) end
        end
        -- gone, or no longer a match: fall through to a full sweep
        self.id, self.text = nil, nil
        if self.onLost then pcall(self.onLost) end
    end

    local hit = M.first(self.match, self.opts)
    if not hit then return false end
    return self:_announce(hit.id, hit.text)
end

--- Current text, or nil when nothing is being watched.
function Watcher:current() return self.text end

--- Forget what is held, so the next tick re-finds it (a reconnect).
function Watcher:reset()
    self.id, self.text = nil, nil
    self.lastSweep = -math.huge
    return self
end

return M
