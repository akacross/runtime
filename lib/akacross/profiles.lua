--[[
    akacross.profiles - per-username list profiles (autobind's skin and name
    lists; any user-editable list of names or ids).

        local profiles = require('akacross.profiles')
        local friends = profiles.new({ field = 'names', ... })   -- see spec
        friends.init({ store = FriendProfiles, fetchJson = ..., save = ... })
        if friends.has(nickname) then ... end

    The store is a plain table registered with the mod's config set, e.g.
    { migrated = false, lastUser = "", users = {} }, whose clear hook empties
    `users` when the file mentions it.

    A profile is a named list from a `url` (read-only in the editor) or
    `manual`; switching keeps the current list as the start. Every SA-MP
    nickname owns its own profiles and active profile (store.users[name]),
    seeded with the kind's defaults; before the name is known the last one
    seen is used, else "default". has() is a table lookup (the vest check asks
    for every nearby player).

    A kind supplies (spec):

      field                  the profile key holding the set ('skins', 'names')
      defaultProfiles(new)   -> array of profiles for a new username; `new` is
                             newProfile(name, source, url)
      parseResponse(data)    -> set, count, meta  |  nil when malformed
      parseText(text)        -> set, count, invalid tokens
      sorted(set)            -> array for display
      normalize(key)         -> the set key for one item, or nil if invalid
      migrate(user, old)     optional: fold the pre-profile config into the
                             first user seeded; old comes from ctx.legacy()

    A set is {[key] = true}. A malformed reply is rejected whole: it never
    replaces a working list. Pure at load (loads under plain luajit).
]]

local M = { _VERSION = '0.1.1' }

local DEFAULT_USER = 'default'
local POLL_INTERVAL = 1.0

M.DEFAULT_USER = DEFAULT_USER

local function countSet(set)
    local n = 0
    for _ in pairs(set) do n = n + 1 end
    return n
end
M.countSet = countSet

--- The local player's SA-MP nickname, or nil before SA-MP is up. Guarded: the
--- vest check's hot path.
function M.localNickname()
    if not (isSampAvailable and isSampAvailable()) then return nil end
    local ok, found, playerId = pcall(sampGetPlayerIdByCharHandle, PLAYER_PED)
    if not (ok and found) then return nil end
    local okName, nickname = pcall(sampGetPlayerNickname, playerId)
    return okName and nickname or nil
end

