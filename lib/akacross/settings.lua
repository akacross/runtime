--[[
    akacross.settings - the rest of gta_sa.set: the 64 bytes CMenuManager
    writes after the bindings (akacross.controls owns the first 2836): the
    Audio, Display, Advanced Display and gamepad screens.

    CMenuManager::SaveSettings (0x57C660) writes the tail as a flat run - no
    ids, padding or lengths - so the layout IS the write order, taken from
    its disassembly (each field a `lea` off FrontEndMenuManager 0xBA6748, or
    an absolute address, before its CFileMgr::Write):

        lea eax,[edi+0x4f]  push 1   ->  m_nSfxVolume, one byte
        lea edx,[edi+0x3c]  push 4   ->  m_PrefsBrightness, four
        push 0xba6745       push 1   ->  bInvertMouseY, not a member at all

    Three marker bytes - 'T' (0x54), GS (0x1D), '_' (0x5F) - are checked by
    LoadSettings (0x57C8F0), which discards the WHOLE file (bindings
    included) if one is misplaced. A real gta_sa.set decodes with all three
    on their offsets and the last byte on the file's end.

        applies = 'live'     the game re-reads the field every frame or at
                             every point of use, or this module performs the
                             same apply the options menu performs - the mirror
                             write, or the setter, named in APPLY below
        applies = 'restart'  consumed once at startup by code this module
                             cannot re-run: written to the file, in effect
                             next launch

    Each field's evidence is beside it. SaveSettings is never called: it would
    rewrite the bindings from memory over what akacross.controls staged.
]]

local ffi = require 'ffi'
assert(not require('akacross.platform').x64, 'akacross.settings is for the 32-bit game')

local M = { _VERSION = '0.3.1' }

-- CMenuManager, 0xBA6748. Every offset below came out of SaveSettings.
local MENU = 0xBA6748

