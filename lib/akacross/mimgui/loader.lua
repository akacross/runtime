local M = {_VERSION = '0.3.0'}
local selected, instance
local okPlatform, platform = pcall(require, 'akacross.platform')
local X64 = okPlatform and type(platform) == 'table' and platform.x64
local builds = {
    ['1.72'] = 'akacross.mimgui.v1_72',
    ['1.92.8'] = 'akacross.mimgui.v1_92_8',
    ['1.93.1'] = 'akacross.mimgui.v1_93_1', -- testing only
}

-- Keep clicks out of a context another script's window covers. Installed
-- around the runtime (the vendored bundles never receive edits); soft, and it
-- never loads a module itself.
local function installGate(dx9, imguiM, version)
    if type(dx9) ~= 'table' or type(imguiM) ~= 'table' then return end
    local okGate, gateM = pcall(require, 'akacross.mimgui.gate')
    if okGate then
        local ok, err = pcall(gateM.install, instance, dx9, imguiM, version)
        if not ok then M.gateError = err end
    else
        M.gateError = gateM
    end
end

-- A DLL that will not load usually lacks a Windows runtime: name it in the
-- error and point the player at the installer.
local function explain(err, version)
    local okP, prereqs = pcall(require, 'akacross.mimgui.prereqs')
    if not okP or not getWorkingDirectory then return err end
    local dir = 'v' .. version:gsub('%.', '_')
    local libDir = okPlatform and type(platform) == 'table' and platform.libDir()
        or (getWorkingDirectory() .. '\\lib\\')
    local dll = libDir .. 'akacross\\mimgui\\' .. dir .. '\\cimguidx9_' .. dir
    local okD, result = pcall(prereqs.diagnose, err, dll)
    if not okD or not result then return err end
    M.prereqs = result
    prereqs.notify(result)
    return tostring(err) .. ' -- ' .. result.text
end

-- The compat layers over an instance, before any UI module loads: compat193
-- runs 1.93.1-API code on the older builds and resolves both stroke orders;
-- compat72 keeps unported 1.72-era code running on the newer builds.
local function applyCompat(version)
    M.compat = {applied = 0, missing = {}}
    local function apply(ok, compat, ...)
        local ran, _, added
        if ok then ran, _, added = pcall(compat.apply, instance, ...) end
        if not (ok and ran) then
            M.compat.error = (M.compat.error and M.compat.error .. '; ' or '') .. tostring(ok and _ or compat)
            return
        end
        M.compat.applied = M.compat.applied + (added or 0)
        for _, m in ipairs(compat.missing or {}) do M.compat.missing[#M.compat.missing + 1] = m end
    end
    if version ~= '1.72' then apply(pcall(require, 'akacross.mimgui.compat72')) end
    local ok193, compat193 = pcall(require, 'akacross.mimgui.compat193')
    apply(ok193, compat193, version)
end

-- 64-bit (ReSAMP): one build, 1.72, on the ImGui compiled into its MoonLoader,
-- whatever version was asked for: runtime/lib64 has the files of v1_72 that
-- differ. A script that loaded the stock mimgui first keeps it, as below.
local function loadX64()
    if instance then return instance end
    local stock = package.loaded['mimgui']
    local name = type(stock) == 'table' and 'mimgui' or builds['1.72']
    local okLoad, loaded = pcall(require, name)
    if not okLoad then error('mimgui (lib64): ' .. tostring(loaded), 0) end
    selected, instance, M.stock = '1.72', loaded, name == 'mimgui'
    applyCompat('1.72')
    installGate(package.loaded[name .. '.dx9'], package.loaded[name .. '.imgui'], '1.72')
    return instance
end

-- Call before importing any UI module to override settings for one script.
-- A failed native load still requires a fresh Lua state: ffi.cdef cannot undo.
function M.load(version)
    if X64 then return loadX64() end
    local explicit = version
    version = version or selected or require('akacross.mimgui.settings').version
    assert(builds[version], 'mimgui: unsupported version ' .. tostring(version) .. ' (use 1.72, 1.92.8 or 1.93.1)')
    assert(not selected or selected == version,
        'mimgui: reload the script to switch from ' .. tostring(selected) .. ' to ' .. version)
    if instance then return instance end
    -- A script that required stock mimgui first owns this state's FFI types:
    -- share it (it is 1.72, and these modules feature-test the modified
    -- build's extras). Only an explicit request for another version fails.
    local stock = package.loaded['mimgui']
    if type(stock) == 'table' then
        if explicit and explicit ~= '1.72' then
            error('mimgui: this script already loaded stock mimgui (1.72); it cannot also load ' .. explicit, 2)
        end
        selected, instance, M.stock = '1.72', stock, true
        local ok, compat = pcall(require, 'akacross.mimgui.compat193')
        if ok then pcall(compat.apply, instance, '1.72') end
        installGate(package.loaded['mimgui.dx9'], package.loaded['mimgui.imgui'], '1.72')
        return instance
    end
    selected = version
    local okLoad, loaded = pcall(require, builds[version])
    if not okLoad then error(explain(loaded, version), 0) end
    instance = loaded
    applyCompat(version)
    installGate(package.loaded[builds[version] .. '.dx9'],
        package.loaded[builds[version] .. '.imgui'], version)
    return instance
end

--- Which build is live, for anything that needs to report or branch on it.
function M.version() return selected end

return M
