--[[
    akacross.controls_ui - the game's own key bindings (akacross.controls),
    editable without the pause menu. Not akacross.keybinds' editor: that one
    edits a mod's VK chords; this edits CControllerConfigManager's single
    RsKeyCodes keys with the game's conflict rules.

        -- inside a settings window
        controlsUI.render()

        -- and in the entry, or a rebind cannot be captured at all
        function onWindowMessage(msg, wparam, lparam)
            if controlsUI.captureMessage(msg, wparam, lparam) then
                consumeWindowMessage(true, false)
            end
        end

    The consumed message never reaches RsKeyboardEventHandler, so binding W
    does not also walk the player forward - except shift: GTATranslateShiftKey
    (0x747CD0) polls GetKeyState, so pressing it while a rebind is armed also
    sprints. It is still bindable (akacross.controls.keyFromMessage resolves
    it), and the panel says so.

    State is per Lua state; the game's bindings are shared, so a rebind in one
    mod shows in another next frame. Sections (On Foot / In Vehicle / Common)
    are navigated in a fixed strip with the toolbar and headings outside the
    scrolling child. Mouse bindings are shown read-only (keyboard capture
    only). Row markers compare against the session snapshot and flag keys
    shared across action types without calling a legal overlap an error.
]]

local M = { _VERSION = '0.3.2' }

local ffi         = require('ffi')
local imgui       = require('akacross.mimgui')
local scaleM      = require('akacross.scale')
local imgui_funcs = require('akacross.imgui_funcs')
local style       = require('akacross.style')
local controls    = require('akacross.controls')

local new = imgui.new
local A, T = controls.ACTION, controls.TYPE

-- Human labels (ACTION_NAME is the enum spelling).
local LABEL = {
    [A.PED_FIRE_WEAPON] = 'Fire',
    [A.PED_FIRE_WEAPON_ALT] = 'Fire (alternate)',
    [A.PED_CYCLE_WEAPON_RIGHT] = 'Next weapon',
    [A.PED_CYCLE_WEAPON_LEFT] = 'Previous weapon',
    [A.GO_FORWARD] = 'Move forward',
    [A.GO_BACK] = 'Move back',
    [A.GO_LEFT] = 'Move left',
    [A.GO_RIGHT] = 'Move right',
    [A.PED_SNIPER_ZOOM_IN] = 'Zoom in',
    [A.PED_SNIPER_ZOOM_OUT] = 'Zoom out',
    [A.VEHICLE_ENTER_EXIT] = 'Enter / exit vehicle',
    [A.CAMERA_CHANGE_VIEW_ALL_SITUATIONS] = 'Change camera view',
    [A.PED_JUMPING] = 'Jump',
    [A.PED_SPRINT] = 'Sprint',
    [A.PED_LOOKBEHIND] = 'Look behind',
    [A.PED_DUCK] = 'Crouch',
    [A.PED_ANSWER_PHONE] = 'Action / answer phone',
    [A.PED_WALK] = 'Walk',
    [A.VEHICLE_FIRE_WEAPON] = 'Vehicle fire',
    [A.VEHICLE_FIRE_WEAPON_ALT] = 'Vehicle fire (alternate)',
    [A.VEHICLE_STEERLEFT] = 'Steer left',
    [A.VEHICLE_STEERRIGHT] = 'Steer right',
    [A.VEHICLE_STEERUP] = 'Steer up',
    [A.VEHICLE_STEERDOWN] = 'Steer down',
    [A.VEHICLE_ACCELERATE] = 'Accelerate',
    [A.VEHICLE_BRAKE] = 'Brake / reverse',
    [A.VEHICLE_RADIO_STATION_UP] = 'Next radio station',
    [A.VEHICLE_RADIO_STATION_DOWN] = 'Previous radio station',
    [A.VEHICLE_RADIO_TRACK_SKIP] = 'Skip radio track',
    [A.VEHICLE_HORN] = 'Horn',
    [A.TOGGLE_SUBMISSIONS] = 'Toggle submission',
    [A.VEHICLE_HANDBRAKE] = 'Handbrake',
    [A.PED_1RST_PERSON_LOOK_LEFT] = 'Look left (first person)',
    [A.PED_1RST_PERSON_LOOK_RIGHT] = 'Look right (first person)',
    [A.VEHICLE_LOOKLEFT] = 'Look left',
    [A.VEHICLE_LOOKRIGHT] = 'Look right',
    [A.VEHICLE_LOOKBEHIND] = 'Look behind (vehicle)',
    [A.VEHICLE_MOUSELOOK] = 'Mouse look',
    [A.VEHICLE_TURRETLEFT] = 'Turret left',
    [A.VEHICLE_TURRETRIGHT] = 'Turret right',
    [A.VEHICLE_TURRETUP] = 'Turret up',
    [A.VEHICLE_TURRETDOWN] = 'Turret down',
    [A.PED_CYCLE_TARGET_LEFT] = 'Previous target',
    [A.PED_CYCLE_TARGET_RIGHT] = 'Next target',
    [A.PED_CENTER_CAMERA_BEHIND_PLAYER] = 'Center camera',
    [A.PED_LOCK_TARGET] = 'Lock target',
    [A.NETWORK_TALK] = 'Talk',
    [A.CONVERSATION_YES] = 'Answer yes',
    [A.CONVERSATION_NO] = 'Answer no',
    [A.GROUP_CONTROL_FWD] = 'Group forward',
    [A.GROUP_CONTROL_BWD] = 'Group back',
    [A.PED_1RST_PERSON_LOOK_UP] = 'Look up (first person)',
    [A.PED_1RST_PERSON_LOOK_DOWN] = 'Look down (first person)',
    [A.TOGGLE_DPAD] = 'Toggle dpad',
    [A.SWITCH_DEBUG_CAM_ON] = 'Debug camera',
    [A.TAKE_SCREEN_SHOT] = 'Screenshot',
    [A.SHOW_MOUSE_POINTER_TOGGLE] = 'Toggle mouse pointer',
    [A.SWITCH_CAM_DEBUG_MENU] = 'Camera debug menu',
}

