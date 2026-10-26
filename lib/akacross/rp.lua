--[[
    akacross.rp - the roleplay facts several mods need: mute, name/id, org
    kind and name, the RP mode that follows, lawyer/LEO status, and which
    server profile is live.

    Every Lua state sees every server message, so each mod derives the facts
    itself from onServerMessage - nothing is transported between scripts.
    Only the asking is coordinated: one state (via akacross.claims) sends
    /stats; every state parses the reply. Server patterns are data in
    profiles (docs/SPLIT_RP.md).

        local rp = require('akacross.rp')

        rp.setup{script = 'leo', profile = rp.profiles.hrp}

        function sampev.onServerMessage(color, text)
            rp.feed(color, text)      -- never suppresses; that is yours
            ...
        end

        if not rp.muted() then sampSendChat('/wanted') end
        local me = rp.identity()
        if me.lawyer then ... end

        -- one state does the asking, everyone parses the reply
        if rp.needsStats() and rp.ownsStats() then
            sampSendChat(rp.statsCommand())
            rp.statsRequested()
        end
]]

local rp = {}
rp._VERSION = '0.3.1'
-- The default `log`: the script's logger (akacross.log), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('rp').line or print
end

local CLAIM = 'rp.stats'

-- ---------------------------------------------------------------- profiles
rp.profiles = {}

rp.profiles.hrp = {
    id = 'hrp',
    name = 'Horizon Roleplay',
    -- Plain substring of sampGetCurrentServerName() (names carry punctuation
    -- and colour tags).
    match = 'Horizon',
    statsCommand = '/stats',
    muted = {
        pattern = '^You have been muted automatically for spamming%. Please wait 10 seconds and try again%.$',
        -- The server says 10; a command sent at t+10 still gets eaten.
        seconds = 13,
    },
    welcome = {pattern = '^Welcome to Horizon Roleplay, (.-)%.$'},
    -- The org/rank stats line: (Faction: X) - (Rank: Y) - (Division) - (Job: ...) - (Job 2: ...)
    orgLine = {
        pattern = '^%((.-)%)%s*-%s*%(Rank%:%s*(.-)%)%s*-%s*%((.-)%)%s*-%s*%(Job%:%s*(.-)%)%s*-%s*%(Job%s*2:%s*(.-)%)?$',
        factionNone = '^Faction%:%s*None$',
        faction = '^Faction%:%s*(.-)$',
        family = '^Family%:%s*(.-)$',
        lawyerJob = '^Lawyer %[lvl%: (.-)%]$',
    },
    --[[
        The rest of the /stats reply (the org line is orgLine), so the asking
        script can hide its reply through the chat gate. Captured 2026-10-03:
            ___..._ (99 underscores, opening and closing the reply)
            Name - (Level: 5) - (Playing hours: 385) - (Gender: ...) ...
            (Total wealth: $...) - (Cash: $...) - (Bank balance: $...) ...
            (Respect points: 380/24 [$15,000]) - (Upgrades: 0) - ...
            (Crimes: 71) - (Arrests: 7) - (Wanted Level: 0) - ...
            (Rope: 3) - (Cigars: 0) - (Sprunk: 10) - ...
    ]]
    statsLines = {
        '^____________________+$',
        ' %- %(Level: .-%) %- %(Playing hours: ',
        '^%(Total wealth: ',
        '^%(Respect points: ',
        '^%(Crimes: ',
        '^%(Rope: ',
    },
}

--[[
    Unity Roleplay: recognised, nothing else yet. It runs NGG's script, which
    no other profile here does, so no pattern is borrowed (a borrowed pattern
    that matches derives a wrong identity). Groups to fill from captures:

      muted         the auto-mute line, and how long to wait it out
      welcome       the login line that names the character (also what tells
                    akacross.login a session started)
      orgLine       the /stats line with the faction or family and the rank
      statsLines    the rest of the /stats reply, so the asking script can
                    hide its own request
      statsCommand  only with orgLine: nil means akacross.login sends nothing
]]
rp.profiles.urp = {
    id = 'urp',
    name = 'Unity Roleplay',
    -- "Unity Roleplay [ENG]", or "... [Restarting for Maintenance]";
    -- hitinformer.servers matches the same text.
    match = 'Unity Roleplay',
}

