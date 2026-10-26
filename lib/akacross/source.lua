--[[
    akacross.source - keeping a dataset in sync with a server, behind a
    per-server source (docs/WANTED_SOURCES.md): how this client learns
    something varies by server (a /wanted reply in chat, a textdraw);
    everything downstream is the same.

        source.id          matches a profile id from akacross.rp
        source.label       human text, for a settings panel
        source.sends       does this put a line on the wire?
        source.setup(deps) inject facts and effects
        source.feedMessage(color, text) -> nil | false | {clr, text}
        source.feedTextDraw(id, data)   -> nil | {id, data}
        source.feedCommand(command)     what the player typed
        source.tick(now)
        source.stop() / source.start()  optional lifecycle

    `sends` switches off the mute check, AFK and focus guards, ownership claim
    and Refresh settings for a source that never sends. With nothing selected
    (an unknown server) the set is inert: it suppresses nothing and sends
    nothing - never another server's source as a fallback.

        local sources = require('akacross.source').new{label = 'WTD'}
        sources:register(require('wanted.source.hrp'))
        sources:selectFor(rp.profileId())
        rp.onProfile(function(p) sources:selectFor(p.id) end)

        function sampev.onServerMessage(c, t) return sources:feedMessage(c, t) end
        -- main loop:  sources:tick(os.clock())
]]

local M = { _VERSION = '0.1.3' }
-- The default `log`: the script's logger (akacross.log), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('source').line or print
end

-- table.unpack exists in game through LUAJIT_ENABLE_LUA52COMPAT.
local unpack = table.unpack or unpack

local Set = {}
Set.__index = Set

-- new{label =, log =} -> registry, one per mod.
function M.new(opts)
    opts = opts or {}
    return setmetatable({
        label     = opts.label or 'source',
        log       = opts.log or DEFAULT_LOG,
        sources   = {},     -- id -> impl
        order     = {},     -- registration order, for listing
        active    = nil,
        wanted    = nil,    -- the id asked for, even when nothing matched it
        listeners = {},
        reported  = {},     -- ids already complained about, so it is once
    }, Set)
end

--- register(impl): impl.id is required; the same id again replaces (a reload).
function Set:register(impl)
    if type(impl) ~= 'table' or type(impl.id) ~= 'string' then
        self.log(('akacross.source: %s ignored a source with no id'):format(self.label))
        return self
    end
    if not self.sources[impl.id] then self.order[#self.order + 1] = impl.id end
    self.sources[impl.id] = impl
    return self
end

function Set:get(id) return self.sources[id] end

--- Every registered id, in registration order.
function Set:ids()
    local out = {}
    for i, id in ipairs(self.order) do out[i] = id end
    return out
end

-- ---------------------------------------------------------------------------
-- Selection
-- ---------------------------------------------------------------------------
local function callOptional(self, impl, name)
    if not impl or type(impl[name]) ~= 'function' then return end
    local ok, err = pcall(impl[name], impl)
    if not ok then
        self.log(('akacross.source: %s %s.%s failed: %s')
            :format(self.label, impl.id, name, tostring(err)))
    end
end

local function fire(self)
    for _, fn in ipairs(self.listeners) do
        local ok, err = pcall(fn, self.active)
        if not ok then
            self.log(('akacross.source: %s select listener failed: %s')
                :format(self.label, tostring(err)))
        end
    end
end

-- selectFor(id) -> impl | nil. `id` is a server's (an akacross.rp profile id).
-- Selecting the active one is a no-op, so repeated onProfile calls are safe.
function Set:selectFor(id)
    self.wanted = id
    local impl = id and self.sources[id] or nil

    if impl == self.active then return self.active end

    callOptional(self, self.active, 'stop')
    self.active = impl
    callOptional(self, impl, 'start')

    if impl then
        self.log(('akacross.source: %s using %s'):format(self.label, impl.label or impl.id))
    elseif id then
        -- Once per id (the listener fires again on a reconnect).
        if not self.reported[id] then
            self.reported[id] = true
            self.log(('akacross.source: %s has no source for %q - inert until one exists')
                :format(self.label, id))
        end
    end

    fire(self)
    return self.active
end

--- The active implementation, or nil.
function Set:current() return self.active end

--- The id that was asked for: "on Unity with nothing for it" differs from
--- "nobody said where we are" (current() is nil for both).
function Set:requested() return self.wanted end

--- Does the active source put anything on the wire? False when inert.
function Set:sends()
    return (self.active and self.active.sends) and true or false
end

--- Human text for a settings panel.
function Set:describe()
    if self.active then return self.active.label or self.active.id end
    if self.wanted then return ('no source for %s'):format(self.wanted) end
    return 'not detected yet'
end

--- onSelect(fn): fn(impl or nil) on every change; at once if one is selected.
function Set:onSelect(fn)
    self.listeners[#self.listeners + 1] = fn
    if self.active then pcall(fn, self.active) end
    return self
end

-- ---------------------------------------------------------------------------
-- Forwarding
-- ---------------------------------------------------------------------------
-- Each forward is pcall'd and returns the inert answer on failure: a handler
-- that throws inside samp.events stops every mod in the state seeing chat.
local function guard(self, name, fn, inert)
    local ok, result = pcall(fn)
    if ok then return result end
    self.log(('akacross.source: %s %s failed: %s'):format(self.label, name, tostring(result)))
    return inert
end

function Set:feedMessage(color, text)
    local impl = self.active
    if not impl or type(impl.feedMessage) ~= 'function' then return nil end
    return guard(self, 'feedMessage', function() return impl.feedMessage(color, text) end, nil)
end

function Set:feedTextDraw(id, data)
    local impl = self.active
    if not impl or type(impl.feedTextDraw) ~= 'function' then return nil end
    return guard(self, 'feedTextDraw', function() return impl.feedTextDraw(id, data) end, nil)
end

-- From sampev.onSendCommand: for a source whose server state the player can
-- change by typing the same command (a toggled panel).
function Set:feedCommand(command)
    local impl = self.active
    if not impl or type(impl.feedCommand) ~= 'function' then return nil end
    return guard(self, 'feedCommand', function() return impl.feedCommand(command) end, nil)
end

function Set:tick(now)
    local impl = self.active
    if not impl or type(impl.tick) ~= 'function' then return end
    guard(self, 'tick', function() return impl.tick(now) end, nil)
end

-- call(name, ...): anything else a source may implement (`armRefresh`); a
-- source without it does nothing.
function Set:call(name, ...)
    local impl = self.active
    if not impl or type(impl[name]) ~= 'function' then return nil end
    -- n, not #args: an explicit nil must not truncate the list.
    local n, args = select('#', ...), {...}
    return guard(self, name, function() return impl[name](unpack(args, 1, n)) end, nil)
end

return M
