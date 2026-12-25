--[[
    akacross.pad - direct CPad access via FFI.

    setGameKeyState can only write NewState, but half of GTA's input is edge
    based: BUTTON_IS_PRESSED(b) == NewState.b && !OldState.b, and CPad::Update
    (0x541C40) starts each frame with OldState = NewState. Clearing OldState[b]
    and setting NewState[b] in the same tick reads as "just pressed" every
    frame - the fastest tap the game can observe (setKeyJustDown).

    Layout (gta-reversed: Pad.h, ControllerState.h, Scripts/RunningScript.cpp):

        CPad::Pads              0xB73458   (CPad[2], sizeof(CPad) == 0x134)
        CPad::NewState          +0x000     CControllerState, 0x30 bytes
        CPad::OldState          +0x030
        CPad::Mode              +0x10A
        CPad::DisablePlayerControls +0x10E
        CPad::JustOutOfFrontEnd +0x117

    CControllerState is 24 int16s; eButtonId (opcodes 00E1/00E2,
    setGameKeyState) indexes the first 20 in order (CRunningScript::GetPadState
    0x485B10). A pressed button is 255; the game only tests for non-zero.

    lockMovement() zeroes the movement fields every frame instead of setting
    DisablePlayerControls (lockPlayerControl's single global flag, which also
    blocks the pause menu): look and pause keep working. Mouse buttons live in
    CMouseControllerState (0xB73418) and are cleared too; weapon cycling
    arrives through the wheel before NewState, so the game's
    bDisablePlayerCycleWeapon is set and restored on release.

    lockCameraLook() zeroes the mouse delta and the right stick: the cameras
    (Process_1rstPersonPedOnPC 0x50EB70, Process_Rocket 0x511B50,
    Process_FollowPedWithMouse 0x50F970, Process_FollowCar_SA 0x5245B0) use
    the mouse delta when non-zero, else LookAroundLeftRight/UpDown (0x540BD0,
    0x540CC0). Only the stick branch checks DisablePlayerControls, so
    lockPlayerControl leaves mouse look running.

    Frame order in CGame::Process (0x53BEE0):

        CPad::UpdatePads()      <- fills NewMouseControllerState
        CTheScripts::Process()  <- the script tick lands here
        CWorld::Process()       <- ped tasks read NewState (why sprint works)
        TheCamera.Process()     <- reads the mouse delta

    So both locks run from the script thread (main / wait(0)), never from a
    render callback, which runs after the frame consumed the values.
]]

local ffi = require 'ffi'
local gamePtr = require('akacross.platform').ptr   -- ReSAMP's own CPad on 64-bit, the same layout

local M = { _VERSION = '0.4.3' }

if not pcall(ffi.typeof, 'acp_Pad') then
    ffi.cdef[[
        typedef union {
            struct {
                int16_t LeftStickX;      // 0x00
                int16_t LeftStickY;      // 0x02
                int16_t RightStickX;     // 0x04
                int16_t RightStickY;     // 0x06
                int16_t LeftShoulder1;   // 0x08
                int16_t LeftShoulder2;   // 0x0A
                int16_t RightShoulder1;  // 0x0C
                int16_t RightShoulder2;  // 0x0E
                int16_t DPadUp;          // 0x10
                int16_t DPadDown;        // 0x12
                int16_t DPadLeft;        // 0x14
                int16_t DPadRight;       // 0x16
                int16_t Start;           // 0x18
                int16_t Select;          // 0x1A
                int16_t ButtonSquare;    // 0x1C
                int16_t ButtonTriangle;  // 0x1E
                int16_t ButtonCross;     // 0x20
                int16_t ButtonCircle;    // 0x22
                int16_t ShockButtonL;    // 0x24
                int16_t ShockButtonR;    // 0x26
                int16_t m_bChatIndicated;      // 0x28
                int16_t m_bPedWalk;            // 0x2A
                int16_t m_bVehicleMouseLook;   // 0x2C
                int16_t m_bRadioTrackSkip;     // 0x2E
            };
            int16_t btn[24];
        } acp_ControllerState;

        typedef struct {
            acp_ControllerState NewState;          // 0x000
            acp_ControllerState OldState;          // 0x030
            int16_t  SteeringLeftRightBuffer[10];  // 0x060
            int32_t  DrunkDrivingBufferUsed;       // 0x074
            acp_ControllerState PCTempKeyState;    // 0x078
            acp_ControllerState PCTempJoyState;    // 0x0A8
            acp_ControllerState PCTempMouseState;  // 0x0D8
            char     Phase;                        // 0x108
            int16_t  Mode;                         // 0x10A
            int16_t  ShakeDur;                     // 0x10C
            uint16_t DisablePlayerControls;        // 0x10E
            char     ShakeFreq;                    // 0x110
            char     bHornHistory[5];              // 0x111
            char     iCurrHornHistory;             // 0x116
            char     JustOutOfFrontEnd;            // 0x117
            char     bApplyBrakes;                 // 0x118
            char     bDisablePlayerEnterCar;       // 0x119
            char     bDisablePlayerDuck;           // 0x11A
            char     bDisablePlayerFireWeapon;     // 0x11B
            char     bDisablePlayerFireWeaponWithL1; // 0x11C
            char     bDisablePlayerCycleWeapon;    // 0x11D
            char     bDisablePlayerJump;           // 0x11E
            char     bDisablePlayerDisplayVitalStats; // 0x11F
            uint32_t LastTimeTouched;              // 0x120
            int32_t  AverageWeapon;                // 0x124
            int32_t  AverageEntries;               // 0x128
            float    NoShakeBeforeThis;            // 0x12C
            char     NoShakeFreq;                  // 0x130
            char     _pad131[3];
        } acp_Pad;                                 // 0x134

        typedef struct {
            uint8_t lmb;        // 0x00
            uint8_t rmb;        // 0x01
            uint8_t mmb;        // 0x02
            uint8_t wheelUp;    // 0x03
            uint8_t wheelDown;  // 0x04
            uint8_t bmx1;       // 0x05  side button 1
            uint8_t bmx2;       // 0x06  side button 2
            char    _pad07;
            float   z;          // 0x08  wheel delta
            float   x;          // 0x0C  horizontal delta
            float   y;          // 0x10  vertical delta
        } acp_MouseControllerState;                // 0x14
    ]]
