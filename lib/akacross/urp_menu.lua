--[[
    akacross.urp_menu - is Unity RP's ESC menu up?

    URP's launcher injects urp-client.dll, which replaces GTA's pause menu
    with its own ESC menu, drawn over the game. While it is open GTA's pause
    menu is not (isPauseMenuActive() stays false), the keyboard and mouse
    go to the menu and the Windows pointer is free, so the runtime treats it
    like the pause menu: akacross.window hides every window, the overlay host
    its text, and checkChatDialogScoreboardConsolePause counts it as `pause`.

    urp-client.dll's API (URP_ApiVersion 1): int URP_MenuOpen(void), 0 or 1.
    Builds before it (1.2.29, 1.2.31) export `bool menu::open()` instead
    (_ZN4menu4openEv). Both are cdecl, no arguments. No urp-client, or
    neither export: never open.
]]

local M = { _VERSION = '0.2.0' }

M.MODULE = 'urp-client.dll'
M.EXPORTS = {'URP_MenuOpen', '_ZN4menu4openEv'}   -- the first one found is used

-- new(env) -> a detector with :open(). env.module() -> handle or nil,
-- env.export(handle, name) -> function() -> number, or nil; env.clock(),
-- env.log(text). An unloaded module is looked for once a second; a loaded one
-- without either export is not looked at again.
function M.new(env)
    local d = {call = nil, failed = false, nextLook = -math.huge}
    function d:open()
        local call = self.call
        if call then return call() ~= 0 end
        if self.failed then return false end
        local now = env.clock()
        if now < self.nextLook then return false end
        self.nextLook = now + 1
        local h = env.module()
        if not h then return false end
        for _, name in ipairs(M.EXPORTS) do
            call = env.export(h, name)
            if call then break end
        end
        if not call then
            self.failed = true
            env.log(('%s is loaded but has none of %s: mods will not hide under its ESC menu')
                :format(M.MODULE, table.concat(M.EXPORTS, ', ')))
            return false
        end
        self.call = call
        return call() ~= 0
    end
    return d
end

local default
local function defaultDetector()
    local ok, ffi = pcall(require, 'ffi')
    if not ok then return nil end
    pcall(ffi.cdef, 'void* GetModuleHandleA(const char* name);')
    pcall(ffi.cdef, 'void* GetProcAddress(void* module, const char* name);')
    local okC, getModule, getProc = pcall(function() return ffi.C.GetModuleHandleA, ffi.C.GetProcAddress end)
    if not okC then return nil end   -- not Windows (moondev, the host tests)
    local fnType = ffi.typeof('int (*)(void)')   -- both return their flag zero-extended in eax
    return M.new({
        module = function()
            local h = getModule(M.MODULE)
            if h == nil then return nil end
            return h
        end,
        export = function(h, name)
            local p = getProc(h, name)
            if p == nil then return nil end
            local fn = ffi.cast(fnType, p)
            return function() return fn() end
        end,
        clock = os.clock,
        log = function(text) print('[akacross.urp_menu] ' .. text) end,
    })
end

--- open() -> true while URP's ESC menu is up. False without urp-client.
function M.open()
    if default == nil then default = defaultDetector() or false end
    if not default then return false end
    return default:open()
end

return M