function M.new(spec)
    assert(type(spec.field) == 'string', 'profiles: spec.field required')
    local field = spec.field
    local P = { DEFAULT_USER = DEFAULT_USER, revision = 0 }

    local store          -- the persisted table
    local fetchJson      -- function(url, callback(decoded or nil))
    local nameProvider   -- function() -> nickname or nil
    local legacy         -- function() -> pre-profile config, or nil
    local onSave         -- function() persists the store

    local currentName
    local lastPoll = -math.huge
    -- Transient per-profile state, weak-keyed, never saved.
    local pending = setmetatable({}, {__mode = 'k'})
    local lastError = setmetatable({}, {__mode = 'k'})

    --- Bumped on every change a cached view depends on; the UI re-sorts then.
    local function touch() P.revision = P.revision + 1 end
    local function save() if onSave then onSave() end end

    local function newProfile(name, source, url)
        return {
            name = name,
            source = source or 'manual',
            url = url or '',
            autoFetch = source == 'url',
            [field] = {},
            count = 0,
            fetchedAt = 0,
            listVersion = 0,
        }
    end
    P.newProfile = newProfile

    P.parseResponse = spec.parseResponse
    P.parseText = spec.parseText
    P.sorted = spec.sorted
    P.normalize = spec.normalize

    function P.items(p) return p[field] end

    --- ctx.store      the persisted table (registered with the config set)
    --- ctx.fetchJson  function(url, cb) - cb receives the decoded body or nil
    --- ctx.nickname   function() -> the local player's nickname or nil;
    ---                defaults to asking SA-MP for PLAYER_PED's name
    --- ctx.legacy     function() -> the pre-profile config for migrate()
    --- ctx.save       function() persisting the store
    function P.init(ctx)
        store = ctx.store
        fetchJson = ctx.fetchJson
        nameProvider = ctx.nickname or M.localNickname
        legacy = ctx.legacy
        onSave = ctx.save
        store.users = store.users or {}
        currentName = nil
        lastPoll = -math.huge
        touch()
    end

    local function ensureUser(name)
        local user = store.users[name]
        if type(user) == 'table' and type(user.profiles) == 'table' and #user.profiles > 0 then
            if type(user.active) ~= 'number' or not user.profiles[user.active] then user.active = 1 end
            return user, false
        end
        user = {active = 1, profiles = spec.defaultProfiles(newProfile)}
        store.users[name] = user
        -- The very first user seeded inherits the pre-profile config.
        if not store.migrated and legacy then
            store.migrated = true
            local old = legacy()
            if old and spec.migrate then
                spec.migrate(user, old)
                for _, p in ipairs(user.profiles) do p.count = countSet(p[field]) end
            end
        end
        save()
        return user, true
    end

    local function resolveName()
        local nick = nameProvider and nameProvider()
        if type(nick) == 'string' and nick ~= '' then return nick end
        if type(store.lastUser) == 'string' and store.lastUser ~= '' then return store.lastUser end
        return DEFAULT_USER
    end

    --- Re-read the local nickname (throttled unless forced). On a change,
    --- seeds the user and auto-fetches its active profile.
    function P.poll(force)
        if not store then return currentName or DEFAULT_USER end
        local t = os.clock()
        if not force and currentName and t - lastPoll < POLL_INTERVAL then return currentName end
        lastPoll = t
        local name = resolveName()
        if name ~= currentName then
            currentName = name
            ensureUser(name)
            if name ~= DEFAULT_USER and store.lastUser ~= name then
                store.lastUser = name
                save()
            end
            touch()
            P.autoFetch(name)
        end
        return currentName
    end

    function P.currentUser() return P.poll(false) end

    function P.user(name)
        return (ensureUser(name or P.currentUser()))
    end

    --- Stored usernames, current one first, the rest alphabetical.
    function P.userNames()
        local current = P.currentUser()
        local list = {}
        for name in pairs(store.users) do
            if name ~= current then list[#list + 1] = name end
        end
        table.sort(list, function(a, b) return a:lower() < b:lower() end)
        table.insert(list, 1, current)
        return list
    end

    function P.removeUser(name)
        if name == P.currentUser() or not store.users[name] then return false end
        store.users[name] = nil
        touch(); save()
        return true
    end

    --- Replace `target`'s profiles with a deep copy of `source`'s.
    function P.copyUser(source, target)
        local from = store.users[source]
        if not from or source == target then return false end
        local user = P.user(target)
        user.profiles = {}
        for i, p in ipairs(from.profiles) do
            local c = newProfile(p.name, p.source, p.url)
            c.autoFetch = p.autoFetch
            for key in pairs(p[field] or {}) do c[field][key] = true end
            c.count, c.fetchedAt, c.listVersion = p.count or 0, p.fetchedAt or 0, p.listVersion or 0
            user.profiles[i] = c
        end
        user.active = math.min(from.active or 1, #user.profiles)
        touch(); save()
        return true
    end

    function P.activeProfile(name)
        local user = P.user(name)
        return user.profiles[user.active], user.active
    end

    function P.setActive(index, name)
        local user = P.user(name)
        if not user.profiles[index] or user.active == index then return end
        user.active = index
        touch(); save()
        local p = user.profiles[index]
        if p.source == 'url' and p.autoFetch then P.fetch(p) end
    end

    --- The vest predicate: is this key in the current user's active profile?
    function P.has(key)
        if not store or key == nil then return false end
        local p = P.activeProfile()
        return p ~= nil and p[field][key] == true
    end

    function P.addProfile(name, userName)
        local user = P.user(userName)
        local p = newProfile(name ~= '' and name or ('Profile ' .. (#user.profiles + 1)), 'manual')
        user.profiles[#user.profiles + 1] = p
        user.active = #user.profiles
        touch(); save()
        return p, user.active
    end

    --- At least one profile always remains.
    function P.removeProfile(index, userName)
        local user = P.user(userName)
        if #user.profiles <= 1 or not user.profiles[index] then return false end
        table.remove(user.profiles, index)
        if user.active > index or user.active > #user.profiles then
            user.active = math.max(1, user.active - 1)
        end
        touch(); save()
        return true
    end

    local function trim(s) return (tostring(s or ''):gsub('^%s+', ''):gsub('%s+$', '')) end

    function P.renameProfile(p, name)
        name = trim(name)
        if name == '' or p.name == name then return end
        p.name = name
        save()
    end

    function P.setSource(p, source)
        if (source ~= 'url' and source ~= 'manual') or p.source == source then return end
        p.source = source
        touch(); save()
    end

    function P.setUrl(p, url)
        url = trim(url)
        if p.url == url then return end
        p.url = url
        p.fetchedAt, p.listVersion = 0, 0
        save()
    end

    function P.setAutoFetch(p, enabled)
        if p.autoFetch == enabled then return end
        p.autoFetch = enabled
        save()
    end

    function P.setItems(p, set)
        p[field] = set
        p.count = countSet(set)
        touch(); save()
    end

    --- Manual profiles only. Returns true when the list changed.
    function P.toggle(p, key)
        if p.source ~= 'manual' then return false end
        key = spec.normalize(key)
        if not key then return false end
        local set = p[field]
        if set[key] then
            set[key] = nil
            p.count = math.max(0, (p.count or 1) - 1)
        else
            set[key] = true
            p.count = (p.count or 0) + 1
        end
        touch(); save()
        return true
    end

    --- Add without toggling off (the name editor's Add box). Manual only.
    function P.add(p, key)
        if p.source ~= 'manual' then return false end
        key = spec.normalize(key)
        if not key or p[field][key] then return false end
        p[field][key] = true
        p.count = (p.count or 0) + 1
        touch(); save()
        return true
    end

    function P.remove(p, key)
        if p.source ~= 'manual' or not p[field][key] then return false end
        p[field][key] = nil
        p.count = math.max(0, (p.count or 1) - 1)
        touch(); save()
        return true
    end

    function P.isFetching(p) return pending[p] ~= nil end
    function P.lastError(p) return lastError[p] end

    --- Fetch a url profile. cb(ok, countOrMessage). The result lands in the same
    --- profile table even if it moved; a reply for an edited URL is dropped.
    function P.fetch(p, cb)
        if not p or p.url == '' or not fetchJson then
            if cb then cb(false, 'No URL set') end
            return false
        end
        if pending[p] then return false end
        pending[p] = true
        lastError[p] = nil
        local url = p.url
        fetchJson(url, function(data)
            pending[p] = nil
            if p.url ~= url then return end
            local set, count, meta = spec.parseResponse(data)
            if not set then
                lastError[p] = data == nil and 'Request failed' or 'Not a valid list'
                if cb then cb(false, lastError[p]) end
                return
            end
            p[field], p.count = set, count
            p.fetchedAt = os.time()
            p.listVersion = (meta and meta.version) or 0
            touch(); save()
            if cb then cb(true, count) end
        end)
        return true
    end

    --- Startup / user-change fetch: the active profile only, when it asks.
    function P.autoFetch(name)
        if not store then return end
        local p = P.activeProfile(name)
        if p and p.source == 'url' and p.autoFetch then P.fetch(p) end
    end

    return P
end

return M