-- Lawless: detection only. Its formats were never captured, and a guessed
-- welcome that never matches would stop /stats ever being asked. feed() reads
-- each group behind an `if`, so a profile without patterns derives nothing.
rp.profiles.lrp = {
    id = 'lrp',
    name = 'Lawless Roleplay',
    match = 'Lawless',
    statsCommand = '/stats',
    -- The SA-MP boilerplate mute line Lawless always ran with (an unmatched
    -- pattern costs nothing). welcome and orgLine are server-specific.
    muted = rp.profiles.hrp.muted,
}

-- Detection order, most specific first (a list: hash order is unstable).
-- Appending a profile here makes it detectable; rp.profiles.x alone only
-- selectable.
rp.profileOrder = {rp.profiles.hrp, rp.profiles.urp, rp.profiles.lrp}

-- ------------------------------------------------------------------- state
local state = {
    script = nil,
    profile = rp.profiles.hrp,
    log = DEFAULT_LOG,
    clock = os.clock,
    claims = nil,          -- akacross.claims, when available
    mutedUntil = 0,
    wantStats = false,     -- a welcome was seen and no identity has followed
    statsSentAt = nil,
    identity = {
        name = nil, id = nil,
        mode = 'Civilian',   -- Civilian | Faction | Family, derived from the org line
        org = nil,           -- faction or family name
        orgKind = nil,       -- 'faction' | 'family' | nil
        rank = nil,
        lawyer = false,
        at = nil,            -- clock stamp of the last identity update
    },
    listeners = {},
    profileListeners = {},
    -- false until something DECIDED the profile (detect() matched, or setup
    -- named one); the default is a fallback, and onProfile tells them apart.
    profileKnown = false,
    attachReported = false,
}

--[[
    setup(opts)
        opts.script    this script's name, for claims. Without it the state
                       always owns the request (a mod alone must still ask).
        opts.profile   server profile (defaults to hrp)
        opts.claims    an akacross.claims instance; soft-required when omitted
        opts.log, opts.clock (injectable for tests)
]]
function rp.setup(opts)
    opts = opts or {}
    state.script = opts.script or state.script
    if opts.profile then
        -- An explicit profile is a decision and outranks detection.
        state.profile = opts.profile
        state.profileKnown = true
    end
    state.log = opts.log or state.log
    state.clock = opts.clock or state.clock

    if opts.claims ~= nil then
        state.claims = opts.claims or nil
    elseif state.script then
        local ok, claims = pcall(require, 'akacross.claims')
        if ok and claims then
            state.claims = claims
            pcall(claims.setup, {script = state.script})
        end
    end
    -- Injected claims need the same registration as soft-required ones, or the
    -- state never owns stats.
    if state.claims and type(state.claims.claim) == 'function' then
        pcall(state.claims.claim, CLAIM)
    end
    return rp
end

function rp.profile() return state.profile end
--- The command that asks for /stats, or nil on a profile that cannot read the
--- reply yet (urp) - akacross.login sends nothing then.
function rp.statsCommand() return state.profile.statsCommand end
function rp.profileId() return state.profile.id end

--- True once the profile was decided rather than defaulted to.
function rp.detected() return state.profileKnown end
--- The server name attach() last read (colour tags stripped), or nil before
--- the connection completes - also when no profile matched it.
function rp.serverName() return state.serverName end

-- --------------------------------------------------------------- detection
-- Which server: one shared answer. Without it a mod runs Horizon's patterns
-- everywhere, never sees a welcome, never sends /stats, and identity().lawyer
-- stays false (holding shut every gate built on it).

--- Notify the profile listeners. Declared above setProfile, being a local.
local function fireProfile()
    for _, fn in ipairs(state.profileListeners) do
        local okFire, err = pcall(fn, state.profile)
        if not okFire then
            state.log(('akacross.rp: profile listener failed: %s'):format(tostring(err)))
        end
    end
end

-- detect(serverName) -> profile | nil. Pure. nil on no match, so the caller can
-- leave the current profile alone.
function rp.detect(serverName)
    if type(serverName) ~= 'string' or serverName == '' then return nil end
    for _, profile in ipairs(rp.profileOrder) do
        if profile.match and serverName:find(profile.match, 1, true) then
            return profile
        end
    end
    return nil
end

