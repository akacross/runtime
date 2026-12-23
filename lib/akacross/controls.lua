--[[
    akacross.controls - the game's own control bindings (which key is sprint,
    after the player's rebinds, layout and column), read live or from
    gta_sa.set.

        getKey()       CControllerConfigManager (0xB70198), live: includes a
                       rebind made seconds ago in the options menu. Prefer it.
        readSettings() gta_sa.set, written by CMenuManager::SaveSettings when
                       the player leaves the options menu; readable without
                       the game.

    Layout (gta_sa.exe 1.0 US; SaveSettings 0x52D200 computes a binding as
    `lea eax, [edx*8 + 0xB70D08]`, edx = type + action*4): m_Actions at
    0xB70D08, 59 actions (eControllerAction) of 0x20 bytes, 4 types
    (eControllerType) of 8 bytes, each a CControllerConfig:

        uint32 m_uiActionInitiator   the key code
        uint32 m_uiSetOrder          eContSetOrder, 0 when unbound

    The file is type-major, with the action id before every record (how
    LoadSettings 0x530530 validates it):

        int32 version                       always >= 6
        for type in 0..3:
            for action in 0..58:
                int32 actionId              must equal action
                int32 key
                int32 order

    4 + 4*59*12 = 2836 bytes, then CMenuManager's video and audio settings.
    A key's offset is 4 + (type*59 + action)*12 + 4 (keyOffset()).

    Key codes are RsKeyCodes dwords, not VKs. Read one byte and rsNULL (1056,
    unbound) becomes 0x20, VK_SPACE. Below 1000 a code is the CHARACTER the
    key produces (GTATranslateKey 0x747820: MapVirtualKey(vk,
    MAPVK_VK_TO_CHAR)) - '[' is 91 where VK_OEM_4 is 219; at 1000 and above
    it is a named constant (F-keys, numpad, modifiers, arrows). Call
    toVirtualKey() before handing one to isKeyDown or akacross.keybinds.
]]

local ffi = require 'ffi'
local platform = require('akacross.platform')
local game = platform.game   -- ReSAMP's functions on 64-bit, nil on 32-bit

local M = { _VERSION = '0.1.1' }

if not pcall(ffi.typeof, 'acp_ControllerConfig') then
    ffi.cdef[[
        typedef struct {
            uint32_t key;    // 0x00  RsKeyCodes, rsNULL when unbound
            uint32_t order;  // 0x04  eContSetOrder, NONE when unbound
        } acp_ControllerConfig;

        typedef struct {
            acp_ControllerConfig keys[4];  // one per eControllerType
        } acp_ControllerAction;
    ]]
end

assert(ffi.sizeof('acp_ControllerConfig') == 0x08, 'acp_ControllerConfig size mismatch')
assert(ffi.sizeof('acp_ControllerAction') == 0x20, 'acp_ControllerAction size mismatch')

-- m_Actions. The cast is free; only a read touches the page, so the module
-- loads outside the game.
local actions = platform.ptr('acp_ControllerAction*', 0xB70D08)

M.ACTION_COUNT = 59
M.TYPE_COUNT   = 4
M.NONE         = 1056  -- rsNULL
M.FILE_VERSION = 6     -- SETTINGS_VERSION_NUM

-- eControllerType. Also the file's block order.
M.TYPE = {
    KEYBOARD           = 0,
    OPTIONAL_EXTRA_KEY = 1,
    MOUSE              = 2,
    JOY_STICK          = 3,
}

-- eContSetOrder. Non-zero means the slot is bound.
M.ORDER = { NONE = 0, FIRST = 1, SECOND = 2, THIRD = 3, FOURTH = 4 }

-- eControllerAction, all 59 of them, in file and memory order.
M.ACTION = {
    PED_FIRE_WEAPON = 0,
    PED_FIRE_WEAPON_ALT = 1,
    PED_CYCLE_WEAPON_RIGHT = 2,
    PED_CYCLE_WEAPON_LEFT = 3,
    GO_FORWARD = 4,
    GO_BACK = 5,
    GO_LEFT = 6,
    GO_RIGHT = 7,
    PED_SNIPER_ZOOM_IN = 8,
    PED_SNIPER_ZOOM_OUT = 9,
    VEHICLE_ENTER_EXIT = 10,
    CAMERA_CHANGE_VIEW_ALL_SITUATIONS = 11,
    PED_JUMPING = 12,
    PED_SPRINT = 13,
    PED_LOOKBEHIND = 14,
    PED_DUCK = 15,
    PED_ANSWER_PHONE = 16,
    PED_WALK = 17,
    VEHICLE_FIRE_WEAPON = 18,
    VEHICLE_FIRE_WEAPON_ALT = 19,
    VEHICLE_STEERLEFT = 20,
    VEHICLE_STEERRIGHT = 21,
    VEHICLE_STEERUP = 22,
    VEHICLE_STEERDOWN = 23,
    VEHICLE_ACCELERATE = 24,
    VEHICLE_BRAKE = 25,
    VEHICLE_RADIO_STATION_UP = 26,
    VEHICLE_RADIO_STATION_DOWN = 27,
    VEHICLE_RADIO_TRACK_SKIP = 28,
    VEHICLE_HORN = 29,
    TOGGLE_SUBMISSIONS = 30,
    VEHICLE_HANDBRAKE = 31,
    PED_1RST_PERSON_LOOK_LEFT = 32,
    PED_1RST_PERSON_LOOK_RIGHT = 33,
    VEHICLE_LOOKLEFT = 34,
    VEHICLE_LOOKRIGHT = 35,
    VEHICLE_LOOKBEHIND = 36,
    VEHICLE_MOUSELOOK = 37,
    VEHICLE_TURRETLEFT = 38,
    VEHICLE_TURRETRIGHT = 39,
    VEHICLE_TURRETUP = 40,
    VEHICLE_TURRETDOWN = 41,
    PED_CYCLE_TARGET_LEFT = 42,
    PED_CYCLE_TARGET_RIGHT = 43,
    PED_CENTER_CAMERA_BEHIND_PLAYER = 44,
    PED_LOCK_TARGET = 45,
    NETWORK_TALK = 46,
    CONVERSATION_YES = 47,
    CONVERSATION_NO = 48,
    GROUP_CONTROL_FWD = 49,
    GROUP_CONTROL_BWD = 50,
    PED_1RST_PERSON_LOOK_UP = 51,
    PED_1RST_PERSON_LOOK_DOWN = 52,
    NUM_OF_1ST_PERSON_ACTIONS = 53,
    TOGGLE_DPAD = 54,
    SWITCH_DEBUG_CAM_ON = 55,
    TAKE_SCREEN_SHOT = 56,
    SHOW_MOUSE_POINTER_TOGGLE = 57,
    SWITCH_CAM_DEBUG_MENU = 58,
}

