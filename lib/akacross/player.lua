--[[
    akacross.player - the local player's live state, read from the game:
    reads that need a hardcoded address, a pointer walk or a magic constant.
    One-line wrappers live in akacross.functions (getZoneName,
    getVehicleName, findPlayer, ...). Every address is named and sourced;
    every pointer read is guarded and returns zero rather than faulting.
]]

local M = { _VERSION = '0.4.0' }

-- SA-MP's player pool is [0, 1004). Validate before calling a native: -1 is
-- truthy, and indexing the pool with it can fault.
M.MAX_PLAYERS = 1004

function M.isValidId(id)
    return type(id) == 'number' and id >= 0 and id < M.MAX_PLAYERS
        and sampIsPlayerConnected(id)
end

function M.resolveId(nickname)
    local id = sampGetPlayerIdByNickname(nickname)
    if type(id) == 'number' and id >= 0 and id < M.MAX_PLAYERS then return id end
    return nil
end

function M.color(id, default)
    if M.isValidId(id) then return sampGetPlayerColor(id) end
    return default or 0xFFFFFFFF
end

local game = require('akacross.platform').game   -- ReSAMP's functions, nil on 32-bit
local okMem, mem = pcall(require, 'memory')
if not okMem then mem = nil end

-- ---------------------------------------------------------------------------
-- Addresses
-- ---------------------------------------------------------------------------
--[[
    gta_sa.exe 1.0 US.

      SPRINT_ENERGY   CPlayerInfo::m_nSprintEnergy, a float 0..31.47
      BREATH          CPlayerInfo::m_fBreath, 0..39.97
      WANTED_LEVEL    CWanted::m_nWantedLevel, one byte
      PED_WEAPON_SLOT CPed::m_aWeapons; a slot is 0x1C wide, ammo in clip at +0x8
      TIMESTEP        CTimer::ms_fTimeStep, a float: 1.0 at 50 fps
      GET_BONE        CPed::GetBonePosition(RwV3d*, uint bone, bool), thiscall
]]
M.ADDR = {
    SPRINT_ENERGY = 0xB7CDB4,
    BREATH        = 0xB7CDE0,
    WANTED_LEVEL  = 0x58DB60,
    TIMESTEP      = 0xB7CB5C,
    GET_BONE      = 0x5E4280,
}

-- The full-scale values of the two floats above.
local SPRINT_FULL = 31.47000244
local BREATH_FULL = 39.97000244

-- CPed weapon array geometry.
local PED_WEAPONS_OFFSET = 0x5A0
local WEAPON_SLOT_SIZE   = 0x1C
local WEAPON_AMMO_CLIP   = 0x8

-- ---------------------------------------------------------------------------
-- Meters
-- ---------------------------------------------------------------------------
--- Sprint energy as 0..100, floored (never 100 while short of full).
function M.sprintLevel()
    if not mem then return 0 end
    local ok, v = pcall(mem.getfloat, M.ADDR.SPRINT_ENERGY)
    if not ok or type(v) ~= 'number' then return 0 end
    return math.floor(v / SPRINT_FULL)
end

--- Remaining breath as 0..100.
function M.waterLevel()
    if not mem then return 0 end
    local ok, v = pcall(mem.getfloat, M.ADDR.BREATH)
    if not ok or type(v) ~= 'number' then return 0 end
    return math.floor(v / BREATH_FULL)
end

--- The star count, 0..6.
function M.wantedLevel()
    if game then
        local okLevel, found, level = pcall(storeWantedLevel, PLAYER_HANDLE)
        return okLevel and found and tonumber(level) or 0
    end
    if not mem then return 0 end
    local ok, v = pcall(mem.getuint8, M.ADDR.WANTED_LEVEL)
    return (ok and type(v) == 'number') and v or 0
end

