--[[
    akacross.core - lib/akacross/core.dll, the runtime's native core (source
    and build in lib/akacross/native, tests in test/core_dll_test.sh).

    load() -> the DLL's functions, or nil and why (not Windows, file missing).
    Every script that loads it shares one copy: the DLL is never unloaded,
    and its hooks and state live there, not in any Lua state.
]]
local M = { _VERSION = '0.1.5' }
-- lib or lib64 (akacross.platform; an install without it is 32-bit)
local LIB do
    local ok, p = pcall(require, 'akacross.platform')
    LIB = ok and type(p) == 'table' and p.LIB or 'lib'
end
-- shipped with every mod that loads this module (test/manifest.lua)
local SHIPS = {'akacross/core.dll'}

M.DECLS = [[
void* AkMerge(void* const* frames, int n, int* refused);
uintptr_t AkMerge_addr(void* const* frames, int n, int* refused) __asm__("AkMerge");
int AkCounted(const void* drawData);
uintptr_t AkMerge192(void* const* frames, int n, int* refused, int countAt4);
int AkRender(void* backend, const void* drawData);
void AkRender_Reset(void);
int AkRender_Stats(unsigned* drawn, unsigned* declined);
int AkFrame_Install(uintptr_t site, void* render, void* getCtx, void* setCtx, void* backend, void* context);
void AkFrame_Clear(void);
void AkFrame_Uninstall(void);
int AkFrame_Submit(void* const* frames, int n, int* refused);
int AkFrame_Install192(uintptr_t site, void* render, void* getCtx, void* setCtx, void* context);
int AkFrame_Submit192(void* const* frames, int n, int* refused, int countAt4);
void AkFrame_Stats(unsigned* drawn, unsigned* held, int* installed);
int AkChat_Install(uintptr_t base);
const char* AkChat_Build(void);
void AkChat_Uninstall(void);
int AkChat_Mark(uint32_t color, const char* text, int replace, uint32_t newColor, const char* newText);
void AkChat_Stats(uint32_t* out);
int AkChat_LastMiss(uint32_t* markColor, char* markText, uint32_t* lineColor, char* lineText, int cap);
]]

-- AkChat_Install's answers.
M.CHAT_PROBLEMS = {
    'samp.dll is not loaded', 'samp.dll build not supported', 'the chat handler is not the one checked',
    'the chat call is already patched', 'the chat call is hooked by something else', 'could not write the hook',
}

local lib, why = nil, nil
function M.load()
    if lib then return lib end
    if why then return nil, why end
    local okF, ffi = pcall(require, 'ffi')
    if not okF or ffi.os ~= 'Windows' or type(getWorkingDirectory) ~= 'function' then
        why = 'not in the game'
        return nil, why
    end
    -- core.dll hooks 32-bit gta_sa.exe/samp.dll (DX9, the chat): there is no
    -- 64-bit build, and its callers fall back as they do without it
    if LIB ~= 'lib' then
        why = 'core.dll is 32-bit only'
        return nil, why
    end
    pcall(ffi.cdef, M.DECLS)
    local ok, loaded = pcall(ffi.load, getWorkingDirectory() .. '\\' .. LIB .. '\\akacross\\core.dll')
    if not ok then why = tostring(loaded); return nil, why end
    lib = loaded
    return lib
end

return M