--[[
    The groups are GetActionType's (0x52F2F0): FIRST_THIRD_PERSON +
    THIRD_PERSON, IN_CAR + IN_CAR_THIRD_PERSON, COMMON_CONTROLS. The two NONE
    actions are left out: NUM_OF_1ST_PERSON_ACTIONS (53) is an enum sentinel
    with a slot nothing reads, and SWITCH_CAM_DEBUG_MENU (58) gets no conflict
    clearing from DeleteMatchingActionInitiators (0x531C90), so binding it
    could leave a key driving two actions.
]]
local GROUPS = {
    {title = 'On Foot', actions = {
        A.PED_FIRE_WEAPON, A.PED_FIRE_WEAPON_ALT,
        A.GO_FORWARD, A.GO_BACK, A.GO_LEFT, A.GO_RIGHT,
        A.PED_JUMPING, A.PED_SPRINT, A.PED_DUCK, A.PED_WALK,
        A.PED_LOOKBEHIND, A.PED_ANSWER_PHONE,
        A.PED_CYCLE_WEAPON_LEFT, A.PED_CYCLE_WEAPON_RIGHT,
        A.PED_LOCK_TARGET, A.PED_CYCLE_TARGET_LEFT, A.PED_CYCLE_TARGET_RIGHT,
        A.PED_SNIPER_ZOOM_IN, A.PED_SNIPER_ZOOM_OUT,
        A.PED_CENTER_CAMERA_BEHIND_PLAYER,
        A.PED_1RST_PERSON_LOOK_LEFT, A.PED_1RST_PERSON_LOOK_RIGHT,
        A.PED_1RST_PERSON_LOOK_UP, A.PED_1RST_PERSON_LOOK_DOWN,
        A.CONVERSATION_YES, A.CONVERSATION_NO,
        A.GROUP_CONTROL_FWD, A.GROUP_CONTROL_BWD,
    }},
    {title = 'In Vehicle', actions = {
        A.VEHICLE_ENTER_EXIT,
        A.VEHICLE_ACCELERATE, A.VEHICLE_BRAKE, A.VEHICLE_HANDBRAKE,
        A.VEHICLE_STEERLEFT, A.VEHICLE_STEERRIGHT,
        A.VEHICLE_STEERUP, A.VEHICLE_STEERDOWN,
        A.VEHICLE_FIRE_WEAPON, A.VEHICLE_FIRE_WEAPON_ALT,
        A.VEHICLE_HORN, A.TOGGLE_SUBMISSIONS,
        A.VEHICLE_LOOKLEFT, A.VEHICLE_LOOKRIGHT, A.VEHICLE_LOOKBEHIND,
        A.VEHICLE_MOUSELOOK,
        A.VEHICLE_TURRETLEFT, A.VEHICLE_TURRETRIGHT,
        A.VEHICLE_TURRETUP, A.VEHICLE_TURRETDOWN,
        A.VEHICLE_RADIO_STATION_UP, A.VEHICLE_RADIO_STATION_DOWN,
        A.VEHICLE_RADIO_TRACK_SKIP,
    }},
    {title = 'Common', actions = {
        A.CAMERA_CHANGE_VIEW_ALL_SITUATIONS, A.NETWORK_TALK,
        A.TAKE_SCREEN_SHOT, A.SHOW_MOUSE_POINTER_TOGGLE,
        A.TOGGLE_DPAD, A.SWITCH_DEBUG_CAM_ON,
    }},
}

