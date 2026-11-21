-- Names the Windows runtime a mimgui DLL could not load without, and tells the
-- player once per game launch where to get it.
local M = {_VERSION = '0.1.0'}

M.URLS = {
    vcredist = 'https://github.com/abbodi1406/vcredist/releases/',
    directx = 'https://download.microsoft.com/download/1/7/1/1718ccc4-6315-4d8e-9543-8e28a4e18c4c/dxwebsetup.exe',
}

-- The cimgui DLLs' imports that Windows does not ship.
M.RUNTIMES = {
    {dll = 'd3dx9_43.dll', kind = 'directx', name = 'DirectX End-User Runtime (d3dx9_43.dll)'},
    {dll = 'vcruntime140.dll', kind = 'vcredist', name = 'Visual C++ 2015-2022 Redistributable x86 (vcruntime140.dll)'},
    {dll = 'api-ms-win-crt-runtime-l1-1-0.dll', kind = 'vcredist', name = 'Universal C Runtime (api-ms-win-crt-*.dll)'},
}

-- Shared by every Lua state in the game process.
local ENV_VAR = 'AKACROSS_MIMGUI_PREREQS'
local COLOR = 0xAA3333

local kernel
local function win()
    if kernel ~= nil then return kernel or nil end
    local ok, ffi = pcall(require, 'ffi')
    if not ok then kernel = false return nil end
    for _, decl in ipairs({
        'void * __stdcall GetModuleHandleA(const char *name);',
        'void * __stdcall LoadLibraryExA(const char *name, void *file, unsigned long flags);',
        'int __stdcall FreeLibrary(void *module);',
        'int __stdcall SetEnvironmentVariableA(const char *name, const char *value);',
        'unsigned long __stdcall GetEnvironmentVariableA(const char *name, char *buf, unsigned long size);',
        'void * __stdcall ShellExecuteA(void *hwnd, const char *op, const char *file, const char *params, const char *dir, int show);',
    }) do pcall(ffi.cdef, decl) end
    local okShell, shell = pcall(ffi.load, 'shell32')
    local okK = pcall(function() return ffi.C.LoadLibraryExA end)
    kernel = okK and {ffi = ffi, C = ffi.C, shell = okShell and shell or nil} or false
    return kernel or nil
end

local function present(dll)
    local k = win()
    if not k then return true end
    if k.C.GetModuleHandleA(dll) ~= nil then return true end
    local h = k.C.LoadLibraryExA(dll, nil, 0)
    if h == nil then return false end
    k.C.FreeLibrary(h)
    return true
end

local function fileExists(path)
    if doesFileExist then return doesFileExist(path) end
    local f = io.open(path, 'rb')
    if f then f:close() return true end
    return false
end

--- Explains a failed load of `dllPath` (without `.dll`); nil when `err` is
--- some other failure. `probe(dll)` and `exists(path)` are for tests.
function M.diagnose(err, dllPath, probe, exists)
    err = tostring(err)
    if not err:find('cannot load module', 1, true) then return nil end
    local result = {missing = {}, kinds = {}}
    if not (exists or fileExists)(dllPath .. '.dll') then
        result.fileMissing = true
        result.text = 'the file ' .. dllPath .. '.dll is missing (reinstall the mod; antivirus may have removed it)'
        return result
    end
    for _, r in ipairs(M.RUNTIMES) do
        if not (probe or present)(r.dll) then
            result.missing[#result.missing + 1] = r
            result.kinds[r.kind] = true
        end
    end
    if #result.missing == 0 then return nil end
    local names = {}
    for i, r in ipairs(result.missing) do names[i] = r.name end
    result.text = 'Windows is missing ' .. table.concat(names, ', ')
    return result
end

-- The URLs to open, in a fixed order.
function M.urls(result)
    local list = {}
    if result.kinds.vcredist then list[#list + 1] = M.URLS.vcredist end
    if result.kinds.directx then list[#list + 1] = M.URLS.directx end
    return list
end

local function claim()
    local k = win()
    if not k then return true end
    local buf = k.ffi.new('char[4]')
    if k.C.GetEnvironmentVariableA(ENV_VAR, buf, 4) > 0 then return false end
    k.C.SetEnvironmentVariableA(ENV_VAR, '1')
    return true
end

local function open(url)
    local k = win()
    if k and k.shell then pcall(k.shell.ShellExecuteA, nil, 'open', url, nil, nil, 1) end
end

local function show(result)
    if not claim() then return end
    local lines = {'[akacross] Menus cannot load: ' .. result.text .. '.'}
    if not result.fileMissing then
        if result.kinds.vcredist then
            lines[#lines + 1] = '[akacross] Install VisualCppRedist_AIO_x86_x64.exe from github.com/abbodi1406/vcredist/releases'
        end
        if result.kinds.directx then
            lines[#lines + 1] = '[akacross] Install the DirectX runtime: dxwebsetup.exe (download.microsoft.com)'
        end
        lines[#lines + 1] = '[akacross] The download pages are opening in your browser. Restart the game after installing.'
    end
    for _, line in ipairs(lines) do print(line) end
    if not result.fileMissing then
        for _, url in ipairs(M.urls(result)) do open(url) end
    end
    if isSampLoaded and isSampLoaded() then
        for _, line in ipairs(lines) do sampAddChatMessage(line, COLOR) end
    end
end

--- Shows the notice once SA-MP's chat is up, once per game process.
function M.notify(result)
    if not result or not lua_thread then return end
    -- lua_thread unrefs through its creator; the body keeps it alive.
    local creator = coroutine.running()
    pcall(lua_thread.create, function()
        local _ = creator
        if isSampLoaded and isSampLoaded() then
            while not isSampAvailable() do wait(100) end
            wait(1000)
        end
        show(result)
    end)
end

return M
