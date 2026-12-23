--[[
    akacross.platform - which MoonLoader the runtime runs in.

    32-bit MoonLoader (SA-MP 0.3.7, gta_sa.exe) keeps the libraries in
    moonloader\lib; ReSAMP's MoonLoader (64-bit) keeps its own in
    moonloader\lib64 and never reads lib. Everything that builds a library path
    asks here, so one source serves both.

    ARCH         'x86' or 'x64': the game this is, and the only kind of release
                 and DLL akacross.deps and akacross.updater install in it
    x64          true under ReSAMP (LuaJIT x64)
    LIB          'lib' or 'lib64': the folder's name
    libDir(wd)   wd .. '\\lib\\' or '\\lib64\\' (wd: getWorkingDirectory())
    UPDATE_JSON  the release file a branch publishes for this game:
                 'update.json' or 'update64.json' (32-bit installs from before
                 this never ask for the second)
    bits(arch)   '32-bit' or '64-bit', for messages (default: this game's)
    game         nil on 32-bit; ReSAMP's `resamp` table (getBonePosition,
                 getVehicleState, ...), for what scripts called by address
    ptr(ct, a)   a game variable at gta_sa.exe 1.0's address `a` as a pointer:
                 ffi.cast(ct, a), or ReSAMP's own variable (memory.hostpointer
                 knows the well known addresses). An error where it has none:
                 casting the address itself there would crash the game

    The memory module needs none of this: it takes the same addresses in both.

    Tests and tools run in a desktop LuaJIT, which is x64 too: the environment
    variable AKACROSS_ARCH=x86 (or x64) says which game they stand for. It is
    ignored inside ReSAMP.
]]
local M = {_VERSION = '0.3.0'}

M.ARCH = (jit ~= nil and jit.arch == 'x64') and 'x64' or 'x86'
do
    local told = rawget(_G, 'resamp') == nil and os.getenv('AKACROSS_ARCH')
    if told == 'x86' or told == 'x64' then M.ARCH = told end
end
M.x64 = M.ARCH == 'x64'
M.LIB = M.x64 and 'lib64' or 'lib'
M.UPDATE_JSON = M.x64 and 'update64.json' or 'update.json'
M.game = M.x64 and rawget(_G, 'resamp') or nil

function M.bits(arch) return (arch or M.ARCH) == 'x64' and '64-bit' or '32-bit' end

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