-- Set the live profile and notify; returns the profile in force. Also fires
-- when the default (hrp) is first detected: the table does not change, but
-- defaulted -> known is a transition a listener must see. Once (`wasKnown`).
function rp.setProfile(profile)
    if not profile then return state.profile end
    local wasKnown = state.profileKnown
    local changed = profile ~= state.profile
    state.profile = profile
    state.profileKnown = true
    if changed or not wasKnown then fireProfile() end
    return profile
end

--[[
    attach(opts) -> profile | nil
    One attempt to read the server name and pick a profile; nil while the
    name is not available yet (sampGetCurrentServerName() is empty until the
    connection completes), so the caller retries:

        if not rpM.detected() then rpM.attach() end   -- in the main loop

    opts.serverName, opts.gamestate are injectable for the tests.
]]
function rp.attach(opts)
    opts = opts or {}

    local gamestate = opts.gamestate
    if gamestate == nil then gamestate = _G.sampGetGamestate end
    if type(gamestate) == 'function' then
        local okState, value = pcall(gamestate)
        -- 3 is CONNECTED. Anything else and the name is not readable yet.
        if not okState or value ~= 3 then return nil end
    end

    local getName = opts.serverName or _G.sampGetCurrentServerName
    if type(getName) ~= 'function' then return nil end
    local okName, name = pcall(getName)
    if not okName or type(name) ~= 'string' or name == '' then return nil end
    -- Kept even when no profile matches (hitinformer.servers reads it).
    state.serverName = name:gsub('{%x%x%x%x%x%x}', '')

    local profile = rp.detect(name)
    if not profile then
        -- Once, not every retry.
        if not state.attachReported then
            state.attachReported = true
            state.log(('akacross.rp: unknown server %q - staying on the %s profile')
                :format(name, state.profile.name))
        end
        return nil
    end
    return rp.setProfile(profile)
end

-- tick(): the main loop's retry of attach(), once a second until a profile is
-- known. -> the profile the call attached, or nil.
local ATTACH_RETRY = 1.0
function rp.tick()
    if state.profileKnown then return nil end
    local now = os.clock()
    if state.lastAttach and now - state.lastAttach < ATTACH_RETRY then return nil end
    state.lastAttach = now
    local profile = rp.attach()
    if profile then state.log(('akacross.rp: server %s (%s)'):format(profile.name, profile.id)) end
    return profile
end