-- Ammo in the CLIP (getAmmoInCharWeapon is the total): CPed ->
-- m_aWeapons[slot].ammoInClip. A null ped pointer reads as zero.
function M.ammoInClip(ped, weapon)
    if game then
        local okSlot, slot = pcall(getWeapontypeSlot, weapon)
        return okSlot and type(slot) == 'number' and game.getAmmoInClip(ped, slot) or 0
    end
    if not mem then return 0 end
    local okPtr, ptr = pcall(getCharPointer, ped)
    if not okPtr or not ptr or ptr == 0 then return 0 end
    local okSlot, slot = pcall(getWeapontypeSlot, weapon)
    if not okSlot or type(slot) ~= 'number' then return 0 end
    local ok, v = pcall(mem.getint32,
        ptr + PED_WEAPONS_OFFSET + slot * WEAPON_SLOT_SIZE + WEAPON_AMMO_CLIP)
    return (ok and type(v) == 'number') and v or 0
end

--- This frame's timestep (1.0 at 50 fps): scale a per-frame amount by it to
--- move the same distance at any frame rate.
function M.timestep()
    if not mem then return 1 end
    local ok, v = pcall(mem.getfloat, M.ADDR.TIMESTEP)
    return (ok and type(v) == 'number' and v > 0) and v or 1
end

-- CPed::GetBonePosition through one reused buffer.
local okFfi, ffi = pcall(require, 'ffi')
local getBone, boneOut

--- bonePosition(ped, bone) -> x, y, z of a ped's bone (8 is the head), or nil.
function M.bonePosition(ped, bone)
    if game then return game.getBonePosition(ped, bone) end
    if not okFfi then return nil end
    if not getBone then
        getBone = ffi.cast('int (__thiscall*)(void*, float*, int, bool)', M.ADDR.GET_BONE)
        boneOut = ffi.new('float[3]')
    end
    local okPtr, ptr = pcall(getCharPointer, ped)
    if not okPtr or not ptr or ptr == 0 then return nil end
    getBone(ffi.cast('void*', ptr), boneOut, bone, true)
    return boneOut[0], boneOut[1], boneOut[2]
end

-- ---------------------------------------------------------------------------
-- Movement
-- ---------------------------------------------------------------------------
-- getCarSpeed is per-frame velocity. These factors match the server's own
-- speedometer, so the readouts agree.
M.KMH_FACTOR = 4.80
M.MPH_FACTOR = 2.98

function M.convertSpeed(speed, isMPH)
    return math.ceil(speed * (isMPH and M.MPH_FACTOR or M.KMH_FACTOR))
end

-- Sprint is a key state, sampled and held: the key is pressed in bursts, so a
-- release is ignored for `hold` seconds (no strobing bar). Per Lua state.
local sprint = {active = false, last = -math.huge, hold = 0.8}

--- Call once per tick with the result of the game's sprint-key test.
function M.feedSprint(pressed, now)
    now = now or os.clock()
    if pressed then
        sprint.active = true
        sprint.last = now
    elseif (now - sprint.last) > sprint.hold then
        sprint.active = false
    end
    return sprint.active
end

function M.isSprinting() return sprint.active end

--- How long a release is ignored before `isSprinting` flips back.
function M.setSprintHold(seconds) sprint.hold = tonumber(seconds) or 0.8 end

-- ---------------------------------------------------------------------------
-- AFK
-- ---------------------------------------------------------------------------
-- AFK after AFK_TIMER seconds with no movement key, fire, open chat box or
-- moving car. Activity counts at most every AFK_TIMEOUT seconds. Per Lua
-- state: every mod that ticks it flips on the same second.
M.AFK_TIMER   = 90.0
M.AFK_TIMEOUT = 5.0

-- game.keys player ids: left/right, forward/back, enter vehicle, sprint, fire,
-- crouch, look behind, walk, jump.
local AFK_KEYS = {0, 1, 15, 16, 17, 18, 19, 21, 14}

local afk = {on = false, last = 0, sent = 0, started = false, clock = os.clock}

local function afkActive(now)
    afk.on = false
    afk.last, afk.sent = now, now
end