--[[
    The tail, in write order; offsets are derived from the sizes.

    kind   f32 i32 u32 i8 u8 bool marker
    live   absolute address, or nil when the field has no direct backing store
    applies 'live' or 'restart' (see the header)
]]
local FIELDS = {
    -- CCamera::m_fMouseAccelHorzntl: the Mouse Sensitivity slider (0x5735EA
    -- steps it, 0x5735F6/0x57361B clamp it to 0.005 * 0.0625 .. 0.005, i.e.
    -- 1/3200 .. 1/200). akacross.pad only reads it. The vertical 0xB6EC18 is
    -- not in the file (fixed at 0.0015, 0x5BC7B4).
    {name = 'mouseSensitivity', kind = 'f32',  live = 0xB6EC1C, applies = 'live',
     label = 'Mouse sensitivity', min = 0.0003125, max = 0.005},
    {name = 'invertMouseY',     kind = 'bool', live = 0xBA6745, applies = 'live',
     label = 'Invert mouse Y'},
    {name = 'mouseSteering',    kind = 'bool', live = 0xC1CC02, applies = 'live',
     label = 'Mouse steering'},
    {name = 'mouseFlying',      kind = 'bool', live = 0xC1CC03, applies = 'live',
     label = 'Mouse flying'},

    {name = 'sfxVolume',        kind = 'i8',   live = MENU + 0x4F, applies = 'live',
     label = 'SFX volume', min = 0, max = 64},
    {name = 'radioVolume',      kind = 'i8',   live = MENU + 0x50, applies = 'live',
     label = 'Radio volume', min = 0, max = 64},
    -- The three radio flags are applied with the volumes (0x53C79D..0x53C7F6,
    -- LoadSettings 0x57CC19..0x57CC5D); APPLY makes the same calls.
    {name = 'radioStation',     kind = 'i8',   live = MENU + 0x52, applies = 'live',
     label = 'Radio station',
     note = 'Takes hold the next time the radio starts, not mid-track.'},
    {name = 'radioAutoSelect',  kind = 'bool', live = MENU + 0x4D, applies = 'live',
     label = 'Radio auto-tune',
     note = 'Read the next time the game picks a station for you.'},
    {name = 'radioEq',          kind = 'bool', live = MENU + 0x51, applies = 'live',
     label = 'Radio EQ'},

    -- Read every frame: CTimeCycle::CalcColoursForPoint (0x5603D0, via
    -- CTimeCycle::Update from CGame::Process) scales the ambient by it at
    -- 0x561468 - below 256 by b/256 * 0.8 + 0.2, from 256 adding
    -- max(r,g,b) * ((b-256)/128). The gamma half is in APPLY
    -- (M.gammaAvailable).
    {name = 'brightness',       kind = 'i32',  live = MENU + 0x3C, applies = 'live',
     label = 'Brightness', min = 0, max = 512,
     note = function()
         if M.gammaAvailable() then return nil end
         return 'Scene lighting only: this display reported no gamma support,'
             .. " so the game switched its own gamma pass off at startup."
     end},
    {name = 'mipMapping',       kind = 'bool', live = MENU + 0xC4, applies = 'live',
     label = 'Mip mapping',
     note = 'New textures only. What is already streamed keeps its mips.'},
    -- Read once, at 0x4D9B71, by the startup user-track scan: needs a restart.
    {name = 'tracksAutoScan',   kind = 'bool', live = MENU + 0xC5, applies = 'restart',
     label = 'Scan user tracks'},
    -- Consumed at 0x746349 (multisampling, 0x7F84F0) while the D3D9 device is
    -- created; a change needs a device reset, so a restart.
    {name = 'antialiasing',     kind = 'i32',  live = MENU + 0xC8, applies = 'restart',
     label = 'Antialiasing', min = 1, max = 4},
    -- Not a CMenuManager member: SaveSettings calls the getter 0x49EA50 on the
    -- object at 0xA9AE00 (`mov eax,[ecx+0x54]`), and effects read it through
    -- that getter on every spawn (0x4A964D, 0x4AA475, 0x5D9A4E, ...).
    {name = 'fxQuality',        kind = 'i32',  live = 0xA9AE54,    applies = 'live',
     label = 'Visual FX quality', min = 0, max = 3},

    {name = '_markerT',         kind = 'marker', value = 84},

    -- The menu's bounds: 0x5735A6 clamps above 1.8, 0x5735B6 below 0.925. The
    -- renderer reads the global 0x8CD800 (0x5099B0, 0x52C9F7), which the slider
    -- mirrors at 0x5735BD and LoadSettings at 0x57CBE0: APPLY mirrors too.
    {name = 'drawDistance',     kind = 'f32',  live = MENU + 0x40, applies = 'live',
     label = 'Draw distance', min = 0.925, max = 1.8},
    {name = 'showSubtitles',    kind = 'bool', live = MENU + 0x44, applies = 'live',
     label = 'Subtitles'},
    {name = 'widescreen',       kind = 'bool', live = MENU + 0x4B, applies = 'live',
     label = 'Widescreen'},
    {name = 'frameLimiter',     kind = 'bool', live = MENU + 0x4C, applies = 'live',
     label = 'Frame limiter'},
    {name = 'videoMode',        kind = 'i32',  live = MENU + 0xD4, applies = 'restart',
     label = 'Video mode'},
    -- Read per frame by CControllerConfigManager (0x531853, 0x52FA90, 0x5303D0,
    -- ...). The camera reads the derived flag 0xB6EC2E, set by the front end
    -- to (method == 0) at 0x57CF6C/0x57CF87; APPLY keeps them in step.
    {name = 'controlMethod',    kind = 'i8',   live = MENU + 0xD0, applies = 'live',
     label = 'Control setup'},
    {name = 'language',         kind = 'u8',   live = MENU + 0x84, applies = 'restart',
     label = 'Language'},
    {name = 'hudOn',            kind = 'bool', live = MENU + 0x21, applies = 'live',
     label = 'HUD'},
    {name = 'radarMode',        kind = 'i32',  live = MENU + 0x24, applies = 'live',
     label = 'Radar mode', min = 0, max = 2},
    -- The user-track play mode, read when the next track is picked (0x4F325C,
    -- 0x4EAAA5): in force at the next track boundary.
    {name = 'radioMode',        kind = 'i8',   live = MENU + 0xB0, applies = 'live',
     label = 'Radio mode',
     note = 'Applies when the next user track is chosen.'},
    -- Read at 0x7052E3 when a photo is taken.
    {name = 'savePhotos',       kind = 'bool', live = MENU + 0xE8, applies = 'live',
     label = 'Save photos'},

    {name = '_markerGS',        kind = 'marker', value = 29},

    -- The six pad bools are read per frame in the stick block
    -- 0x746C0B..0x746D33 (untested here: no controller).
    {name = 'invertPadX1',      kind = 'bool', live = MENU + 0xB1, applies = 'live',
     label = 'Invert pad X1'},
    {name = 'invertPadY1',      kind = 'bool', live = MENU + 0xB2, applies = 'live',
     label = 'Invert pad Y1'},
    {name = 'invertPadX2',      kind = 'bool', live = MENU + 0xB3, applies = 'live',
     label = 'Invert pad X2'},
    {name = 'invertPadY2',      kind = 'bool', live = MENU + 0xB4, applies = 'live',
     label = 'Invert pad Y2'},
    {name = 'swapPadAxis1',     kind = 'bool', live = MENU + 0xB5, applies = 'live',
     label = 'Swap pad axis 1'},
    {name = 'swapPadAxis2',     kind = 'bool', live = MENU + 0xB6, applies = 'live',
     label = 'Swap pad axis 2'},
    -- Read only inside CMenuManager (0x575F98, the key beside the pause-menu
    -- map), re-read each time that screen draws.
    {name = 'mapLegend',        kind = 'bool', live = MENU + 0x4A, applies = 'live',
     label = 'Map legend',
     note = 'Shows on the pause-menu map, nowhere else.'},
    {name = 'userTrackIndex',   kind = 'u32',  live = MENU + 0xAC, applies = 'restart',
     label = 'User track index'},
    {name = 'rwSubSystem',      kind = 'i32',  live = nil,         applies = 'restart',
     label = 'Render subsystem'},

    {name = '_markerUnderscore', kind = 'marker', value = 95},
}