end

assert(ffi.sizeof('acp_ControllerState') == 0x30, 'acp_ControllerState size mismatch')
assert(ffi.sizeof('acp_Pad') == 0x134, 'acp_Pad size mismatch')
assert(ffi.sizeof('acp_MouseControllerState') == 0x14, 'acp_MouseControllerState size mismatch')

-- CPad::Pads, 0xB73458
local pads = gamePtr('acp_Pad*', 0xB73458)

-- CPad::NewMouseControllerState, 0xB73418. One global device, not per pad.
local mouseState = gamePtr('acp_MouseControllerState*', 0xB73418)

-- CPad::UpdateMouse (0x53F3C0) rotates Temp (raw DirectInput, this frame) ->
-- New, New -> Old. New is what everything reads (and what suppression
-- zeroes); deltas in Temp with zeroes in New mean something is eating the
-- mouse.
local mouseTemp = gamePtr('acp_MouseControllerState*', 0xB73404)
local mouseOld  = gamePtr('acp_MouseControllerState*', 0xB7342C)

-- CCamera::m_fMouseAccelVertical (0xB6EC18) and m_fMouseAccelHorzntl
-- (0xB6EC1C), statics. The horizontal one is the Options screen's Mouse
-- Sensitivity (saved to gta_sa.set; akacross.settings maps it): read it
-- freely, write it only through setMouseSensitivity's caveats.
local mouseAccelV = gamePtr('float*', 0xB6EC18)
local mouseAccelH = gamePtr('float*', 0xB6EC1C)

M.MAX_PADS = 2
M.PRESSED  = 255

-- Direction reported by getSniperZoomMode.
M.ZOOM = { OUT = 0, IN = 1 }

-- eButtonId, from Scripts/RunningScript.h. These are the values the 00E1 /
-- 00E2 opcodes and setGameKeyState take.
M.BUTTON = {
    LEFT_STICK_X    = 0,
    LEFT_STICK_Y    = 1,
    RIGHT_STICK_X   = 2,
    RIGHT_STICK_Y   = 3,
    LEFT_SHOULDER1  = 4,
    LEFT_SHOULDER2  = 5,
    RIGHT_SHOULDER1 = 6,
    RIGHT_SHOULDER2 = 7,
    DPAD_UP         = 8,
    DPAD_DOWN       = 9,
    DPAD_LEFT       = 10,
    DPAD_RIGHT      = 11,
    START           = 12,
    SELECT          = 13,
    SQUARE          = 14,
    TRIANGLE        = 15,
    CROSS           = 16,
    CIRCLE          = 17,
    LEFTSHOCK       = 18,
    RIGHTSHOCK      = 19,
}

