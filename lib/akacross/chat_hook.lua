-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.chat_hook - the one place samp.dll shows a server chat line.

    Scripts do not get an incoming RPC in load order, so the chat gate cannot
    settle a line in onReceiveRpc. SA-MP's own RPC 93 handler (ScrClientMessage)
    runs after every script and adds the line (R5 addresses; others in
    M.BUILDS):

        handler 0xEF90: BitStream(input, bits/8 + 1); Read colour (32 bits);
        Read length (32 bits); if length > 255 skip; Read text into a 256-byte
        zeroed stack buffer; buffer[length] = 0;
        0xF04C: call 0x68170  ; CChat::AddClientMessage(this = pChat, colour, text)

    That relative E8 call is re-pointed at a stub that asks a callback first:

        stub:  push ecx                  ; keep `this`
               lea  eax, [esp+8]         ; &colour (thiscall: ret, colour, text)
               push dword [esp+0xC]      ; text
               push eax                  ; &colour
               mov  eax, <callback>
               call eax                  ; int cdecl cb(uint32_t *colour, char *text)
               add  esp, 8
               pop  ecx
               test eax, eax
               jz   drop
               push <AddClientMessage>   ; show: the original, same stack and ecx
               ret
        drop:  ret 8                     ; hide: thiscall cleans its two args

    The callback may rewrite the colour in place and the text in the buffer
    (255 bytes and a terminator). Only verified builds are patched, and only
    while the call still targets the original (another hook first: stand
    down). No hook means the gate's clients hide lines themselves.
]]
local M = {_VERSION = '0.2.1'}

-- Per samp.dll build, RVAs from the image base, each checked against its DLL
-- (2026-10-10): the same handler in all four, so one stub serves. R1 registers
-- it inside its protector's code but the handler is byte for byte the same.
-- Builds are told apart by entry point.
local HANDLER_PROLOGUE = '\x55\x8B\xEC\x83\xE4\xF8\x6A\xFF' -- push ebp / mov ebp,esp / and esp,-8 / push -1
M.BUILDS = {
    {
        name = '0.3.7-R5',
        entry = 0xCBC90,          -- AddressOfEntryPoint, how sigscan tells builds apart
        handler = 0xEF90,         -- ScrClientMessage
        handlerBytes = HANDLER_PROLOGUE,
        site = 0xF04C,            -- call CChat::AddClientMessage
        target = 0x68170,         -- CChat::AddClientMessage (pChat at 0x26EB80)
    },
    {
        name = '0.3.7-R1',
        entry = 0x31DF13,
        handler = 0xC050,
        handlerBytes = HANDLER_PROLOGUE,
        site = 0xC10C,
        target = 0x645A0,         -- pChat at 0x21A0E4
    },
    {
        name = '0.3.7-R3-1',
        entry = 0xCC4D0,
        handler = 0xEC50,
        handlerBytes = HANDLER_PROLOGUE,
        site = 0xED0C,
        target = 0x679F0,         -- pChat at 0x26E8C8
    },
    {
        name = '0.3.DL-R1',
        entry = 0xFDB60,
        handler = 0xEE60,
        handlerBytes = HANDLER_PROLOGUE,
        site = 0xEF1C,
        target = 0x67BE0,         -- pChat at 0x2ACA10
    },
}

M.STUB_CALLBACK_AT = 11 -- offset of the callback address in the stub (mov eax, imm32)
M.STUB_ORIGINAL_AT = 26 -- offset of AddClientMessage in the stub (push imm32)

local function le32(v)
    v = v % 0x100000000
    return string.char(v % 256, math.floor(v / 256) % 256,
        math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256)
end
M.le32 = le32

--- The stub's bytes for a callback and the original function's address.
function M.stub(callback, original)
    return table.concat{
        '\x51',                 -- push ecx
        '\x8D\x44\x24\x08',     -- lea eax, [esp+8]
        '\xFF\x74\x24\x0C',     -- push dword [esp+0xC]
        '\x50',                 -- push eax
        '\xB8', le32(callback), -- mov eax, callback
        '\xFF\xD0',             -- call eax
        '\x83\xC4\x08',         -- add esp, 8
        '\x59',                 -- pop ecx
        '\x85\xC0',             -- test eax, eax
        '\x74\x06',             -- jz drop
        '\x68', le32(original), -- push original
        '\xC3',                 -- ret
        '\xC2\x08\x00',         -- drop: ret 8
    }
end

-- find(mem, base) -> build, site, target | nil, reason. `mem` reads the live
-- image (byte, u32): the build by entry point, then its handler bytes and an E8
-- call at the site that still targets the original.
function M.find(mem, base)
    if not base or base == 0 then return nil, 'samp.dll is not loaded' end
    local nt = base + mem.u32(base + 0x3C)
    local entry = mem.u32(nt + 0x28)
    for _, build in ipairs(M.BUILDS) do
        if entry == build.entry then
            for i = 1, #build.handlerBytes do
                if mem.byte(base + build.handler + i - 1) ~= build.handlerBytes:byte(i) then
                    return nil, build.name .. ': the chat handler is not the one checked'
                end
            end
            local site = base + build.site
            if mem.byte(site) ~= 0xE8 then
                return nil, build.name .. ': the chat call is already patched'
            end
            local rel = mem.u32(site + 1)
            if rel >= 0x80000000 then rel = rel - 0x100000000 end
            local target = (site + 5 + rel) % 0x100000000
            if target ~= base + build.target then
                return nil, build.name .. ': the chat call is hooked by something else'
            end
            return build, site, target
        end
    end
    return nil, ('samp.dll build not supported (entry point 0x%X)'):format(entry)