-- Exported so a host can pick group titles for opts.groups, or relabel a row.
M.GROUPS = GROUPS
M.LABEL  = LABEL

--[[
    The columns are the game's controller TYPES, not ranks. The pause menu
    draws by rank (m_uiSetOrder), which can differ: a vanilla
    PED_SNIPER_ZOOM_IN is keyboard PGUP (order 2), extra X (order 1). Sorting
    by rank would make a cell jump columns after a rebind.
]]
local COLUMNS = {
    {type = T.KEYBOARD, title = 'Keyboard',
     editable = true,
     tooltip = 'The game\'s first keyboard column.\n' ..
               'Click to rebind, right-click to clear.'},
    {type = T.OPTIONAL_EXTRA_KEY, title = 'Extra key',
     editable = true,
     tooltip = 'The game\'s second keyboard column.\n' ..
               'Click to rebind, right-click to clear.'},
    {type = T.MOUSE, title = 'Mouse', editable = true, mouse = true,
     tooltip = 'The game mouse binding. Click, then press a mouse button or\n' ..
               'turn the wheel. Right-click to clear.'},
}

-- A stable flat view of every displayed cell, for captions, row dirtiness and
-- conflicts without building lookups in the draw loop.
local CELLS, CELL_INDEX, ACTION_SEARCH = {}, {}, {}
do
    for _, group in ipairs(GROUPS) do
        for _, action in ipairs(group.actions) do
            local byColumn = {}
            CELL_INDEX[action] = byColumn
            ACTION_SEARCH[action] = (LABEL[action] or controls.ACTION_NAME[action] or ''):lower()
            for column, col in ipairs(COLUMNS) do
                local index = #CELLS + 1
                CELLS[index] = {
                    action = action, type = col.type, title = col.title,
                    column = column,
                }
                byColumn[column] = index
            end
        end
    end
end

-- Which cell is armed, or nil. {action = n, type = n}
local capturing = nil

-- Held from a mouse capture until the mouse is fully up: the release of that
-- click would otherwise activate the cell under the cursor.
local swallowClicks = false

local COLUMN_BY_TYPE = {}
for _, col in ipairs(COLUMNS) do COLUMN_BY_TYPE[col.type] = col end

-- Mouse capture, at the very top of render(): before any widget, so the armed
-- cell claims the press, and before the scrolling region, so a wheel binding
-- does not scroll the list. (Keyboard capture is in onWindowMessage; the mouse
-- is already taken from the game while this window is open.)
local function pollMouseCapture()
    if swallowClicks and imgui_funcs.mouseAllUp() then swallowClicks = false end
    if not capturing then return end
    local col = COLUMN_BY_TYPE[capturing.type]
    if not (col and col.mouse) then return end

    local button, wheel = imgui_funcs.mouseCapture(true)
    local code
    if button then
        code = controls.mouseCodeFromImGui(button)
    elseif wheel then
        code = controls.mouseCodeFromWheel(wheel)
    end
    if not code then return end

    controls.setKey(capturing.action, code, capturing.type)
    capturing = nil
    swallowClicks = true
