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
    game         nil on 32-bit; ReSAMP's `resamp` table (getBonePosition,
                 getVehicleState, ...), for what scripts called by address
    ptr(ct, a)   a game variable at gta_sa.exe 1.0's address `a` as a pointer:
                 ffi.cast(ct, a), or ReSAMP's own variable (memory.hostpointer
                 knows the well known addresses). An error where it has none:
                 casting the address itself there would crash the game

    The memory module needs none of this: it takes the same addresses in both.
]]
local M = {_VERSION = '0.2.0'}

M.x64 = (jit ~= nil and jit.arch == 'x64') and true or false
M.LIB = M.x64 and 'lib64' or 'lib'
M.releases = not M.x64
M.game = M.x64 and rawget(_G, 'resamp') or nil

function M.libDir(workDir)
    workDir = workDir or (type(getWorkingDirectory) == 'function' and getWorkingDirectory()) or '.'
    return workDir .. '\\' .. M.LIB .. '\\'
end

function M.ptr(ctype, address)
    local ffi = require('ffi')
    if not M.x64 then return ffi.cast(ctype, address) end
    local memory = require('memory')
    local p = memory.hostpointer and memory.hostpointer(address)
    if not p then error(('no variable for 0x%X in this game'):format(address), 2) end
    return ffi.cast(ctype, p)
end

return M