local SIZE = {f32 = 4, i32 = 4, u32 = 4, i8 = 1, u8 = 1, bool = 1, marker = 1}
local CTYPE = {f32 = 'float*', i32 = 'int32_t*', u32 = 'uint32_t*',
               i8 = 'int8_t*', u8 = 'uint8_t*', bool = 'uint8_t*'}

-- Derive every offset from the sizes, once.
local BY_NAME = {}
do
    local off = 0
    for _, f in ipairs(FIELDS) do
        f.size = SIZE[f.kind] or error('unknown kind ' .. tostring(f.kind))
        f.offset = off
        off = off + f.size
        BY_NAME[f.name] = f
    end
    M.TAIL_SIZE = off
end

M.FIELDS  = FIELDS
M.BY_NAME = BY_NAME

-- Where the tail starts: the version dword plus the four binding blocks.
M.TAIL_START = 4 + 4 * 59 * 12

--- The field descriptor for a name, or nil.
function M.field(name) return BY_NAME[name] end

--- Every editable field, markers excluded.
function M.editable()
    local out = {}
    for _, f in ipairs(FIELDS) do
        if f.kind ~= 'marker' then out[#out + 1] = f end
    end
    return out
end

-- ---------------------------------------------------------------- file side

local byte = string.byte

local function u32at(s, off)
    local a, b, c, d = byte(s, off + 1, off + 4)
    if not d then return nil end
    return a + b * 0x100 + c * 0x10000 + d * 0x1000000
end

local function le32(v)
    v = math.floor(v) % 0x100000000
    return string.char(v % 256, math.floor(v / 256) % 256,
                       math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256)
end

-- A float and its four bytes, through a union.
local fbuf = ffi.new('union { float f; uint32_t u; }')
local function f32FromBits(bits) fbuf.u = bits; return fbuf.f end
local function bitsFromF32(v)    fbuf.f = v;    return fbuf.u end

local function decode(kind, s, off)
    if kind == 'f32' then return f32FromBits(u32at(s, off)) end
    if kind == 'i32' then
        local v = u32at(s, off)
        return v >= 0x80000000 and v - 0x100000000 or v
    end
    if kind == 'u32' then return u32at(s, off) end
    local b = byte(s, off + 1)
    if kind == 'bool' then return b ~= 0 end
    if kind == 'i8' then return b >= 128 and b - 256 or b end
    return b
end

local function encode(kind, v)
    if kind == 'f32' then return le32(tonumber(bitsFromF32(v or 0))) end
    if kind == 'i32' or kind == 'u32' then return le32(tonumber(v) or 0) end
    if kind == 'bool' then return string.char(v and 1 or 0) end
    return string.char(math.floor(tonumber(v) or 0) % 256)
end

--- Parse the settings tail of a gta_sa.set. Fails on a misplaced marker: the
--- game would refuse that file too, bindings and all.
---@param path string
---@return table|nil values name -> value
---@return string|nil err
function M.readFile(path)
    local file, ferr = io.open(path, 'rb')
    if not file then return nil, ferr or ('cannot open ' .. path) end
    local data = file:read('*a')
    file:close()
    if not data then return nil, 'empty file' end

    local need = M.TAIL_START + M.TAIL_SIZE
    if #data < need then
        return nil, ('file is %d bytes, the settings tail needs %d'):format(#data, need)
    end

    local out = {}
    for _, f in ipairs(FIELDS) do
        local off = M.TAIL_START + f.offset
        if f.kind == 'marker' then
            local got = byte(data, off + 1)
            if got ~= f.value then
                return nil, ('%s: expected %d at 0x%X, found %d')
                    :format(f.name, f.value, off, got)
            end
        else
            out[f.name] = decode(f.kind, data, off)
        end
    end
    return out
end

--- Write values back into the tail of an existing gta_sa.set, in place: the
--- bindings are not touched and the markers are re-emitted from the field
--- table.
---@param path string
---@param values table name -> value; anything absent keeps its current value
---@return boolean ok
---@return string|nil err
function M.writeFile(path, values)
    local current, cerr = M.readFile(path)
    if not current then return false, cerr end

    local file = io.open(path, 'rb')
    if not file then return false, 'cannot reopen ' .. path end
    local data = file:read('*a')
    file:close()

    local parts = {}
    for _, f in ipairs(FIELDS) do
        if f.kind == 'marker' then
            parts[#parts + 1] = string.char(f.value)
        else
            local v = values[f.name]
            if v == nil then v = current[f.name] end
            parts[#parts + 1] = encode(f.kind, v)
        end
    end
    local blob = table.concat(parts)
    if #blob ~= M.TAIL_SIZE then
        return false, ('encoded %d bytes, expected %d'):format(#blob, M.TAIL_SIZE)
    end

    local rebuilt = data:sub(1, M.TAIL_START) .. blob
                    .. data:sub(M.TAIL_START + M.TAIL_SIZE + 1)
    if #rebuilt ~= #data then return false, 'rebuilt file changed length' end

    local out, oerr = io.open(path, 'wb')
    if not out then return false, oerr or ('cannot write ' .. path) end
    out:write(rebuilt)
    out:close()
    return true
end

-- ---------------------------------------------------------------- live side

local ptrCache = {}
local function pointer(f)
    if not f.live then return nil end
    local p = ptrCache[f.name]
    if not p then
        p = ffi.cast(CTYPE[f.kind], f.live)
        ptrCache[f.name] = p
    end
    return p
end

--[[
    APPLY - what the options screen does after writing a field's bytes: a
    mirror into the global the renderer reads, or a call that pushes the
    value on. Each entry names the menu address it copies, and receives the
    value setLive just wrote, clamped.
]]
local function fn(sig, addr) return ffi.cast(sig, addr) end

-- CAudioEngine, 0xB6BC90. The wrappers below load their own receiver but are
-- __thiscall and clean their argument (`ret 4`).
local AUDIO_ENGINE = ffi.cast('void*', 0xB6BC90)

-- CheckSliderMovement (0x573440) writes the volume byte, then calls these with
-- the same 0..64 value.
local setEffectsVolume = fn('void (__thiscall *)(void*, int8_t)', 0x506E10)
local setMusicVolume   = fn('void (__thiscall *)(void*, int8_t)', 0x506DE0)

-- The three radio flags, applied where the menu does (0x53C7D0, 0x53C7E3,
-- 0x53C7F6, and LoadSettings):
--
--   0x506F90  SetBassEnhanceOnOff ('Radio EQ'): writes
--             CAERadioTrackManager+0x4 (0x4E9DB0) and re-pushes the track
--             settings (0x4D94A0) when playing - audible at once.
--   0x506F80  SetRadioAutoRetuneOnOff: CAERadioTrackManager+0x7, read when
--             the manager next chooses a station.
--   0x506FC0  InitialiseRadioStationID: writes +0xAD and +0xE9 (0x4E8330),
--             the station the radio comes up on next; never retunes.
local setRadioEq      = fn('void (__thiscall *)(void*, int8_t)', 0x506F90)
local setRadioAutoSel = fn('void (__thiscall *)(void*, int8_t)', 0x506F80)
local setRadioStation = fn('void (__thiscall *)(void*, int8_t)', 0x506FC0)

-- The gamma half of brightness: CGamma::SetGamma (0x747200) rebuilds the ramp
-- at 0xC8DAC8 and submits it (IDirect3DDevice9::SetGammaRamp, vtable 0x54);
-- __thiscall(&gamma, float level, bool fade), called as the slider does at
-- 0x5734E1 (value / 512, fade 0). CGamma::Init (0x747180) disables it when the
-- device reports no gamma caps (windowed, Wine): SetGamma then returns at
-- once, and gammaAvailable says so. The visible part of brightness is the
-- per-frame ambient scale on the field.
local GAMMA = ffi.cast('uint8_t*', 0xC92134)
local setGamma = fn('void (__thiscall *)(void*, float, int32_t)', 0x747200)

--- CGamma::m_IsEnabled (first byte at 0xC92134): false means the display
--- refused gamma control at startup, pause menu included.
---@return boolean
function M.gammaAvailable() return GAMMA[0] ~= 0 end

-- CFx::SetFxQuality, 0x49EA40 (`mov [ecx+0x54],eax`) on the CFx at 0xA9AE00, as
-- the menu (0x573B7E) and LoadSettings (0x57CBE6) call it.
local FX_OBJ = ffi.cast('void*', 0xA9AE00)
local setFxQuality = fn('void (__thiscall *)(void*, int32_t)', 0x49EA40)

-- RwTextureSetMipmapping, 0x7F3530, as the menu's toggle calls it (0x57CF04):
-- textures built from now on; loaded ones are not revisited.
local setMipmapping = fn('int (__cdecl *)(int32_t)', 0x7F3530)

-- Plain mirrors: one member, one global the game reads instead.
local drawDistanceGlobal = ffi.cast('float*', 0x8CD800)
local mouseKeysFlag      = ffi.cast('uint8_t*', 0xB6EC2E)

local APPLY = {
    sfxVolume   = function(v) setEffectsVolume(AUDIO_ENGINE, v) end,
    radioVolume = function(v) setMusicVolume(AUDIO_ENGINE, v) end,

    radioEq         = function(v) setRadioEq(AUDIO_ENGINE, v) end,
    radioAutoSelect = function(v) setRadioAutoSel(AUDIO_ENGINE, v) end,
    radioStation    = function(v) setRadioStation(AUDIO_ENGINE, v) end,

    brightness = function(v) setGamma(GAMMA, v * (1 / 512), 0) end,
    fxQuality  = function(v) setFxQuality(FX_OBJ, v) end,
    mipMapping = function(v) setMipmapping(v) end,

    drawDistance = function(v) drawDistanceGlobal[0] = v end,
    -- 0x57CF6C / 0x57CF87: the flag is set when the method is mouse + keys.
    controlMethod = function(v) mouseKeysFlag[0] = (v == 0) and 1 or 0 end,
}

--- Read one setting out of the game rather than the file.
---@param name string
---@return any|nil value, nil when the field has no live backing store
function M.getLive(name)
    local f = BY_NAME[name]
    if not f or f.kind == 'marker' then return nil end
    local p = pointer(f)
    if not p then return nil end
    if f.kind == 'bool' then return p[0] ~= 0 end
    return tonumber(p[0])
end

--- Write one setting into the game: its bytes, then its APPLY entry (the menu's
--- order). 'restart' fields have no apply; callers check f.applies first.
---@param name string
---@param value any
---@return boolean ok
---@return string|nil err
function M.setLive(name, value)
    local f = BY_NAME[name]
    if not f or f.kind == 'marker' then return false, 'no such setting' end
    local p = pointer(f)
    if not p then return false, 'no live address for ' .. name end
    local written = value
    if f.kind == 'bool' then
        p[0] = value and 1 or 0
        written = value and 1 or 0
    else
        local n = tonumber(value)
        if not n then return false, 'not a number' end
        if f.min and n < f.min then n = f.min end
        if f.max and n > f.max then n = f.max end
        p[0] = n
        written = n
    end
    local apply = APPLY[name]
    if apply then apply(written) end
    return true
end

--- Every live-readable setting as a plain table (what a panel diffs against).
---@return table
function M.snapshotLive()
    local out = {}
    for _, f in ipairs(FIELDS) do
        if f.kind ~= 'marker' and f.live then out[f.name] = M.getLive(f.name) end
    end
    return out
end

return M