M.ACTION_NAME = {}
for name, id in pairs(M.ACTION) do M.ACTION_NAME[id] = name end

--[[
    Which bindings conflict. Sharing a key is normal (W is GO_FORWARD and
    VEHICLE_ACCELERATE). The game's rule is DeleteMatchingActionInitiators
    (0x531C90): binding a key clears it from a set of other actions chosen by
    GetActionType (0x52F2F0); two actions conflict only if one is in the
    other's clear set. Transcribed from it:

      ACTION_TYPE      eActionType, the classification GetActionType returns
      CLEAR_GROUPS     the six DeleteMatching*Controls lists
      TYPE_CLEARS      which of those six each action type runs

    FIRST_PERSON is in TYPE_CLEARS though GetActionType never returns it (dead
    in the shipped game; kept so the transcription stays whole). NONE clears
    nothing, so a NONE action never conflicts.
]]

M.ACTION_TYPE = {
    FIRST_PERSON        = 0,
    THIRD_PERSON        = 1,
    IN_CAR              = 2,
    IN_CAR_THIRD_PERSON = 3,
    COMMON_CONTROLS     = 4,
    FIRST_THIRD_PERSON  = 5,
    NONE                = 6,
}
local ACTION_TYPE = M.ACTION_TYPE
local A = M.ACTION

local CLEAR_GROUPS = {
    COMMON = {
        A.CAMERA_CHANGE_VIEW_ALL_SITUATIONS, A.NETWORK_TALK,
        A.SWITCH_DEBUG_CAM_ON, A.TOGGLE_DPAD, A.TAKE_SCREEN_SHOT,
        A.SHOW_MOUSE_POINTER_TOGGLE
    },
    FIRST_PERSON_ONLY = {
        A.PED_SNIPER_ZOOM_IN, A.PED_SNIPER_ZOOM_OUT
    },
    FIRST_AND_THIRD = {
        A.PED_FIRE_WEAPON_ALT, A.PED_FIRE_WEAPON, A.PED_LOCK_TARGET,
        A.GO_FORWARD, A.GO_BACK, A.PED_1RST_PERSON_LOOK_LEFT,
        A.PED_1RST_PERSON_LOOK_RIGHT, A.PED_1RST_PERSON_LOOK_DOWN,
        A.PED_1RST_PERSON_LOOK_UP
    },
    THIRD_PERSON_ONLY = {
        A.GO_LEFT, A.GO_RIGHT, A.GROUP_CONTROL_FWD, A.GROUP_CONTROL_BWD,
        A.CONVERSATION_NO, A.CONVERSATION_YES, A.PED_CYCLE_WEAPON_LEFT,
        A.PED_CYCLE_WEAPON_RIGHT, A.PED_JUMPING, A.PED_SPRINT,
        A.PED_LOOKBEHIND, A.PED_DUCK, A.PED_ANSWER_PHONE, A.PED_WALK,
        A.PED_CENTER_CAMERA_BEHIND_PLAYER
    },
    VEHICLE = {
        A.VEHICLE_FIRE_WEAPON_ALT, A.VEHICLE_FIRE_WEAPON,
        A.VEHICLE_STEERLEFT, A.VEHICLE_STEERRIGHT, A.VEHICLE_STEERUP,
        A.VEHICLE_STEERDOWN, A.VEHICLE_ACCELERATE, A.VEHICLE_BRAKE,
        A.VEHICLE_RADIO_STATION_UP, A.VEHICLE_RADIO_STATION_DOWN,
        A.VEHICLE_RADIO_TRACK_SKIP, A.VEHICLE_HORN, A.TOGGLE_SUBMISSIONS,
        A.VEHICLE_HANDBRAKE, A.VEHICLE_LOOKLEFT, A.VEHICLE_LOOKRIGHT,
        A.VEHICLE_LOOKBEHIND, A.VEHICLE_MOUSELOOK, A.VEHICLE_TURRETLEFT,
        A.VEHICLE_TURRETRIGHT, A.VEHICLE_TURRETUP, A.VEHICLE_TURRETDOWN
    },
    VEHICLE_THIRD = {
        A.VEHICLE_ENTER_EXIT
    },
}

local TYPE_CLEARS = {
    [ACTION_TYPE.FIRST_PERSON] = {'COMMON', 'FIRST_PERSON_ONLY', 'FIRST_AND_THIRD'},
    [ACTION_TYPE.THIRD_PERSON] = {'COMMON', 'FIRST_AND_THIRD', 'THIRD_PERSON_ONLY', 'VEHICLE_THIRD'},
    [ACTION_TYPE.IN_CAR] = {'COMMON', 'VEHICLE', 'VEHICLE_THIRD'},
    [ACTION_TYPE.IN_CAR_THIRD_PERSON] = {'COMMON', 'FIRST_AND_THIRD', 'THIRD_PERSON_ONLY', 'VEHICLE'},
    [ACTION_TYPE.COMMON_CONTROLS] = {'COMMON', 'FIRST_PERSON_ONLY', 'FIRST_AND_THIRD', 'THIRD_PERSON_ONLY', 'VEHICLE', 'VEHICLE_THIRD'},
    [ACTION_TYPE.FIRST_THIRD_PERSON] = {'COMMON', 'FIRST_PERSON_ONLY', 'FIRST_AND_THIRD', 'THIRD_PERSON_ONLY', 'VEHICLE_THIRD'},
}

