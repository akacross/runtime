--[[
    akacross.platform - which MoonLoader the runtime runs in.

    32-bit MoonLoader (SA-MP 0.3.7, gta_sa.exe) keeps the libraries in
    moonloader\lib; ReSAMP's MoonLoader (64-bit) keeps its own in
    moonloader\lib64 and never reads lib. Everything that builds a library path
    asks here, so one source serves both.

    x64          true under ReSAMP (LuaJIT x64)
    LIB          'lib' or 'lib64': the folder's name
    libDir(wd)   wd .. '\\lib\\' or '\\lib64\\' (wd: getWorkingDirectory())
    releases     false on x64: the release channels (updates, pins, repairs)
                 serve 32-bit files only, so the runtime installs nothing there
]]
local M = {_VERSION = '0.1.0'}

M.x64 = (jit ~= nil and jit.arch == 'x64') and true or false
M.LIB = M.x64 and 'lib64' or 'lib'
M.releases = not M.x64

function M.libDir(workDir)
    workDir = workDir or (type(getWorkingDirectory) == 'function' and getWorkingDirectory()) or '.'
    return workDir .. '\\' .. M.LIB .. '\\'
end

return M
