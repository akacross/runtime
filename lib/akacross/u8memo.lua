-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.u8memo - a memoised text conversion, for menus that convert the
    same labels every frame (encoding's u8() runs iconv and copies on every
    call).

        local u8m = require('akacross.u8memo').wrap(u8)
        imgui.Text(u8m(name))

    The conversion must be a pure function of its string (u8 is, for a fixed
    encoding.default). Two generations of up to `max` strings: a full one is set
    aside, not wiped, so labels still on screen move over without converting.
    Anything that is not a string goes straight to the conversion.
]]
local M = { _VERSION = '0.1.0' }

function M.wrap(convert, max)
    max = max or 1024
    local current, previous, n = {}, {}, 0
    return function(s)
        if type(s) ~= 'string' then return convert(s) end
        local r = current[s]
        if r ~= nil then return r end
        r = previous[s]
        if r == nil then r = convert(s) end
        if r ~= nil then
            if n >= max then previous, current, n = current, {}, 0 end
            current[s], n = r, n + 1
        end
        return r
    end
end

return M
