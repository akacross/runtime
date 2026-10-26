-- Small chat/log facade for standalone mods that do not load functions.lua.
local M = { _VERSION = '0.3.1' }

-- SA-MP's chat keeps 144 characters of a line, colour tags included. wrap()
-- splits at spaces, never inside a {RRGGBB} tag, and starts each continuation
-- with the colour in force; a word longer than a line is cut.
M.LINE_LIMIT = 144

local function isTag(s, i) return s:sub(i, i + 7):match('^{%x%x%x%x%x%x}$') ~= nil end

--- wrap(text, width[, firstWidth]) -> lines. `firstWidth` for a first line
--- that shares its space with a prefix.
function M.wrap(text, width, firstWidth)
    text = tostring(text or '')
    local lines, colour = {}, nil
    local limit = firstWidth or width
    while #text > limit do
        local cut
        -- the last space that keeps the line within the limit
        for i = limit + 1, 2, -1 do
            if text:sub(i, i) == ' ' then cut = i; break end
        end
        if not cut then
            cut = limit + 1
            -- never through a colour tag: back up to its start
            for i = math.max(1, cut - 7), cut - 1 do
                if isTag(text, i) and i + 7 >= cut then cut = i; break end
            end
        end
        local line = text:sub(1, cut - 1):gsub('%s+$', '')
        for tag in line:gmatch('{%x%x%x%x%x%x}') do colour = tag end
        lines[#lines + 1] = line
        text = text:sub(cut):gsub('^%s+', '')
        if colour and text ~= '' and not isTag(text, 1) then text = colour .. text end
        limit = width
    end
    if text ~= '' or #lines == 0 then lines[#lines + 1] = text end
    return lines
end

M.colors = {
    grey = 0xC8C8C8,
    green = 0x6BE86B,
    yellow = 0xE8E86B,
    red = 0xE86B6B,
    blue = 0x6BB6E8,
}

function M.helpers(scriptName, shortName, opts)
    opts = opts or {}
    local available = opts.available or function()
        return type(isSampAvailable) == 'function' and isSampAvailable()
    end
    local send = opts.send or sampAddChatMessage
    local label = tostring(shortName or scriptName or 'script'):upper()
    local display = tostring(scriptName or shortName or 'script')

    local function say(message, color)
        if not available() or type(send) ~= 'function' then return false end
        local prefix = ("{%06x}[%s]{FFFFFF} "):format(color or M.colors.grey, display)
        -- every line carries the prefix, so a wrapped message still reads as one mod's
        local lines = M.wrap(tostring(message), M.LINE_LIMIT - #prefix)
        for _, line in ipairs(lines) do send(prefix .. line, -1) end
        return true
    end

    -- `log` writes at info through the shared akacross.log logger; errors and
    -- warnings through the third return (L.error, L.warn). An explicit
    -- opts.log, or no akacross.log, keeps the plain printer.
    local L
    if opts.log == nil then
        local ok, logM = pcall(require, 'akacross.log')
        if ok and type(logM) == 'table' and logM.setup then L = logM.setup{name = scriptName} end
    end
    if not L then
        local output = opts.log or print
        local function printer(tag)
            return function(fmt, ...)
                local message = select('#', ...) > 0 and fmt:format(...) or tostring(fmt)
                output(("[%s] %s%s"):format(label, tag, message))
            end
        end
        L = {error = printer('error: '), warn = printer('warning: '), info = printer(''),
             debug = function() end, trace = function() end}
    end
    local function log(message)
        L.info('%s', tostring(message))
    end
    return say, log, L
end

return M