end

-- Session baseline, taken on first draw: Revert returns here, not to the
-- game's defaults (InitDefaultControlConfiguration is stolen-bytes patched).
local baseline = nil
local layoutOk = nil     -- result of the one isAvailable() probe
local savedNote = nil    -- transient result line under the buttons

local FILTER_SIZE = 64
local filterBuf

-- Scaled layout, rebuilt on a UI-scale change: no ImVec2 per button per frame
-- (118 buttons).
local LAYOUT = {
    labelW = 0, conflictX = 0, dirtyX = 0, secondaryX = 0, mouseX = 0,
    cardBtn = 0, revertBtn = 0, filterW = 0,
}
local cellSize = imgui.ImVec2(0, 0)
local saveSize = imgui.ImVec2(0, 0)
local revertSize = imgui.ImVec2(0, 0)
local rowsSize = imgui.ImVec2(0, 0)

local function rescale()
    LAYOUT.labelW  = scaleM.f(215)
    LAYOUT.conflictX = scaleM.f(181)
    LAYOUT.dirtyX = scaleM.f(199)
    LAYOUT.secondaryX = scaleM.f(349)
    LAYOUT.mouseX = scaleM.f(483)
    LAYOUT.filterW = scaleM.f(160)
    cellSize.x,   cellSize.y   = scaleM.f(125), 0
    saveSize.x,   saveSize.y   = scaleM.f(150), 0
    revertSize.x, revertSize.y = scaleM.f(90),  0
end
rescale()
if scaleM.onRebuild then scaleM.onRebuild(rescale) end

local function ensureBuffers()
    if filterBuf then return end
    filterBuf = new.char[FILTER_SIZE]()
end

-- The filter text is converted only when InputText reports a change.
local filterNeedle = ''
local function refreshFilter()
    local ok, text = pcall(ffi.string, filterBuf)
    filterNeedle = ok and text and text:lower() or ''
end

-- The card callbacks must return built strings: cached on what decides them.
local cardCache = {key = nil, title = '', status = ''}

local function countBound()
    local n = 0
    for _, group in ipairs(GROUPS) do
        for _, action in ipairs(group.actions) do
            for _, col in ipairs(COLUMNS) do
                if not controls.isUnbound(controls.getKey(action, col.type)) then
                    n = n + 1
                end
            end
        end
    end
    return n
end

--- True when the live bindings differ from the session baseline.
local function isDirty()
    if not baseline then return false end
    for _, col in ipairs(COLUMNS) do
        local column = col.editable and baseline[col.type]
        if column then
            for action = 0, controls.ACTION_COUNT - 1 do
                if controls.getKey(action, col.type) ~= column[action] then
                    return true
                end
            end
        end
    end
    return false
end

local function refreshCard()
    local bound = countBound()
    local dirty = isDirty()
    local key = bound * 2 + (dirty and 1 or 0)
    if cardCache.key == key then return end
    cardCache.key = key
    cardCache.title = ('%d keys bound'):format(bound)
    cardCache.status = dirty
        and 'Changed this session. Live in game now; Save writes gta_sa.set.'
        or 'Matching gta_sa.set.'
end

local function cardTitle()  return cardCache.title end
local function cardStatus() return cardCache.status end
local function cardRight()  return 'CControllerConfigManager' end

-- Built once (a table literal at the call site would be one per frame).
local CARD = {
    title   = cardTitle,
    right   = cardRight,
    status  = cardStatus,
    tooltip = "The game's own key bindings, read straight out of memory.",
}

local function errorTitle() return 'Controls unavailable' end
local function errorRight() return 'Layout check failed' end
local function errorStatus()
    return 'CControllerConfigManager was not recognized; no binding was read or changed.'
end
local ERROR_CARD = {title = errorTitle, right = errorRight, status = errorStatus}

