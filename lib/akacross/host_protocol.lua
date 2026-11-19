--[[
    akacross.host_protocol - a version number for each shared host's calls.

    overlay_host, chat_gate and perf_host are one script each, shared by every
    mod, and a mod pinned to an older runtime (docs/RUNTIME_PINNING.md) still
    talks to the stock host. A host exports protocol() -> current, oldest and
    keeps answering the calls of every protocol in between. A client checks
    with check() before using a host and does without it (draws locally,
    hides nothing, reports nothing) when the host cannot serve it. A host
    without protocol() speaks protocol 1.
]]
local M = {_VERSION = '0.1.0'}

--- check(api, want) -> ok, why. `api` is the host's import() proxy.
function M.check(api, want)
    want = tonumber(want) or 1
    local current, oldest = 1, 1
    local ok, c, o = pcall(function() return api.protocol() end)
    if ok and tonumber(c) then current, oldest = tonumber(c), tonumber(o) or tonumber(c) end
    if want > current then
        return false, ('the host speaks protocol %d, this mod needs %d'):format(current, want)
    end
    if want < oldest then
        return false, ('the host no longer speaks protocol %d (oldest %d)'):format(want, oldest)
    end
    return true
end

return M