end

--- The rel32 of a call at `site` to `dest`.
function M.rel32(site, dest)
    return (dest - (site + 5)) % 0x100000000
end

-- ---------------------------------------------------------------- install
local installed

--[[
    install(onLine) -> true | nil, reason
    onLine(color, text) -> 'drop' | newColor, newText | nil (show as is);
    color is samp.events' signed int32. It runs inside samp.dll's handler:
    never yield; an error shows the line. uninstall() before the caller's
    state closes.
]]
function M.install(onLine)
    if installed then return true end
    local ok, ffi = pcall(require, 'ffi')
    if not ok then return nil, 'no ffi' end
    -- One cdef each: one this state already has must not take the rest down.
    for _, decl in ipairs{
        'void* GetModuleHandleA(const char* name);',
        'void* VirtualAlloc(void* addr, size_t size, uint32_t type, uint32_t protect);',
        'int VirtualFree(void* addr, size_t size, uint32_t type);',
        'int VirtualProtect(void* addr, size_t size, uint32_t protect, uint32_t* old);',
        'void* GetCurrentProcess(void);',
        'int FlushInstructionCache(void* process, const void* addr, size_t size);',
    } do pcall(ffi.cdef, decl) end
    local k32 = ffi.C
    local base = tonumber(ffi.cast('uintptr_t', k32.GetModuleHandleA('samp.dll')))
    local mem = {
        byte = function(a) return ffi.cast('uint8_t*', a)[0] end,
        u32 = function(a) return tonumber(ffi.cast('uint32_t*', a)[0]) end,
    }
    local build, site, target = M.find(mem, base)
    if not build then return nil, site end

    local callback = ffi.cast('int(__cdecl*)(uint32_t*, char*)', function(colorPtr, textPtr)
        local okLine, result = pcall(function()
            local color = tonumber(colorPtr[0])
            if color >= 0x80000000 then color = color - 0x100000000 end
            local verdict, newText = onLine(color, ffi.string(textPtr))
            if verdict == 'drop' then return 0 end
            if type(verdict) == 'number' and type(newText) == 'string' then
                colorPtr[0] = verdict % 0x100000000
                ffi.copy(textPtr, newText:sub(1, 255)) -- + terminator: fits the 256-byte buffer
            end
            return 1
        end)
        if okLine then return result end
        return 1 -- any error shows the line: never lose a line to the gate
    end)
    local bytes = M.stub(tonumber(ffi.cast('uintptr_t', callback)), target)
    local stub = k32.VirtualAlloc(nil, #bytes, 0x3000, 0x40) -- MEM_COMMIT|RESERVE, PAGE_EXECUTE_READWRITE
    if stub == nil then callback:free(); return nil, 'VirtualAlloc failed' end
    ffi.copy(stub, bytes, #bytes)
    local stubAddr = tonumber(ffi.cast('uintptr_t', stub))

    local old = ffi.new('uint32_t[1]')
    if k32.VirtualProtect(ffi.cast('void*', site), 5, 0x40, old) == 0 then
        k32.VirtualFree(stub, 0, 0x8000); callback:free()
        return nil, 'VirtualProtect failed'
    end
    local original = mem.u32(site + 1)
    ffi.cast('uint32_t*', site + 1)[0] = M.rel32(site, stubAddr)
    k32.VirtualProtect(ffi.cast('void*', site), 5, old[0], old)
    k32.FlushInstructionCache(k32.GetCurrentProcess(), ffi.cast('void*', site), 5)

    installed = {ffi = ffi, k32 = k32, site = site, original = original,
        stub = stub, callback = callback, build = build.name}
    return true
end

--- Put the original call back and free the stub and callback. Idempotent.
function M.uninstall()
    local h = installed
    if not h then return end
    installed = nil
    local ffi, k32 = h.ffi, h.k32
    local old = ffi.new('uint32_t[1]')
    if k32.VirtualProtect(ffi.cast('void*', h.site), 5, 0x40, old) ~= 0 then
        ffi.cast('uint32_t*', h.site + 1)[0] = h.original
        k32.VirtualProtect(ffi.cast('void*', h.site), 5, old[0], old)
        k32.FlushInstructionCache(k32.GetCurrentProcess(), ffi.cast('void*', h.site), 5)
        -- Only once the call no longer reaches them.
        k32.VirtualFree(h.stub, 0, 0x8000)
        h.callback:free()
    end
    -- Unprotect failed: the stub and callback stay alive (calling freed memory
    -- would crash the game).
end

function M.installed() return installed and installed.build or nil end

return M