-- The four CControllerState fields past eButtonId: 00E1/00E2 cannot address
-- them, so the button helpers reject them; reach them through getPad() or the
-- raw index.
M.FIELD = {
    CHAT_INDICATED     = 20,
    PED_WALK           = 21,
    VEHICLE_MOUSE_LOOK = 22,
    RADIO_TRACK_SKIP   = 23,
}

--- CPad::GetPad (0x53FB70): the raw cdata pad.
---@param index number|nil pad index, 0 or 1 (default 0)
---@return ffi.cdata* acp_Pad*
function M.getPad(index)
    index = index or 0
    if index < 0 or index >= M.MAX_PADS then index = 0 end
    return pads + index
end

--- CRunningScript::GetPadState (0x485B10), the 00E2 opcode.
--- Raw NewState read, no control-disable filtering, exactly like the game.
---@param player number player index (pad index)
---@param key number eButtonId
---@return number int16 state
function M.getPadState(player, key)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return 0 end
    return M.getPad(player).NewState.btn[key]
end

--- Previous frame's value of a button (what NewState held at the last pad
--- refresh).
---@param player number player index (pad index)
---@param key number eButtonId
---@return number int16 state
function M.getPadOldState(player, key)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return 0 end
    return M.getPad(player).OldState.btn[key]
end

--- COMMAND_IS_BUTTON_PRESSED (0x00E1). Despite the name this is "is button
--- down", not "just pressed": GetPadState(...) && !GetPad(0)->JustOutOfFrontEnd.
---@param player number player index (pad index)
---@param key number eButtonId
---@return boolean
function M.isButtonPressed(player, key)
    return M.getPadState(player, key) ~= 0 and pads[0].JustOutOfFrontEnd == 0
end

--- BUTTON_IS_PRESSED: down now, up last frame (what the tap counters consume).
---@param player number player index (pad index)
---@param key number eButtonId
---@return boolean
function M.isButtonJustPressed(player, key)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return false end
    local pad = M.getPad(player)
    return pad.NewState.btn[key] ~= 0 and pad.OldState.btn[key] == 0
end

--- setGameKeyState without the opcode round trip: writes NewState only.
---@param key number eButtonId
---@param state number int16 value, 255 for a normal press
---@param padIndex number|nil default 0
function M.setKeyState(key, state, padIndex)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return end
    M.getPad(padIndex).NewState.btn[key] = state
end

--- Force a "just pressed" edge for this frame: NewState set, OldState cleared.
--- Once per frame is one tap per frame, with no released frame between.
---@param key number eButtonId
---@param state number|nil int16 value, default 255
---@param padIndex number|nil default 0
function M.setKeyJustDown(key, state, padIndex)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return end
    local pad = M.getPad(padIndex)
    pad.OldState.btn[key] = 0
    pad.NewState.btn[key] = state or M.PRESSED
end

--- Release a button in both states so nothing reads it as down or as an edge.
---@param key number eButtonId
---@param padIndex number|nil default 0
function M.clearKey(key, padIndex)
    if key < 0 or key > M.BUTTON.RIGHTSHOCK then return end
    local pad = M.getPad(padIndex)
    pad.NewState.btn[key] = 0
    pad.OldState.btn[key] = 0
end

--- CPad::Mode, the control setup the player picked in the options menu.
---@param padIndex number|nil default 0
---@return number
function M.getMode(padIndex)
    return M.getPad(padIndex).Mode
end

--- CPad::DisablePlayerControls (0x10E). Non-zero: GetSprint, GetAccelerate and
--- friends return 0 whatever NewState holds.
---@param padIndex number|nil default 0
---@return boolean
function M.areControlsDisabled(padIndex)
    return M.getPad(padIndex).DisablePlayerControls ~= 0
end

--- Which button CPad::GetSprint (0x5407A0) reads under the current Mode:
--- Cross, or Circle in mode 2. Mode is only ever 0 in SA (CPad::Initialise
--- 0x541D90); the branch is kept because reading it costs one load.
---@param padIndex number|nil default 0
---@return number eButtonId
function M.sprintButton(padIndex)
    return M.getMode(padIndex) == 2 and M.BUTTON.CIRCLE or M.BUTTON.CROSS
end

--- Which button CPad::GetAccelerate (0x5403F0) reads: Cross, or nil in mode 3
--- (the right stick).
---@param padIndex number|nil default 0
---@return number|nil eButtonId
function M.accelerateButton(padIndex)
    if M.getMode(padIndex) == 3 then return nil end
    return M.BUTTON.CROSS
