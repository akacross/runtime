--[[
    akacross.badges - the player-colour -> faction badge map, per server, for
    badge.lua, hud's Badge row and autobind's FactionBadge.

    Keyed on 0xRRGGBB: sampGetPlayerColor's alpha byte is the server's
    business (lookup strips it). One table per server, keyed by akacross.rp
    profile id; an unknown server returns nil, since servers disagree on what
    a colour means and a wrong badge looks confident.
]]

local M = { _VERSION = '0.2.4' }

-- Also for the side effect: akacross.colors installs the clr_* globals used
-- below.
local colors = require('akacross.colors')

-- The lists, in draw order. 'No Badge' is a real entry: white is assigned by
-- the server, and "matched, nothing to show" is not "no match".
M.lists = {
    hrp = {
        {color = clr_TEAM_BLUE_COLOR,       label = 'LSPD'},
        {color = clr_TEAM_FBI_COLOR,        label = 'FBI'},
        {color = clr_ARES,                  label = 'ARES'},
        {color = clr_GOV,                   label = 'GOV'},
        {color = clr_SASD,                  label = 'SASD'},
        {color = clr_TEAM_MED_COLOR,        label = 'LSFMD'},
        {color = clr_TEAM_NEWS_COLOR,       label = 'SANEWS'},
        {color = clr_DD,                    label = 'DD'},
        {color = clr_YELLOW,                label = 'PB'},
        {color = clr_TWRED,                 label = 'MW'},
        {color = clr_ORANGE,                label = 'Prisoner'},
        {color = clr_WHITE,                 label = 'No Badge'},
    },
    urp = {
        {color = clr_TEAM_BLUE_COLOR,       label = 'LSPD'},
        {color = clr_NOOSE,                 label = 'NOOSE'},
        {color = clr_CHAOS,                 label = 'Chaos'},
        {color = clr_LSFMD,                 label = 'LSFMD'},
        {color = clr_WHITE,                 label = 'No Badge'},
        {color = clr_PATRON,                label = 'Patron'},
        {color = clr_VIP,                   label = 'VIP'},
        {color = clr_REDPB,                 label = 'Red Team'},
        {color = clr_BLUEPB,                label = 'Blue Team'},
        {color = clr_FFAPB,                 label = 'Paintball'},
        {color = clr_ZOMBIE,                label = 'Zombie'},
        {color = clr_ORANGE,                label = 'IC Jail'},
        {color = clr_TEAM_APRISON_COLOR,    label = 'OOC Jail'},
    }
}

--- The list for a profile, or nil. Never a fallback: see the header.
function M.list(profileId)
    return profileId and M.lists[profileId] or nil
end

-- lookup(profileId, color) -> label, rgb. `color` may carry alpha. nil for an
-- unknown profile or an unlisted colour (every player not in a faction).
function M.lookup(profileId, color)
    local list = M.list(profileId)
    if not list or type(color) ~= 'number' then return nil end
    local rgb = colors.stripAlpha(color)
    for i = 1, #list do
        if list[i].color == rgb then return list[i].label, rgb end
    end
    return nil
end

--- Every profile id that has a list, for a settings picker.
function M.profileIds()
    local ids = {}
    for id in pairs(M.lists) do ids[#ids + 1] = id end
    table.sort(ids)
    return ids
end

return M