--- Polls for activity; call it every tick (a frame or a few hundred ms). The
--- first call only starts the timer. Returns isAfk().
function M.afkTick()
    local now = afk.clock()
    if not afk.started then
        afk.started = true
        afkActive(now)
        return false
    end
    if now - afk.last >= M.AFK_TIMER then
        afk.last = now
        afk.on = true
        return true
    end
    if now - afk.sent <= M.AFK_TIMEOUT then return afk.on end

    if sampIsChatInputActive() then afkActive(now) return false end
    local ped = PLAYER_PED
    if isCharInAnyCar(ped) and getCarSpeed(storeCarCharIsInNoSave(ped)) > 1.0 then
        afkActive(now)
        return false
    end
    local h = PLAYER_HANDLE
    for i = 1, #AFK_KEYS do
        if isButtonPressed(h, AFK_KEYS[i]) then afkActive(now) return false end
    end
    return afk.on
end

function M.isAfk() return afk.on end

--- Counts as activity now, e.g. on WM_SETFOCUS: coming back is not idleness.
function M.markActive() afkActive(afk.clock()) end

--- Test seam: a fresh timer on `clockFn` (default os.clock).
function M.resetAfk(clockFn)
    afk.on, afk.last, afk.sent, afk.started = false, 0, 0, false
    afk.clock = clockFn or os.clock
end

-- ---------------------------------------------------------------------------
-- Facing
-- ---------------------------------------------------------------------------
-- The eight compass points in GTA heading order: the heading runs
-- COUNTER-CLOCKWISE, so 23-67 degrees is north-WEST. North has two entries
-- (the range wraps through 0). setCompass() takes a table of short names.
local COMPASS = {
    {min = 0,   max = 22,  name = 'North'},
    {min = 23,  max = 67,  name = 'Northwest'},
    {min = 68,  max = 112, name = 'West'},
    {min = 113, max = 157, name = 'Southwest'},
    {min = 158, max = 202, name = 'South'},
    {min = 203, max = 247, name = 'Southeast'},
    {min = 248, max = 292, name = 'East'},
    {min = 293, max = 329, name = 'Northeast'},
    {min = 330, max = 360, name = 'North'},
}

M.COMPASS = COMPASS

--- Swap the point set - for short names, or a localised one.
function M.setCompass(points)
    COMPASS = points or M.COMPASS
end

--- A heading in degrees to a compass point, or nil if it is out of range.
function M.direction(angle)
    local a = math.floor(angle or 0)
    for i = 1, #COMPASS do
        local dir = COMPASS[i]
        if a >= dir.min and a <= dir.max then return dir.name end
    end
    return nil
end

--- Where the CAMERA looks, not the ped (a readout while free-looking).
function M.cameraHeading()
    local okC, cx, cy = pcall(getActiveCameraCoordinates)
    local okT, tx, ty = pcall(getActiveCameraPointAt)
    if not (okC and okT and cx and tx) then return 0 end
    local ok, h = pcall(getHeadingFromVector2d, tx - cx, ty - cy)
    return (ok and h) or 0
end

-- ---------------------------------------------------------------------------
-- Location
-- ---------------------------------------------------------------------------
-- Custom zones a mod registers (a server's districts, turf), per server.
-- box = {x1, y1, z1, x2, y2, z2}
local customZones = {}

function M.setCustomZones(zones) customZones = zones or {} end

function M.customZoneName(x, y, z)
    for name, box in pairs(customZones) do
        if x >= box[1] and x <= box[4]
           and y >= box[2] and y <= box[5]
           and z >= box[3] and z <= box[6] then
            return name
        end
    end
    return nil
end

-- zoneOf(handle) -> zone, subZone. 'Interior' wins inside a building (world
-- coordinates there resolve to nonsense).
function M.zoneOf(handle)
    local ok, x, y, z = pcall(getCharCoordinates, handle)
    if not ok or not x then return nil, nil end

    local interior = 0
    local okI, i = pcall(getActiveInterior)
    if okI then interior = i or 0 end

    local zone
    if interior ~= 0 then
        zone = 'Interior'
    else
        zone = M.customZoneName(x, y, z)
        if not zone then
            local okZ, name = pcall(getZoneName, x, y, z)
            zone = okZ and name or nil
        end
    end

    local okS, sub = pcall(getSubZoneName, x, y, z)
    return zone, (okS and sub or nil)
end

return M