local function emptyTitle() return 'No matching bindings' end
local function emptyRight() return 'Filter' end
local function emptyStatus() return 'Try a different action or key name.' end
local EMPTY_CARD = {title = emptyTitle, right = emptyRight, status = emptyStatus}

local DIRTY_TIP = 'Changed since this panel loaded.'
local liveKeys, cellCaptions, cellSearch = {}, {}, {}
local rowDirty, rowConflict = {}, {}
local conflictParts = {}
local bindingCacheReady = false

-- Refresh the hot-path caches only when a live key changes. Keys are read
-- every frame (another panel may edit them); names and tooltips are not.
local function refreshBindingState()
    local changed = not bindingCacheReady
    for i = 1, #CELLS do
        local cell = CELLS[i]
        local key = controls.getKey(cell.action, cell.type)
        if liveKeys[i] ~= key then changed = true end
        liveKeys[i] = key
    end
    if not changed then return end
    bindingCacheReady = true

    for _, group in ipairs(GROUPS) do
        for _, action in ipairs(group.actions) do
            rowDirty[action] = false
            rowConflict[action] = nil
        end
    end

    for i = 1, #CELLS do
        local cell, key = CELLS[i], liveKeys[i]
        local caption = controls.isUnbound(key) and '---'
            or controls.keyName(key, cell.type)
        cellCaptions[i] = caption
        cellSearch[i] = caption:lower()
        local column = baseline and baseline[cell.type]
        if column and key ~= column[cell.action] then rowDirty[cell.action] = true end
    end

    for i = 1, #CELLS do
        local cell, key = CELLS[i], liveKeys[i]
        if not controls.isUnbound(key) then
            local n = 0
            for j = 1, #CELLS do
                local other = CELLS[j]
                -- Sharing a key is normal (W is GO_FORWARD and
                -- VEHICLE_ACCELERATE); controls.conflicts asks the game's
                -- question: would DeleteMatchingActionInitiators have taken
                -- this key off the other action?
                local sameDomain = (cell.type == T.MOUSE) == (other.type == T.MOUSE)
                if sameDomain and liveKeys[j] == key
                   and controls.conflicts(cell.action, other.action) then
                    n = n + 1
                    conflictParts[n] = cellCaptions[i] .. ' is also bound to '
                        .. LABEL[other.action] .. ' (' .. other.title .. ').'
                end
            end
            if n > 0 then
                local tip = table.concat(conflictParts, '\n', 1, n)
                local old = rowConflict[cell.action]
                rowConflict[cell.action] = old and (old .. '\n' .. tip) or tip
            end
            for j = n + 1, #conflictParts do conflictParts[j] = nil end
        end
    end
end

-- Reused across frames and groups, so filtering costs no allocation.
local rowScratch = {}

--- The caption on one cell's button.
local function matchesFilter(action, needle)
    if needle == '' then return true end
    if ACTION_SEARCH[action]:find(needle, 1, true) then return true end
    local indices = CELL_INDEX[action]
    for i = 1, #COLUMNS do
        if cellSearch[indices[i]]:find(needle, 1, true) then
            return true
        end
    end
    return false
end

-- One row: a label and one button per keyboard column. Ids come from PushIDInt,
-- not a "##" suffix: one default key name is "#", and "#" + "##id" parses as
-- "###id" (an empty label).
-- A linear scan: opts.groups has at most three entries.
local function groupWanted(names, title)
    if not names then return true end
    for _, name in ipairs(names) do
        if name == title then return true end
    end
    return false
end

local EMPTY_OPTS = {}
local activeGroup = 1

local function drawColumnHeaders()
    imgui.TextDisabled('* changed    ! conflicts with another action')
    imgui.TextDisabled('ACTION')
    imgui.SameLine(LAYOUT.labelW)
    imgui.TextDisabled('KEYBOARD')
    imgui.SameLine(LAYOUT.secondaryX)
    imgui.TextDisabled('EXTRA KEY')
    imgui.SameLine(LAYOUT.mouseX)
    imgui.TextDisabled('MOUSE')
    imgui_funcs.CustomTooltip(COLUMNS[3].tooltip)
    imgui.Separator()