end

-- Sniper zoom is a pair of predicates over NewState:
--
--                          modes 0, 1, 3                mode 2
--     SniperZoomIn    LeftShoulder2  || Square       Triangle
--     SniperZoomOut   RightShoulder2 || Cross        Square
--
-- Both start with the DisablePlayerControls guard and return false above mode
-- 3. Reimplemented, not called: the __thiscall originals return only AL
-- meaningfully, which an int32 ffi read gets wrong.

--- CPad::SniperZoomIn (0x540B30).
---@param padIndex number|nil default 0
---@return boolean
function M.sniperZoomIn(padIndex)
    local pad = M.getPad(padIndex)
    if pad.DisablePlayerControls ~= 0 then return false end
    local mode = pad.Mode
    if mode == 2 then return pad.NewState.ButtonTriangle ~= 0 end
    if mode > 3 or mode < 0 then return false end
    return pad.NewState.LeftShoulder2 ~= 0 or pad.NewState.ButtonSquare ~= 0
end

--- CPad::SniperZoomOut (0x540B80).
---@param padIndex number|nil default 0
---@return boolean
function M.sniperZoomOut(padIndex)
    local pad = M.getPad(padIndex)
    if pad.DisablePlayerControls ~= 0 then return false end
    local mode = pad.Mode
    if mode == 2 then return pad.NewState.ButtonSquare ~= 0 end
    if mode > 3 or mode < 0 then return false end
    return pad.NewState.RightShoulder2 ~= 0 or pad.NewState.ButtonCross ~= 0
end

--- Which way the sniper scope is zoomed this frame, if either. Out wins a tie,
--- as in the game (zoom out is tested first).
---@param padIndex number|nil default 0
---@return boolean zooming
---@return number|nil direction M.ZOOM.OUT or M.ZOOM.IN
function M.getSniperZoomMode(padIndex)
    if M.sniperZoomOut(padIndex) then return true, M.ZOOM.OUT end
    if M.sniperZoomIn(padIndex) then return true, M.ZOOM.IN end
    return false
end

--- CPad::NewMouseControllerState (0xB73418), for callers that want the raw
--- buttons or the frame's x / y / z deltas.
---@return ffi.cdata* acp_MouseControllerState*
function M.getMouse()
    return mouseState
end

--- CPad::TempMouseControllerState (0xB73404): this frame's raw read. Compare
--- with getMouse() to tell an unread mouse from a zeroed delta.
---@return ffi.cdata* acp_MouseControllerState*
function M.getMouseTemp()
    return mouseTemp
end

--- CPad::OldMouseControllerState (0xB7342C), last frame's New.
---@return ffi.cdata* acp_MouseControllerState*
function M.getMouseOld()
    return mouseOld
end

--- Zero the seven mouse buttons for this frame. The x / y / z deltas are left
--- alone, so camera look and the wheel's own movement still register.
function M.clearMouseButtons()
    mouseState.lmb = 0
    mouseState.rmb = 0
    mouseState.mmb = 0
    mouseState.wheelUp = 0
    mouseState.wheelDown = 0
    mouseState.bmx1 = 0
    mouseState.bmx2 = 0
end

-- Every field lockMovement zeroes. Deliberately absent: RIGHT_STICK_X/Y (the
-- camera), START (the pause menu), CHAT_INDICATED and VEHICLE_MOUSE_LOOK.
local B = M.BUTTON
local MOVEMENT_FIELDS = {
    B.LEFT_STICK_X, B.LEFT_STICK_Y,
    B.LEFT_SHOULDER1, B.LEFT_SHOULDER2, B.RIGHT_SHOULDER1, B.RIGHT_SHOULDER2,
    B.DPAD_UP, B.DPAD_DOWN, B.DPAD_LEFT, B.DPAD_RIGHT,
    B.SELECT, B.SQUARE, B.TRIANGLE, B.CROSS, B.CIRCLE,
    B.LEFTSHOCK, B.RIGHTSHOCK,
    M.FIELD.PED_WALK, M.FIELD.RADIO_TRACK_SKIP,
}

-- padIndex -> the pad's own bDisablePlayerCycleWeapon, saved on the frame the
-- lock went on. nil means that pad is not locked.
local savedCycleWeapon = {}

