-- Reconnect-safe access to SA-MP's gangzone pool.
local ffi = require('ffi')
local M = { _VERSION = '0.1.3' }
-- Logs through akacross.log when it loads, else print.
local L do
    local ok, logM = pcall(require, 'akacross.log')
    L = (ok and type(logM) == 'table' and logM.scope) and logM.scope('gangzones') or setmetatable({}, {
        __index = function() return function(fmt, ...)
            print('[gangzones] ' .. (select('#', ...) > 0 and tostring(fmt):format(...) or tostring(fmt)))
        end end})
end


-- One struct per pcall: another library may have declared stGangzone already,
-- and one failing block would leave stGangzonePool undeclared.
pcall(ffi.cdef, [[
    struct stGangzone {
        float fPosition[4];
        uint32_t dwColor;
        uint32_t dwAltColor;
    };
]])
-- ReSAMP's pool (64-bit): its slots in use are bytes
local game = require('akacross.platform').game
pcall(ffi.cdef, [[
    struct stGangzonePool {
        struct stGangzone *pGangzone[1024];
        ]] .. (game and 'uint8_t' or 'int') .. [[ iIsListed[1024];
    };
]])

local poolPtr, poolData
local castFailed = false   -- report once, not every refresh

function M.refresh()
    if sampGetGamestate() ~= 3 then
        poolPtr, poolData = nil, nil
        return nil, nil
    end
    local ptr = game and game.getGangZonePool() or not game and sampGetGangzonePoolPtr()
    if not ptr or ptr == 0 then
        poolPtr, poolData = nil, nil
    elseif ptr ~= poolPtr then
        -- No struct to name: nil, "no gangzones", like every caller expects.
        local ok, data = pcall(ffi.cast, 'struct stGangzonePool*', ptr)
        if ok then
            poolPtr, poolData = ptr, data
        else
            poolPtr, poolData = nil, nil
            if not castFailed then
                castFailed = true
                L.warn('gangzone pool unavailable: %s', tostring(data))
            end
        end
    end
    return poolData, poolPtr
end

return M