end

local function drawRow(action)
    -- imgui.Text is variadic printf: labels go through "%s".
    imgui.Text('%s', LABEL[action] or controls.ACTION_NAME[action])
    local conflict = rowConflict[action]
    if conflict then
        imgui.SameLine(LAYOUT.conflictX)
        style.badge('!', conflict, true)
    end
    if rowDirty[action] then
        imgui.SameLine(LAYOUT.dirtyX)
        style.badge('*', DIRTY_TIP)
    end
    imgui.SameLine(LAYOUT.labelW)

    for i, col in ipairs(COLUMNS) do
        if i == 2 then
            imgui.SameLine()
        elseif i == 3 then
            imgui.SameLine(LAYOUT.mouseX)
        end
        local caption = cellCaptions[CELL_INDEX[action][i]]
        if not col.editable then
            imgui.TextDisabled('%s', caption)
            imgui_funcs.CustomTooltip(col.tooltip)
        else
            local armed = capturing and capturing.action == action
                          and capturing.type == col.type
            imgui.PushIDInt(action * #COLUMNS + i)
            local buttonCaption = armed
                and (col.mouse and 'press a button...' or 'press a key...')
                or caption
            -- swallowClicks: the release of a just-bound click must not
            -- activate the button under the cursor.
            if imgui.Button(buttonCaption, cellSize) and not swallowClicks then
                if armed then
                    capturing = nil
                else
                    capturing = {action = action, type = col.type}
                    imgui_funcs.mouseCaptureReset()
                end
            end
            -- Right-click clears a keyboard cell; the mouse column, where
            -- right-click is bindable, clears with a middle-click.
            local clearClick = col.mouse and 2 or 1
            if imgui.IsItemClicked(clearClick) and not swallowClicks then
                controls.clearKey(action, col.type)
                if armed then capturing = nil end
            end
            imgui_funcs.CustomTooltip(armed
                and (col.mouse
                    and 'Press a mouse button or turn the wheel. ESC cancels.'
                    or 'Press a key to bind it. ESC cancels.')
                or col.tooltip)
            imgui.PopID()
        end
    end
end

--[[
    render(opts)
        opts.showHeader  header controls (default true); false for a host that
                         owns the header and wants just the rows
        opts.showCard    the status card (default true)
        opts.showActions Save and Revert beside the filter (default true);
                         a host with its own footer calls markSaved() / revert()
        opts.groups      restrict to certain group titles, e.g. {'On Foot'}
    Only a diagnostic when the layout probe failed (m_Actions is elsewhere).
]]
function M.render(opts)
    opts = opts or EMPTY_OPTS
    ensureBuffers()

    if layoutOk == nil then layoutOk = controls.isAvailable() end
    if not layoutOk then
        style.section('Game Controls')
        style.card(ERROR_CARD)
        return
    end

    if not baseline then baseline = controls.snapshot() end
    pollMouseCapture()
    refreshBindingState()

    if opts.showHeader ~= false then
        if opts.showCard ~= false then
            refreshCard()
            style.card(CARD)
        end

        if opts.showActions ~= false then
            if imgui.Button('Save to gta_sa.set', saveSize) then
                local ok, err = controls.writeSettings()
                savedNote = ok and 'Saved.' or ('Save failed: ' .. tostring(err))
                if ok then M.markSaved() end
            end
            imgui_funcs.CustomTooltip(
                'Rebinds are live immediately but only in memory. This writes them\n' ..
                'into gta_sa.set so they survive a restart. Only the binding records\n' ..
                'are touched; video and audio settings are left alone.')

            imgui.SameLine()
            if imgui.Button('Revert', revertSize) then M.revert() end
            imgui_funcs.CustomTooltip(
                'Put back the bindings as they were when this panel first drew.\n' ..
                'Does not touch gta_sa.set - press Save afterwards to persist it.')

            imgui.SameLine()
        else
            imgui.AlignTextToFramePadding()
            imgui.TextDisabled('FILTER')
            imgui.SameLine()
        end
        imgui.PushItemWidth(LAYOUT.filterW)
        if imgui.InputTextWithHint('##ctl_filter', 'filter...', filterBuf, FILTER_SIZE) then
            refreshFilter()
        end
        imgui.PopItemWidth()

        -- savedNote can carry an io error, and a path may contain a '%'.
        if savedNote then imgui.TextDisabled('%s', savedNote) end

        if capturing then
            imgui.TextDisabled('Listening. ESC cancels. Note: SHIFT still reaches')
            imgui.TextDisabled('the game while listening - it binds, but it also fires.')
        end
    end

    -- Fixed section navigator (at most 28 rows scroll); a host restricted to
    -- groups keeps the multi-group view.
    if not opts.groups then
        activeGroup = style.tabs(GROUPS, activeGroup)
        local group = GROUPS[activeGroup]
        style.section(group.title)
        drawColumnHeaders()
        local n = 0
        for _, action in ipairs(group.actions) do
            if matchesFilter(action, filterNeedle) then
                n = n + 1
                rowScratch[n] = action
            end
        end
        if imgui.BeginChild('##akaControlsRows', rowsSize, false) then
            if n == 0 then
                style.card(EMPTY_CARD)
            else
                for i = 1, n do drawRow(rowScratch[i]) end
            end
        end
        imgui.EndChild()
        return
    end

    style.section('Bindings')
    drawColumnHeaders()
    if imgui.BeginChild('##akaControlsRows', rowsSize, false) then
        for _, group in ipairs(GROUPS) do
            if groupWanted(opts.groups, group.title) then
                local n = 0
                for _, action in ipairs(group.actions) do
                    if matchesFilter(action, filterNeedle) then
                        n = n + 1
                        rowScratch[n] = action
                    end
                end
                if n > 0 then
                    style.section(group.title)
                    for i = 1, n do drawRow(rowScratch[i]) end
                end
            end
        end
    end
    imgui.EndChild()
end

--- captureMessage(msg, wparam, lparam) -> consumed. From the entry's
--- onWindowMessage. While a cell is armed every key message is taken, up and
--- down, so the game never sees half of a press.
function M.captureMessage(msg, wparam, lparam)
    if not capturing then return false end
    -- WM_KEYDOWN / WM_KEYUP / WM_SYSKEYDOWN / WM_SYSKEYUP
    if msg ~= 256 and msg ~= 257 and msg ~= 260 and msg ~= 261 then return false end
    if msg == 257 or msg == 261 then return true end   -- swallow the release

    -- ESC abandons: a binding on ESC (the pause menu) would be hard to undo.
    if wparam == 27 then
        capturing = nil
        return true
    end

    -- A mouse cell waits for a mouse button; a key code there would read as an
    -- unrelated button, so the press is swallowed.
    local col = COLUMN_BY_TYPE[capturing.type]
    if col and col.mouse then return true end

    local key = controls.keyFromMessage(wparam, lparam)
    if key then
        controls.setKey(capturing.action, key, capturing.type)
        savedNote = nil
        capturing = nil
    end
    return true
end

function M.isCapturing() return capturing ~= nil end

--- True when an editable keyboard binding differs from the session baseline.
function M.isDirty() return isDirty() end

--- Make the live bindings the new session baseline after a host-level save.
function M.markSaved()
    baseline = controls.snapshot()
    savedNote = 'Saved.'
    cardCache.key = nil
    bindingCacheReady = false
end

--- Restore the session baseline. Exposed for hosts with a fixed footer.
function M.revert()
    if not baseline then return false, 'no session baseline' end
    local ok, err = controls.restore(baseline)
    savedNote = ok and 'Reverted to the bindings this window opened with.'
                    or ('Revert failed: ' .. tostring(err))
    capturing = nil
    bindingCacheReady = false
    return ok, err
end

--- Abandon an armed rebind (a window closing under the panel).
function M.cancel() capturing = nil end

--- Forget the session baseline (next draw re-takes it): for a reconnect or a
--- settings reload.
function M.resync()
    baseline = nil
    savedNote = nil
    capturing = nil
    cardCache.key = nil
    bindingCacheReady = false
end

return M