local TYPE_OF_ACTION = {
    -- COMMON_CONTROLS
    [A.CAMERA_CHANGE_VIEW_ALL_SITUATIONS] = ACTION_TYPE.COMMON_CONTROLS,
    [A.NETWORK_TALK] = ACTION_TYPE.COMMON_CONTROLS,
    [A.SHOW_MOUSE_POINTER_TOGGLE] = ACTION_TYPE.COMMON_CONTROLS,
    [A.SWITCH_DEBUG_CAM_ON] = ACTION_TYPE.COMMON_CONTROLS,
    [A.TAKE_SCREEN_SHOT] = ACTION_TYPE.COMMON_CONTROLS,
    [A.TOGGLE_DPAD] = ACTION_TYPE.COMMON_CONTROLS,
    -- FIRST_THIRD_PERSON
    [A.GO_BACK] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.GO_FORWARD] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.GO_LEFT] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.GO_RIGHT] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.PED_1RST_PERSON_LOOK_DOWN] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.PED_1RST_PERSON_LOOK_LEFT] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.PED_1RST_PERSON_LOOK_RIGHT] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.PED_1RST_PERSON_LOOK_UP] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.PED_FIRE_WEAPON] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.PED_FIRE_WEAPON_ALT] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.PED_LOCK_TARGET] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.PED_SNIPER_ZOOM_IN] = ACTION_TYPE.FIRST_THIRD_PERSON,
    [A.PED_SNIPER_ZOOM_OUT] = ACTION_TYPE.FIRST_THIRD_PERSON,
    -- IN_CAR
    [A.TOGGLE_SUBMISSIONS] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_ACCELERATE] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_BRAKE] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_FIRE_WEAPON] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_FIRE_WEAPON_ALT] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_HANDBRAKE] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_HORN] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_LOOKBEHIND] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_LOOKLEFT] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_LOOKRIGHT] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_MOUSELOOK] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_RADIO_STATION_DOWN] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_RADIO_STATION_UP] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_RADIO_TRACK_SKIP] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_STEERDOWN] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_STEERLEFT] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_STEERRIGHT] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_STEERUP] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_TURRETDOWN] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_TURRETLEFT] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_TURRETRIGHT] = ACTION_TYPE.IN_CAR,
    [A.VEHICLE_TURRETUP] = ACTION_TYPE.IN_CAR,
    -- IN_CAR_THIRD_PERSON
    [A.VEHICLE_ENTER_EXIT] = ACTION_TYPE.IN_CAR_THIRD_PERSON,
    -- THIRD_PERSON
    [A.CONVERSATION_NO] = ACTION_TYPE.THIRD_PERSON,
    [A.CONVERSATION_YES] = ACTION_TYPE.THIRD_PERSON,
    [A.GROUP_CONTROL_BWD] = ACTION_TYPE.THIRD_PERSON,
    [A.GROUP_CONTROL_FWD] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_ANSWER_PHONE] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_CENTER_CAMERA_BEHIND_PLAYER] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_CYCLE_TARGET_LEFT] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_CYCLE_TARGET_RIGHT] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_CYCLE_WEAPON_LEFT] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_CYCLE_WEAPON_RIGHT] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_DUCK] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_JUMPING] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_LOOKBEHIND] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_SPRINT] = ACTION_TYPE.THIRD_PERSON,
    [A.PED_WALK] = ACTION_TYPE.THIRD_PERSON,
}

-- action -> {otherAction = true}: the union of the groups its type runs.
local CLEAR_SCOPE = {}
for action = 0, M.ACTION_COUNT - 1 do
    local scope = {}
    local groups = TYPE_CLEARS[TYPE_OF_ACTION[action] or ACTION_TYPE.NONE]
    if groups then
        for _, name in ipairs(groups) do
            for _, other in ipairs(CLEAR_GROUPS[name]) do scope[other] = true end
        end
    end
    scope[action] = nil   -- an action never conflicts with itself
    CLEAR_SCOPE[action] = scope
end

--- eActionType for an action. NONE for the two the game leaves unclassified.
---@param action number
---@return number
function M.actionType(action)
    return TYPE_OF_ACTION[action] or ACTION_TYPE.NONE
end

--- The set of actions the game would clear a key from when binding it to
--- `action`. Keys are action ids, values are true.
---@param action number
---@return table
function M.clearScope(action)
    return CLEAR_SCOPE[action] or {}
end

--- Would the game have refused to let these two hold the same key? Clearing
--- runs one way; either direction counts.
---@param a number
---@param b number
---@return boolean
function M.conflicts(a, b)
    if a == b then return false end
    return (CLEAR_SCOPE[a] and CLEAR_SCOPE[a][b]) == true
        or (CLEAR_SCOPE[b] and CLEAR_SCOPE[b][a]) == true
end


-- RsKeyCodes, the named half. Everything below 1000 is a character code.
M.KEY = {
    ESC = 1000,
    F1 = 1001, F2 = 1002, F3 = 1003, F4 = 1004, F5 = 1005, F6 = 1006,
    F7 = 1007, F8 = 1008, F9 = 1009, F10 = 1010, F11 = 1011, F12 = 1012,
    INS = 1013, DEL = 1014, HOME = 1015, END = 1016, PGUP = 1017, PGDN = 1018,
    UP = 1019, DOWN = 1020, LEFT = 1021, RIGHT = 1022,
    DIVIDE = 1023, TIMES = 1024, PLUS = 1025, MINUS = 1026,
    PADDEL = 1027, PADEND = 1028, PADDOWN = 1029, PADPGDN = 1030,
    PADLEFT = 1031, PAD5 = 1032, NUMLOCK = 1033, PADRIGHT = 1034,
    PADHOME = 1035, PADUP = 1036, PADPGUP = 1037, PADINS = 1038,
    PADENTER = 1039,
    SCROLL = 1040, PAUSE = 1041, BACKSP = 1042, TAB = 1043, CAPSLK = 1044,
    ENTER = 1045,
    LSHIFT = 1046, RSHIFT = 1047, SHIFT = 1048,
    LCTRL = 1049, RCTRL = 1050, LALT = 1051, RALT = 1052,
    LWIN = 1053, RWIN = 1054, APPS = 1055,
    NULL = 1056,
}