-- onProfile(fn): fn(profile) whenever the live profile changes; at once if it
-- is already known. Quiet while it is merely the default.
function rp.onProfile(fn)
    state.profileListeners[#state.profileListeners + 1] = fn
    if state.profileKnown then
        local okFire, err = pcall(fn, state.profile)
        if not okFire then
            state.log(('akacross.rp: profile listener failed: %s'):format(tostring(err)))
        end
    end
    return rp
end

-- ------------------------------------------------------------------- mute
function rp.muted()
    return state.clock() < state.mutedUntil
end

function rp.muteRemaining()
    local left = state.mutedUntil - state.clock()
    return left > 0 and left or 0
end

-- For a mod that learns it is muted some other way (a command rejected, a
-- server line this profile does not know about).
function rp.setMuted(seconds)
    seconds = seconds or (state.profile.muted and state.profile.muted.seconds) or 13
    state.mutedUntil = state.clock() + seconds
end

-- --------------------------------------------------------------- identity
--- A copy, so a caller cannot mutate the derived facts under everyone else.
function rp.identity()
    local id = state.identity
    return {
        name = id.name, id = id.id, mode = id.mode, org = id.org,
        orgKind = id.orgKind, rank = id.rank, lawyer = id.lawyer, at = id.at,
    }
end

--- Called whenever the org line has been parsed. Receives the identity copy.
function rp.onIdentity(fn)
    state.listeners[#state.listeners + 1] = fn
    return rp
end

--- The player id is a game fact: set live, never carried stale.
function rp.setPlayerId(id) state.identity.id = id end

local function fire()
    local snapshot = rp.identity()
    for _, fn in ipairs(state.listeners) do
        local ok, err = pcall(fn, snapshot)
        if not ok then
            state.log(('akacross.rp: identity listener failed: %s'):format(tostring(err)))
        end
    end
end

-- ------------------------------------------------------- stats request
--- True once a welcome has been seen and no org line has arrived since.
function rp.needsStats() return state.wantStats end

-- resume(nickname): this script loaded after the welcome line (a reload
-- mid-session). The name comes from the game (Name_Surname); org, mode and
-- lawyer from the next /stats, so it is wanted again.
function rp.resume(nickname)
    if type(nickname) == 'string' and nickname ~= '' then
        state.identity.name = (nickname:gsub('_', ' '))
    end
    state.wantStats = true
end

--- Is this one of the lines of a /stats reply? False on a profile that has
--- not captured them (only the org line is known there), so nothing is hidden.
function rp.isStatsLine(text)
    local p = state.profile
    if type(text) ~= 'string' or not p.statsLines then return false end
    for _, pattern in ipairs(p.statsLines) do
        if text:find(pattern) then return true end
    end
    return p.orgLine ~= nil and text:match(p.orgLine.pattern) ~= nil
end

-- ownsStats() -> bool: exactly one live script sends the command (claims'
-- resolution; an unreadable registry means owned, so a mod alone still asks).
function rp.ownsStats()
    if not state.claims then return true end
    local ok, owns = pcall(state.claims.owns, CLAIM)
    if not ok then return true end
    return owns and true or false
end

--- Record that the command went out, so needsStats() stops asking.
function rp.statsRequested()
    state.wantStats = false
    state.statsSentAt = state.clock()
end

-- ------------------------------------------------------------------ feed
--[[
    feed(color, text) -> matched key or nil
    From your own onServerMessage. Matching is by text pattern (colours
    differ between servers). Never suppresses: hiding a line is the mod's
    decision.
]]
local function feedUnsafe(color, text)
    local p = state.profile

    if p.muted and text:match(p.muted.pattern) then
        rp.setMuted(p.muted.seconds)
        return 'muted'
    end

    if p.welcome then
        local name = text:match(p.welcome.pattern)
        if name then
            -- A script loaded earlier may recolour the name; storage is keyed
            -- by the plain one.
            state.identity.name = name:gsub('{%x%x%x%x%x%x}', '')
            state.wantStats = true
            return 'welcome'
        end
    end

    local org = p.orgLine
    if org then
        local orgField, rank, _division, job, job2 = text:match(org.pattern)
        if orgField then
            local id = state.identity
            id.rank = rank

            local lawyerLevel = (job and job:match(org.lawyerJob))
                or (job2 and job2:match(org.lawyerJob))
            id.lawyer = lawyerLevel ~= nil

            local orgName = orgField:gsub('Faction: ', ''):gsub('Family: ', '')
            if orgField:match(org.factionNone) then
                id.mode, id.org, id.orgKind = 'Civilian', nil, nil
            elseif orgField:match(org.faction) then
                id.mode, id.org, id.orgKind = 'Faction', orgName, 'faction'
                -- Every faction member counts as LEO for the wanted list.
                id.lawyer = true
            elseif orgField:match(org.family) then
                id.mode, id.org, id.orgKind = 'Family', orgName, 'family'
            else
                state.log(('akacross.rp: unrecognised org field %q'):format(tostring(orgField)))
            end

            id.at = state.clock()
            state.wantStats = false
            fire()
            return 'org'
        end
    end

    return nil
end

-- A malformed profile pattern raises from string.match, and feed() runs on
-- every chat line: contained here, each distinct failure reported once.
local reported = {}

function rp.feed(color, text)
    if type(text) ~= 'string' then return nil end
    local ok, result = pcall(feedUnsafe, color, text)
    if ok then return result end
    if not reported[tostring(result)] then
        reported[tostring(result)] = true
        state.log(('akacross.rp: feed failed (reported once): %s'):format(tostring(result)))
    end
    return nil
end

--- Test seam: drop every derived fact and listener.
function rp.reset()
    reported = {}
    state.mutedUntil = 0
    state.wantStats = false
    state.statsSentAt = nil
    state.identity = {mode = 'Civilian', lawyer = false}
    state.listeners = {}
    state.profileListeners = {}
    state.profileKnown = false
    state.attachReported = false
    state.lastAttach = nil
    state.serverName = nil
    -- The profile is a derived fact too: reset to the default, so a test does
    -- not inherit the previous test's server.
    state.profile = rp.profiles.hrp
    return rp
end

return rp
