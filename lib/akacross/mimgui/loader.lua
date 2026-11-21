local M = {_VERSION = '0.1.5'}
local selected, instance
local builds = {
    ['1.72'] = 'akacross.mimgui.v1_72',
    ['1.92.8'] = 'akacross.mimgui.v1_92_8',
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
    local dll = getWorkingDirectory() .. '\\lib\\akacross\\mimgui\\' .. dir .. '\\cimguidx9_' .. dir
    local okD, result = pcall(prereqs.diagnose, err, dll)
    if not okD or not result then return err end
    M.prereqs = result
    prereqs.notify(result)
    return tostring(err) .. ' -- ' .. result.text
end

-- Call before importing any UI module to override settings for one script.
-- A failed native load still requires a fresh Lua state: ffi.cdef cannot undo.
function M.load(version)
    local explicit = version
    version = version or selected or require('akacross.mimgui.settings').version
    assert(builds[version], 'mimgui: unsupported version ' .. tostring(version) .. ' (use 1.72 or 1.92.8)')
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
        installGate(package.loaded['mimgui.dx9'], package.loaded['mimgui.imgui'], '1.72')
        return instance
    end
    selected = version
    local okLoad, loaded = pcall(require, builds[version])
    if not okLoad then error(explain(loaded, version), 0) end
    instance = loaded
    -- The code here is 1.72 API: bridge 1.92.8's names, stroke argument order
    -- and texture handles (compat72) before any UI module loads.
    if version == '1.92.8' then
        local ok, compat = pcall(require, 'akacross.mimgui.compat72')
        if ok then
            local _, added = compat.apply(instance)
            M.compat = {applied = added, missing = compat.missing}
        else
            M.compat = {applied = 0, error = compat}
        end
    end
    installGate(package.loaded[builds[version] .. '.dx9'],
        package.loaded[builds[version] .. '.imgui'], version)
    return instance
end

--- Which build is live, for anything that needs to report or branch on it.
function M.version() return selected end

return M