-- rsMOUSE_* share the dword but only in a MOUSE slot: 2 is the middle button
-- here and VK_RBUTTON elsewhere.
M.MOUSE = {
    LEFT = 1, MIDDLE = 2, RIGHT = 3,
    WHEEL_UP = 4, WHEEL_DOWN = 5, X1 = 6, X2 = 7,
}

--[[
    Mouse buttons have no fixed rank: m_uiSetOrder is one past the columns
    already bound, so the same binding is rank 2 or 3 depending on the
    keyboard columns. This module stores by column; the rank is the game's.
    IMGUI_MOUSE maps io.MouseDown indices (left, right, middle) onto the
    game's codes (left, middle, right).
]]
M.IMGUI_MOUSE = {
    [0] = 1,  -- left
    [1] = 3,  -- right
    [2] = 2,  -- middle
    [3] = 6,  -- X1
    [4] = 7,  -- X2
}

--- The rsMOUSE_* code for an ImGui mouse button index, or nil.
---@param index number io.MouseDown index, 0..4
---@return number|nil
function M.mouseCodeFromImGui(index)
    return M.IMGUI_MOUSE[index]
end

--- The rsMOUSE_* code for a wheel movement, or nil when it did not move.
---@param delta number io.MouseWheel
---@return number|nil
function M.mouseCodeFromWheel(delta)
    delta = tonumber(delta) or 0
    if delta > 0 then return M.MOUSE.WHEEL_UP end
    if delta < 0 then return M.MOUSE.WHEEL_DOWN end
    return nil
end

local RS_TO_VK = {
    [1000] = 0x1B,                                                    -- ESC
    [1001] = 0x70, [1002] = 0x71, [1003] = 0x72, [1004] = 0x73,       -- F1-F4
    [1005] = 0x74, [1006] = 0x75, [1007] = 0x76, [1008] = 0x77,       -- F5-F8
    [1009] = 0x78, [1010] = 0x79, [1011] = 0x7A, [1012] = 0x7B,       -- F9-F12
    [1013] = 0x2D, [1014] = 0x2E, [1015] = 0x24, [1016] = 0x23,       -- INS DEL HOME END
    [1017] = 0x21, [1018] = 0x22,                                     -- PGUP PGDN
    [1019] = 0x26, [1020] = 0x28, [1021] = 0x25, [1022] = 0x27,       -- arrows
    [1023] = 0x6F, [1024] = 0x6A, [1025] = 0x6B, [1026] = 0x6D,       -- / * + -
    [1027] = 0x6E, [1028] = 0x61, [1029] = 0x62, [1030] = 0x63,       -- . 1 2 3
    [1031] = 0x64, [1032] = 0x65, [1033] = 0x90, [1034] = 0x66,       -- 4 5 numlock 6
    [1035] = 0x67, [1036] = 0x68, [1037] = 0x69, [1038] = 0x60,       -- 7 8 9 0
    [1039] = 0x0D,                                                    -- pad enter
    [1040] = 0x91, [1041] = 0x13, [1042] = 0x08, [1043] = 0x09,       -- scroll pause bksp tab
    [1044] = 0x14, [1045] = 0x0D,                                     -- caps enter
    [1046] = 0xA0, [1047] = 0xA1, [1048] = 0x10,                      -- shifts
    [1049] = 0xA2, [1050] = 0xA3, [1051] = 0xA4, [1052] = 0xA5,       -- ctrl alt
    [1053] = 0x5B, [1054] = 0x5C, [1055] = 0x5D,                      -- win apps
}

local MOUSE_TO_VK = {
    [1] = 0x01, [2] = 0x04, [3] = 0x02,   -- L M R
    [6] = 0x05, [7] = 0x06,               -- X1 X2
    -- 4 and 5 are wheel ticks; there is no virtual key for them.
}