--- Hold the player still: call every frame with `true` (CPad::Update refills
--- NewState), then once with `false`, which restores bDisablePlayerCycleWeapon.
---@param state boolean lock (true) or release (false)
---@param padIndex number|nil default 0
---@return boolean locked whether the lock is on after this call
function M.lockMovement(state, padIndex)
    padIndex = padIndex or 0
    if padIndex < 0 or padIndex >= M.MAX_PADS then padIndex = 0 end
    local pad = pads + padIndex

    if not state then
        local saved = savedCycleWeapon[padIndex]
        if saved then
            pad.bDisablePlayerCycleWeapon = saved
            savedCycleWeapon[padIndex] = nil
        end
        return false
    end

    if savedCycleWeapon[padIndex] == nil then
        savedCycleWeapon[padIndex] = pad.bDisablePlayerCycleWeapon
    end
    -- The wheel reaches the weapon switch ahead of NewState.
    pad.bDisablePlayerCycleWeapon = 1

    local btn = pad.NewState.btn
    for i = 1, #MOVEMENT_FIELDS do
        btn[MOVEMENT_FIELDS[i]] = 0
    end

    -- one mouse for every pad, so this runs whichever pad asked for the lock
    M.clearMouseButtons()
    return true
end

--- Whether lockMovement is currently holding this pad.
---@param padIndex number|nil default 0
---@return boolean
function M.isMovementLocked(padIndex)
    return savedCycleWeapon[padIndex or 0] ~= nil
end

local cameraLookLocked = false

--- Hold the camera still: call every frame with `true`, once with `false`.
--- Zeroes the mouse delta and wheel (the branch DisablePlayerControls does not
--- touch) and the right stick. Nothing persists. On a gamepad run
--- lockMovement too: the left stick can feed LookAround.
---@param state boolean lock (true) or release (false)
---@param padIndex number|nil default 0
---@return boolean locked whether the lock is on after this call
function M.lockCameraLook(state, padIndex)
    if not state then
        cameraLookLocked = false
        return false
    end
    cameraLookLocked = true

    -- CMouseControllerState::m_AmountMoved, what Cam.cpp multiplies by
    -- m_fMouseAccelHorzntl / Vertical
    mouseState.x = 0
    mouseState.y = 0

    -- m_fWheelMoved and the two wheel flags (camera zoom).
    mouseState.z = 0
    mouseState.wheelUp = 0
    mouseState.wheelDown = 0

    local btn = M.getPad(padIndex).NewState.btn
    btn[M.BUTTON.RIGHT_STICK_X] = 0
    btn[M.BUTTON.RIGHT_STICK_Y] = 0
    return true
end

--- Whether lockCameraLook was last called with true.
---@return boolean
function M.isCameraLookLocked()
    return cameraLookLocked
end

--- CCamera::m_fMouseAccelHorzntl / m_fMouseAccelVertical, the options-menu
--- mouse sensitivity. Vanilla horizontal is 0.0025 and the menu clamps it to
--- 1/3200 .. 1/200.
---@return number horizontal, number vertical
function M.getMouseSensitivity()
    return mouseAccelH[0], mouseAccelV[0]
end

--- Write the sensitivity pair. CMenuManager saves the horizontal one to
--- gta_sa.set, so a value held at 0 can replace the player's real setting:
--- prefer lockCameraLook and scaleMouseDelta.
---@param horizontal number
---@param vertical number|nil defaults to horizontal * 0.6, the game's own ratio
function M.setMouseSensitivity(horizontal, vertical)
    mouseAccelH[0] = horizontal
    mouseAccelV[0] = vertical or (horizontal * 0.6)
end

--[[
    Per-frame look multiplier: scales NewMouseControllerState.x/y, which
    TheCamera.Process reads later in the same tick and CPad::UpdateMouse
    overwrites next frame (nothing persists, unlike setMouseSensitivity).
    From the script thread only. mul 1 touches nothing; NaN is ignored.
]]
function M.scaleMouseDelta(mul)
    if type(mul) ~= 'number' or mul ~= mul or mul == 1 then return end
    if mouseState.x ~= 0 then mouseState.x = mouseState.x * mul end
    if mouseState.y ~= 0 then mouseState.y = mouseState.y * mul end
end

--- Release every lock this module took (also on script teardown, so a reload
--- cannot leave bDisablePlayerCycleWeapon on).
function M.shutdown()
    for padIndex in pairs(savedCycleWeapon) do
        M.lockMovement(false, padIndex)
    end
    cameraLookLocked = false
end

-- pcall: addEventHandler does not exist outside MoonLoader.
pcall(addEventHandler, 'onScriptTerminate', function(scr)
    if scr == script.this then M.shutdown() end
end)
pcall(addEventHandler, 'onExitScript', function() M.shutdown() end)

return M
