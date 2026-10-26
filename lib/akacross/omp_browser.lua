--[[
    akacross.omp_browser - is open.mp's in-game server browser up?

    omp-client.dll opens a server browser on F9 (the launcher's window, copied
    into the game and drawn with its own ImGui, before MoonLoader draws). It
    takes the screen and input like the pause menu, so the runtime stands
    down: akacross.window hides every window, the overlay host its text, and
    checkChatDialogScoreboardConsolePause treats it as the scoreboard.

    The state is one byte, toggled by omp-client's window procedure on F9:

        cmp  <message>, WM_KEYDOWN
        jne  ...
        83 ?? 78              cmp  <key>, VK_F9
        75 ??                 jne  ...
        80 3D [flag] 00       cmp  byte [flag], 0
        0F 94 C0              sete al          ; the toggle's argument

    Found by the last four instructions; registers and the WM_KEYDOWN compare
    vary by build (omp-client 0.2.2: edi/ebx, flag at base+0x1D1690; launcher
    v1.7's: [ebp+0Ch]/edi, flag at base+0x1DBD00). No omp-client, or no
    match: never open.
]]

local bit = require('bit')

local M = { _VERSION = '0.1.2' }

M.PATTERN = '83 ?? 78 75 ?? 80 3D ?? ?? ?? ?? 00 0F 94 C0'
M.FLAG_AT = 7    -- the flag's address, in the pattern's `cmp byte [flag], 0`
M.MODULE = 'omp-client.dll'

local pattern = {}
for byte in M.PATTERN:gmatch('%S+') do
    pattern[#pattern + 1] = byte == '??' and -1 or tonumber(byte, 16)
end

-- find(mem, base) -> flag address | nil, reason. `mem` reads the loaded module
-- (byte, u32); every match in its executable sections must name the same byte,
-- inside the image.
function M.find(mem, base)
    if mem.byte(base) ~= 0x4D or mem.byte(base + 1) ~= 0x5A then return nil, 'not a PE image' end
    local nt = base + mem.u32(base + 0x3C)
    if mem.u32(nt) ~= 0x4550 then return nil, 'not a PE image' end
    local sections = mem.byte(nt + 6) + mem.byte(nt + 7) * 256
    local optional = mem.byte(nt + 20) + mem.byte(nt + 21) * 256
    local imageSize = mem.u32(nt + 24 + 56)
    local first, n = pattern[1], #pattern
    local flag, matches = nil, 0
    for i = 0, sections - 1 do
        local s = nt + 24 + optional + i * 40
        local size, rva, characteristics = mem.u32(s + 8), mem.u32(s + 12), mem.u32(s + 36)
        if bit.band(characteristics, 0x20000000) ~= 0 then   -- IMAGE_SCN_MEM_EXECUTE
            local from = base + rva
            for a = from, from + size - n do
                if mem.byte(a) == first then
                    local j = 2
                    while j <= n and (pattern[j] < 0 or mem.byte(a + j - 1) == pattern[j]) do j = j + 1 end
                    if j > n then
                        local at = mem.u32(a + M.FLAG_AT)
                        if flag and at ~= flag then return nil, 'the pattern names two different bytes' end
                        flag, matches = at, matches + 1
                    end
                end
            end
        end
    end
    if not flag then return nil, 'no F9 check in its code' end
    if flag < base or flag >= base + imageSize then return nil, 'the byte it names is outside the module' end
    return flag, matches
end

-- new(env) -> a detector with :open(). env.module() -> base or nil, env.mem,
-- env.clock(), env.log(text); M.open is built on ffi. An unloaded module is
-- looked for once a second; a loaded one without a match is not rescanned.
function M.new(env)
    local d = {flag = nil, failed = nil, nextLook = -math.huge}
    function d:open()
        local flag = self.flag
        if flag then return env.mem.byte(flag) ~= 0 end
        if self.failed then return false end
        local now = env.clock()
        if now < self.nextLook then return false end
        self.nextLook = now + 1
        local base = env.module()
        if not base then return false end
        local found, why = M.find(env.mem, base)
        if not found then
            self.failed = why
            env.log(('%s is loaded but its browser flag was not found (%s): mods will not hide under its browser')
                :format(M.MODULE, why))
            return false
        end
        self.flag = found
        return env.mem.byte(found) ~= 0
    end
    return d
end

local default
local function defaultDetector()
    local ok, ffi = pcall(require, 'ffi')
    if not ok then return nil end
    pcall(ffi.cdef, 'void* GetModuleHandleA(const char* name);')
    local okC, getModule = pcall(function() return ffi.C.GetModuleHandleA end)
    if not okC then return nil end   -- not Windows (moondev, the host tests)
    return M.new({
        module = function()
            local h = getModule(M.MODULE)
            if h == nil then return nil end
            return tonumber(ffi.cast('uintptr_t', h))
        end,
        mem = {
            byte = function(a) return ffi.cast('const uint8_t*', a)[0] end,
            u32 = function(a) return tonumber(ffi.cast('const uint32_t*', a)[0]) end,
        },
        clock = os.clock,
        log = function(text) print('[akacross.omp_browser] ' .. text) end,
    })
end

--- open() -> true while omp-client's browser is up. False without omp-client.
function M.open()
    if default == nil then default = defaultDetector() or false end
    if not default then return false end
    return default:open()
end

return M