-- The inverse of MAPVK_VK_TO_CHAR for the US OEM keys: the fallback when
-- VkKeyScanA (layout-correct) is unreachable.
local CHAR_TO_VK_US = {
    [59] = 0xBA, [61] = 0xBB, [44] = 0xBC, [45] = 0xBD, [46] = 0xBE,  -- ; = , - .
    [47] = 0xBF, [96] = 0xC0, [91] = 0xDB, [92] = 0xDC, [93] = 0xDD,  -- / ` [ \ ]
    [39] = 0xDE,                                                      -- '
}

local RS_NAME = {}
for name, code in pairs(M.KEY) do RS_NAME[code] = name end
local MOUSE_NAME = {
    [1] = 'MOUSE1', [2] = 'MOUSE3', [3] = 'MOUSE2',
    [4] = 'WHEELUP', [5] = 'WHEELDOWN', [6] = 'MOUSE4', [7] = 'MOUSE5',
}

-- VkKeyScanA inverts GTATranslateKey's MapVirtualKey on any layout (AZERTY,
-- QWERTZ).
local vkKeyScan
do
    -- Optional at every step: no user32 off Windows, and the cdef throws when
    -- this Lua state already declared it.
    pcall(ffi.cdef, 'short __stdcall VkKeyScanA(char ch);')
    local loaded, user32 = pcall(ffi.load, 'user32')
    if loaded then
        local got, fn = pcall(function() return user32.VkKeyScanA end)
        if got and fn then
            vkKeyScan = function(ch)
                local ok, r = pcall(fn, ch)
                return ok and tonumber(r) or nil
            end
        end
    end
end

local function clampAction(action)
    action = tonumber(action)
    if not action or action < 0 or action >= M.ACTION_COUNT then return nil end
    return action
end

local function clampType(ctype)
    ctype = tonumber(ctype) or M.TYPE.KEYBOARD
    if ctype < 0 or ctype >= M.TYPE_COUNT then return nil end
    return ctype
end

--- True when a code means "nothing bound": rsNULL in the two keyboard columns,
--- 0 in mouse and joystick (ClearSettingsAssociatedWithAction 0x52FD70 writes
--- both).
---@param code number|nil
---@return boolean
function M.isUnbound(code)
    return code == nil or code == M.NONE or code == 0
end

--- Byte offset of one key inside gta_sa.set (the magic 0x2FC..0x320 are
--- GO_FORWARD..GO_RIGHT on OPTIONAL_EXTRA_KEY).
---@param action number eControllerAction
---@param ctype number|nil eControllerType (default KEYBOARD)
---@return number|nil offset, number|nil orderOffset
function M.keyOffset(action, ctype)
    action, ctype = clampAction(action), clampType(ctype)
    if not action or not ctype then return nil end
    local record = 4 + (ctype * M.ACTION_COUNT + action) * 12
    return record + 4, record + 8
end

--- CControllerConfigManager::m_Actions[action].Keys[type], live.
--- Two int32 loads, no call into the game and no file.
---@param action number eControllerAction
---@param ctype number|nil eControllerType (default KEYBOARD)
---@return number|nil key RsKeyCodes, nil if the arguments are out of range
---@return number|nil order eContSetOrder
function M.getKey(action, ctype)
    action, ctype = clampAction(action), clampType(ctype)
    if not action or not ctype then return nil end
    local slot = actions[action].keys[ctype]
    return slot.key, slot.order
end

--- All four slots of one action, indexed by eControllerType.
---@param action number eControllerAction
---@return table|nil {[0]=keyboard, [1]=extra, [2]=mouse, [3]=joystick}
function M.getKeys(action)
    if not clampAction(action) then return nil end
    local out = {}
    for ctype = 0, M.TYPE_COUNT - 1 do
        local key, order = M.getKey(action, ctype)
        out[ctype] = {key = key, order = order}
    end
    return out
end

--- The first bound key for an action: keyboard, then extra, then mouse.
---@param action number eControllerAction
---@param types table|nil search order (default keyboard, extra, mouse)
---@return number|nil key, number|nil ctype
function M.getBoundKey(action, types)
    types = types or {M.TYPE.KEYBOARD, M.TYPE.OPTIONAL_EXTRA_KEY, M.TYPE.MOUSE}
    for _, ctype in ipairs(types) do
        local key = M.getKey(action, ctype)
        if not M.isUnbound(key) then return key, ctype end
    end
    return nil
end

--- RsKeyCodes -> virtual-key code. nil when unbound or when the code has no
--- virtual key (the two wheel directions).
---@param code number|nil RsKeyCodes, or rsMOUSE_* in a MOUSE slot
---@param ctype number|nil eControllerType; MOUSE changes the meaning of 1..7
---@return number|nil vk
function M.toVirtualKey(code, ctype)
    if M.isUnbound(code) then return nil end
    if ctype == M.TYPE.MOUSE then return MOUSE_TO_VK[code] end
    if ctype == M.TYPE.JOY_STICK then return nil end
    local vk = RS_TO_VK[code]
    if vk then return vk end
    if code >= 1000 then return nil end
    -- Letters, digits and space are already their own virtual key.
    if (code >= 65 and code <= 90) or (code >= 48 and code <= 57) or code == 32 then
        return code
    end
    if vkKeyScan then
        -- Low byte: the virtual key; high byte: shift state; -1 = not on
        -- this layout.
        local scan = vkKeyScan(code)
        if scan and scan >= 0 then return scan % 256 end
    end
    return CHAR_TO_VK_US[code]
end

--- A display label, the same distinction the options menu draws.
---@param code number|nil
---@param ctype number|nil
---@return string
function M.keyName(code, ctype)
    if M.isUnbound(code) then return 'NONE' end
    if ctype == M.TYPE.MOUSE then return MOUSE_NAME[code] or ('MOUSE?' .. code) end
    if ctype == M.TYPE.JOY_STICK then return 'JOY' .. code end
    local name = RS_NAME[code]
    if name then return name end
    if code == 32 then return 'SPACE' end
    if code > 32 and code < 127 then return string.char(code) end
    return '#' .. code
end

--- Full path to gta_sa.set. getFolderPath is MoonLoader's; outside it, pass a
--- path to readSettings instead.
---@return string|nil
function M.settingsPath()
    local getFolder = rawget(_G, 'getFolderPath')
    if not getFolder then return nil end
    -- CSIDL_PERSONAL. CFileMgr's user directory hangs off it.
    local docs = getFolder(0x0005)
    if not docs then return nil end
    return docs .. '\\GTA San Andreas User Files\\gta_sa.set'
end

local Snapshot = {}
Snapshot.__index = Snapshot

--- One binding out of the parsed file.
---@param action number
---@param ctype number|nil
---@return number|nil key, number|nil order
function Snapshot:key(action, ctype)
    action, ctype = clampAction(action), clampType(ctype)
    if not action or not ctype then return nil end
    local slot = self.bindings[ctype][action]
    return slot.key, slot.order
end

--- All four slots of one action.
---@param action number
---@return table|nil
function Snapshot:keys(action)
    if not clampAction(action) then return nil end
    local out = {}
    for ctype = 0, M.TYPE_COUNT - 1 do
        out[ctype] = self.bindings[ctype][action]
    end
    return out
end

--- Same preference order as M.getBoundKey, against the file.
---@param action number
---@param types table|nil
---@return number|nil key, number|nil ctype
function Snapshot:boundKey(action, types)
    types = types or {M.TYPE.KEYBOARD, M.TYPE.OPTIONAL_EXTRA_KEY, M.TYPE.MOUSE}
    for _, ctype in ipairs(types) do
        local key = self:key(action, ctype)
        if not M.isUnbound(key) then return key, ctype end
    end
    return nil
end

local byte = string.byte
local function dword(s, off)
    -- off is 0-based, the way every offset in this file is.
    local a, b, c, d = byte(s, off + 1, off + 4)
    if not d then return nil end
    return a + b * 0x100 + c * 0x10000 + d * 0x1000000
end

--- Parse gta_sa.set in one read, validating the action ids as LoadSettings
--- does (a file that fails is one the game would discard).
---@param path string|nil defaults to settingsPath()
---@return table|nil snapshot
---@return string|nil err
function M.readSettings(path)
    path = path or M.settingsPath()
    if not path then return nil, 'no settings path' end

    local file, ferr = io.open(path, 'rb')
    if not file then return nil, ferr or ('cannot open ' .. path) end
    local data = file:read('*a')
    file:close()
    if not data then return nil, 'empty file' end

    local need = 4 + M.TYPE_COUNT * M.ACTION_COUNT * 12
    if #data < need then
        return nil, ('truncated: %d bytes, need %d'):format(#data, need)
    end

    local version = dword(data, 0)
    if version < M.FILE_VERSION then
        return nil, ('settings version %d, need >= %d'):format(version, M.FILE_VERSION)
    end

    local bindings = {}
    local off = 4
    for ctype = 0, M.TYPE_COUNT - 1 do
        local block = {}
        for action = 0, M.ACTION_COUNT - 1 do
            local id = dword(data, off)
            if id ~= action then
                return nil, ('bad record at 0x%X: action id %d, expected %d')
                    :format(off, id, action)
            end
            block[action] = {key = dword(data, off + 4), order = dword(data, off + 8)}
            off = off + 12
        end
        bindings[ctype] = block
    end

    return setmetatable({
        path = path, version = version, size = #data, bindings = bindings,
    }, Snapshot)
end

--- One key out of gta_sa.set by byte offset, read as a whole dword. Opens the
--- file per call; readSettings() for more than one.
---@param path string
---@param offset number byte offset of the key dword
---@return number|nil key
---@return string|nil err
function M.readKeyAt(path, offset)
    local file, ferr = io.open(path, 'rb')
    if not file then return nil, ferr or ('cannot open ' .. path) end
    local ok = file:seek('set', offset)
    local raw = ok and file:read(4)
    file:close()
    if not raw or #raw < 4 then return nil, 'offset past end of file' end
    return dword(raw, 0)
end

--- readKeyAt for a list of offsets, one open for all of them.
---@param path string
---@param offsets table
---@return table|nil keys parallel to offsets
---@return string|nil err
function M.readKeysAt(path, offsets)
    local file, ferr = io.open(path, 'rb')
    if not file then return nil, ferr or ('cannot open ' .. path) end
    local out = {}
    for i = 1, #offsets do
        local ok = file:seek('set', offsets[i])
        local raw = ok and file:read(4)
        if not raw or #raw < 4 then
            file:close()
            return nil, ('offset 0x%X past end of file'):format(offsets[i])
        end
        out[i] = dword(raw, 0)
    end
    file:close()
    return out
end

--[[
    Writing a binding. A store into m_Actions is live next frame
    (AffectPadFromKeyBoard 0x531140 re-reads it every tick), but the order
    must be recounted and the key taken off whatever else held it. setKey()
    runs CMenuManager::UserInput's sequence for a keyboard rebind:

        DeleteMatchingActionInitiators(action, key, KEYBOARD)
        DeleteMatchingActionInitiators(action, key, OPTIONAL_EXTRA_KEY)
        SetControllerKeyAssociatedWithAction(action, key, type)

    Both delete passes run for either column: they share one key space.

    InitDefaultControlConfiguration (0x530640) is not called: its prologue is
    stolen-bytes patched into a HOODLUM thunk (0x409abf). snapshot() and
    restore() reset in Lua instead.

    All of this is RAM only; the game rewrites gta_sa.set when the player
    leaves the options menu. writeSettings() patches the binding records in
    place and leaves CMenuManager's tail alone, so it never creates the file.
]]

local WRITE_OK = pcall(ffi.cdef, [[
    void __thiscall acp_SetControllerKey(void* self, int action, uint32_t key, int ctype);
    void __thiscall acp_DeleteMatching(void* self, int action, uint32_t key, int ctype);
    void __thiscall acp_ClearSettings(void* self, int action, int ctype);
    int  __cdecl    acp_GTATranslateKey(uint32_t* out, long lparam, unsigned int vk);
]])

-- ControlsManager; m_Actions is this + 0xB70 (the displacement SaveSettings
-- and SetControllerKeyAssociatedWithAction use).
local cfgMgr        = ffi.cast('void*', 0xB70198)
local setKeyFn      = ffi.cast('void (__thiscall *)(void*, int, uint32_t, int)', 0x530490)
local deleteMatchFn = ffi.cast('void (__thiscall *)(void*, int, uint32_t, int)', 0x531C90)
local clearFn       = ffi.cast('void (__thiscall *)(void*, int, int)', 0x52FD70)
local translateFn   = ffi.cast('int (__cdecl *)(uint32_t*, long, unsigned int)', 0x747820)

--[[
    64-bit: the same three functions are ReSAMP's own, and GTATranslateKey is
    ported (it reads window messages, which ReSAMP makes from SDL's keys).
    KF_EXTENDED (lParam bit 24) tells the arrows, Home, End, ... from the
    numpad's with Num Lock off, and right Ctrl, Alt and numpad Enter.
]]
if game then
    setKeyFn = function(_, action, key, ctype) game.setControllerKey(action, key, ctype) end
    deleteMatchFn = function(_, action, key, ctype) game.deleteControllerKey(action, key, ctype) end
    clearFn = function(_, action, ctype) game.setControllerKey(action, 0, ctype) end
    local K = M.KEY
    local NAMED = {}
    for code, vk in pairs(RS_TO_VK) do NAMED[vk] = code end
    -- vk -> {with KF_EXTENDED, without}
    local EXTENDED = {
        [0x0D] = {K.PADENTER, K.ENTER}, [0x11] = {K.RCTRL, K.LCTRL}, [0x12] = {K.RALT, K.LALT},
        [0x21] = {K.PGUP, K.PADPGUP}, [0x22] = {K.PGDN, K.PADPGDN}, [0x23] = {K.END, K.PADEND},
        [0x24] = {K.HOME, K.PADHOME}, [0x25] = {K.LEFT, K.PADLEFT}, [0x26] = {K.UP, K.PADUP},
        [0x27] = {K.RIGHT, K.PADRIGHT}, [0x28] = {K.DOWN, K.PADDOWN}, [0x2D] = {K.INS, K.PADINS},
        [0x2E] = {K.DEL, K.PADDEL},
    }
    pcall(ffi.cdef, 'unsigned int __stdcall MapVirtualKeyA(unsigned int code, unsigned int type);')
    local loadedUser, user32 = pcall(ffi.load, 'user32')
    translateFn = function(out, lparam, vk)
        out[0] = M.NONE
        lparam = tonumber(lparam) or 0
        if lparam < 0 then lparam = lparam + 0x100000000 end
        local pair = EXTENDED[vk]
        local code = pair and pair[math.floor(lparam / 0x1000000) % 2 == 1 and 1 or 2]
            or vk == 0x0C and K.PAD5 or NAMED[vk]
        if not code and (vk >= 0x30 and vk <= 0x39 or vk >= 0x41 and vk <= 0x5A or vk == 0x20) then code = vk end
        if not code and loadedUser then
            local ok, ch = pcall(user32.MapVirtualKeyA, vk, 2)   -- MAPVK_VK_TO_CHAR
            ch = ok and tonumber(ch) % 0x10000 or 0
            if ch > 0 and ch < 1000 then code = ch end
        end
        if not code then return 0 end
        out[0] = code
        return 1
    end
end

-- Reused: GTATranslateKey writes rsNULL into it first.
local keyOut = ffi.new('uint32_t[1]')

-- The columns this module writes. Mouse and joystick are read-only here (a
-- mouse rebind needs SetMouseButtonAssociatedWithAction and a capture path).
M.KEYBOARD_TYPES = {M.TYPE.KEYBOARD, M.TYPE.OPTIONAL_EXTRA_KEY}

local function isKeyboardType(ctype)
    return ctype == M.TYPE.KEYBOARD or ctype == M.TYPE.OPTIONAL_EXTRA_KEY
end

--- A layout sanity check, not "is the game running" (an unmapped 0xB70D08
--- faults): catches a build whose m_Actions is elsewhere before any write.
---@return boolean
function M.isAvailable()
    if not WRITE_OK then return false end
    local ok, sane = pcall(function()
        for action = 0, M.ACTION_COUNT - 1 do
            for ctype = 0, M.TYPE_COUNT - 1 do
                local slot = actions[action].keys[ctype]
                if slot.order > 4 then return false end
                if slot.key > 0xFF and (slot.key < 1000 or slot.key > M.NONE) then
                    return false
                end
            end
        end
        return true
    end)
    return ok and sane
end

--- Bind a key to an action, the way CMenuManager::UserInput does. Live on the
--- next frame; call writeSettings() to make it outlast the session.
---@param action number eControllerAction
---@param key number RsKeyCodes, or nil / rsNULL to clear
---@param ctype number KEYBOARD or OPTIONAL_EXTRA_KEY
---@return boolean ok
---@return string|nil err
function M.setKey(action, key, ctype)
    action, ctype = clampAction(action), clampType(ctype)
    if not action or not ctype then return false, 'action or type out of range' end
    if ctype == M.TYPE.JOY_STICK then return false, 'no joystick capture path' end
    if not WRITE_OK then return false, 'ffi cannot declare the game functions' end
    if M.isUnbound(key) then return M.clearKey(action, ctype) end

    -- 1. Blank the target column first: the setter ends with order =
    --    GetNumOfSettingsForAction(action) + 1, which would count the key
    --    being overwritten and leave rank 1 empty (the pause menu reads by
    --    rank). UserInput clears first too.
    clearFn(cfgMgr, action, ctype)

    -- 2. Take the key off whatever else held it, scoped as the game does:
    --    keyboard twice (its two columns share a key space), mouse once.
    if ctype == M.TYPE.MOUSE then
        deleteMatchFn(cfgMgr, action, key, M.TYPE.MOUSE)
    else
        deleteMatchFn(cfgMgr, action, key, M.TYPE.KEYBOARD)
        deleteMatchFn(cfgMgr, action, key, M.TYPE.OPTIONAL_EXTRA_KEY)
    end

    -- 3. Store it. Mouse uses the same setter: UserInput never calls
    --    SetMouseButtonAssociatedWithAction (0x52F590, stolen-bytes patched).
    setKeyFn(cfgMgr, action, key, ctype)
    return true
end

--- ClearSettingsAssociatedWithAction (0x52FD70): blank one column of one
--- action and recompute the order.
---@param action number
---@param ctype number
---@return boolean ok
---@return string|nil err
function M.clearKey(action, ctype)
    action, ctype = clampAction(action), clampType(ctype)
    if not action or not ctype then return false, 'action or type out of range' end
    if ctype == M.TYPE.JOY_STICK then return false, 'no joystick capture path' end
    if not WRITE_OK then return false, 'ffi cannot declare the game functions' end
    clearFn(cfgMgr, action, ctype)
    return true
end

--[[
    Shift never comes out of GTATranslateKey: its handler (0x74784B) sets
    rsSHIFT only on Windows 98 and otherwise returns false. The game polls
    GetKeyState(VK_LSHIFT/VK_RSHIFT) in GTATranslateShiftKey (0x747CD0) and
    posts rsLSHIFT (1046) or rsRSHIFT (1047) - what a stock config holds
    (PED_SPRINT is rsLSHIFT) and what this produces. Left from right comes
    from the scan code in lParam bits 16-23, GetKeyState as the fallback.
    VK_LSHIFT/VK_RSHIFT are handled too: GTATranslateKey reports them as
    success with key code 0.
]]
local VK_SHIFT, VK_LSHIFT, VK_RSHIFT = 0x10, 0xA0, 0xA1
local SCAN_LSHIFT, SCAN_RSHIFT = 0x2A, 0x36

local function scanCode(lparam)
    local l = tonumber(lparam) or 0
    if l < 0 then l = l + 0x100000000 end
    return math.floor(l / 0x10000) % 0x100
end

-- Resolved lazily, for shift only: without user32 left shift still binds.
local getKeyState
do
    pcall(ffi.cdef, 'short __stdcall GetKeyState(int vk);')
    local loaded, user32 = pcall(ffi.load, 'user32')
    if loaded then
        local got, fn = pcall(function() return user32.GetKeyState end)
        if got and fn then
            getKeyState = function(vk)
                local okc, r = pcall(fn, vk)
                return okc and tonumber(r) or 0
            end
        end
    end
end

local function shiftCode(wparam, lparam)
    if wparam == VK_LSHIFT then return M.KEY.LSHIFT end
    if wparam == VK_RSHIFT then return M.KEY.RSHIFT end
    local scan = scanCode(lparam)
    if scan == SCAN_RSHIFT then return M.KEY.RSHIFT end
    if scan == SCAN_LSHIFT then return M.KEY.LSHIFT end
    -- No usable scan code. Ask the way GTATranslateShiftKey does.
    if getKeyState and getKeyState(VK_RSHIFT) < 0 then return M.KEY.RSHIFT end
    return M.KEY.LSHIFT
end

--- A virtual key from onWindowMessage, translated by the game's own
--- GTATranslateKey (0x747820). lParam's KF_EXTENDED bit is what tells rsPGUP
--- from rsPADPGUP (and the arrows, Home, End, Insert, Delete, Enter, Ctrl,
--- Alt), and onWindowMessage passes the same wParam/lParam the game saw.
---@param wparam number the virtual key
---@param lparam number the message's lParam, carrying KF_EXTENDED
---@return number|nil key RsKeyCodes, nil when the key has no binding form
function M.keyFromMessage(wparam, lparam)
    -- Before the ffi call: GTATranslateKey fails for shift (see above).
    if wparam == VK_SHIFT or wparam == VK_LSHIFT or wparam == VK_RSHIFT then
        return shiftCode(wparam, lparam)
    end
    if not WRITE_OK then return nil end
    local got = translateFn(keyOut, lparam or 0, wparam)
    if got == 0 then return nil end
    local key = keyOut[0]
    if M.isUnbound(key) then return nil end
    return key
end

--- Both keyboard columns of every action, as plain Lua. What restore() takes.
---@return table
function M.snapshot()
    local out = {}
    for _, ctype in ipairs(M.KEYBOARD_TYPES) do
        local column = {}
        for action = 0, M.ACTION_COUNT - 1 do
            column[action] = actions[action].keys[ctype].key
        end
        out[ctype] = column
    end
    return out
end

--- Put a snapshot back through setKey, so the orders are recounted.
---@param snap table from snapshot()
---@return boolean ok
---@return string|nil err
function M.restore(snap)
    if type(snap) ~= 'table' then return false, 'not a snapshot' end
    if not WRITE_OK then return false, 'ffi cannot declare the game functions' end
    -- Clear both columns first, or a delete pass could knock out a key the
    -- snapshot restores elsewhere.
    for _, ctype in ipairs(M.KEYBOARD_TYPES) do
        if snap[ctype] then
            for action = 0, M.ACTION_COUNT - 1 do clearFn(cfgMgr, action, ctype) end
        end
    end
    for _, ctype in ipairs(M.KEYBOARD_TYPES) do
        local column = snap[ctype]
        if column then
            for action = 0, M.ACTION_COUNT - 1 do
                local key = column[action]
                if not M.isUnbound(key) then
                    setKeyFn(cfgMgr, action, key, ctype)
                end
            end
        end
    end
    return true
end

local function le32(v)
    return string.char(v % 256, math.floor(v / 256) % 256,
                       math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256)
end

--- The binding area of a settings file, in LoadSettings' record order. Testable
--- off-process: a getter over a parsed snapshot must reproduce the file.
---@param get function (action, ctype) -> key, order
---@return string blob TYPE_COUNT * ACTION_COUNT * 12 bytes
function M.encodeBindings(get)
    local parts = {}
    for ctype = 0, M.TYPE_COUNT - 1 do
        for action = 0, M.ACTION_COUNT - 1 do
            local key, order = get(action, ctype)
            parts[#parts + 1] = le32(action) .. le32(key or M.NONE) .. le32(order or 0)
        end
    end
    return table.concat(parts)
end

local function liveBinding(action, ctype)
    local slot = actions[action].keys[ctype]
    return slot.key, slot.order
end

--- Write bindings back into gta_sa.set: only the binding records. The file must
--- exist and parse, since the video/audio tail is CMenuManager's (so
--- SaveSettings 0x57C660 is not called either). The version dword is kept.
---@param path string|nil defaults to settingsPath()
---@param get function|nil (action, ctype) -> key, order; defaults to live memory
---@return boolean ok
---@return string|nil err
function M.writeSettings(path, get)
    path = path or M.settingsPath()
    if not path then return false, 'no settings path' end

    local file, ferr = io.open(path, 'rb')
    if not file then return false, ferr or ('cannot open ' .. path) end
    local data = file:read('*a')
    file:close()

    local area = M.TYPE_COUNT * M.ACTION_COUNT * 12
    if not data or #data < 4 + area then
        return false, 'existing file is too short to patch'
    end
    if dword(data, 0) < M.FILE_VERSION then
        return false, 'existing file is an older settings version'
    end

    local blob = M.encodeBindings(get or liveBinding)
    if #blob ~= area then return false, 'encoded the wrong number of records' end

    local rebuilt = data:sub(1, 4) .. blob .. data:sub(5 + area)
    if #rebuilt ~= #data then return false, 'rebuilt file changed length' end

    local out, oerr = io.open(path, 'wb')
    if not out then return false, oerr or ('cannot write ' .. path) end
    out:write(rebuilt)
    out:close()
    return true
end


return M
