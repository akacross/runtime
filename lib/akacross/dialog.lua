--[[
    akacross.dialog - one owner per server dialog, across scripts.

    Every Lua state gets onShowDialog for the same packet, and two states
    answering one dialog is two responses on the wire (a wrong item bought).
    Ownership is claimed per LOGICAL dialog ('locker.blackMarket', through
    akacross.claims), not per server-assigned id. A non-owner returns nil:
    it neither answers nor hides the dialog.

    A mod's own dialogs take ids from its block (localId), so two mods never
    route each other's responses (onSendDialogResponse routes by id alone).

        local dialog = require('akacross.dialog')
        dialog.setup{script = 'lockers'}

        dialog.register('locker.blackMarket', {
            match  = function(d) return d.title:find('Black Market') ~= nil end,
            handle = function(d) return lockers.drive(d) end,   -- false to hide
        })

        function sampev.onShowDialog(id, style, title, b1, b2, text)
            return dialog.dispatch(id, style, title, b1, b2, text)
        end
]]

local dialog = {}
dialog._VERSION = '0.1.2'
-- The default `log`: the script's logger (akacross.log), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('dialog').line or print
end

-- Local dialog id blocks, 100 ids per mod; a new mod takes the next free block.
-- autobind's covers the ids it ships (22122-22276).
dialog.ID_BASES = {
    autobind = 22100,   -- 22100-22299 (two blocks: it was here first)
    driving  = 22300,
    fastmap  = 22400,
    reports  = 22500,
    leo      = 22600,
    lockers  = 22700,
    vstorage = 22800,
    camera   = 22900,
    hud      = 23000,
}

local CLAIM_PREFIX = 'dialog.'

local state = {
    script = nil,
    claims = nil,
    log = DEFAULT_LOG,
    idBase = nil,
    order = {},
    entries = {},
}

--[[
    setup(opts)
        opts.script  this script's name; also selects the local-id block
        opts.claims  an akacross.claims instance; soft-required when omitted.
                     false runs unarbitrated (a mod alone owns everything)
        opts.idBase  override the local-id block (tests, or a mod not listed)
]]
function dialog.setup(opts)
    opts = opts or {}
    state.script = opts.script or state.script
    state.log = opts.log or state.log
    state.idBase = opts.idBase or dialog.ID_BASES[state.script or ''] or state.idBase

    if opts.claims ~= nil then
        state.claims = opts.claims or nil
    elseif state.script then
        local ok, claims = pcall(require, 'akacross.claims')
        if ok and claims then
            state.claims = claims
            pcall(claims.setup, {script = state.script})
        end
    end
    return dialog
end

-- localId(offset) -> an id in this mod's block; without a block, the raw
-- offset, said once (that is how collisions start).
function dialog.localId(offset)
    if not state.idBase then
        state.log(('akacross.dialog: no id block for %q; add one to ID_BASES')
            :format(tostring(state.script)))
        return offset
    end
    return state.idBase + offset
end

--[[
    register(name, spec) -> dialog
        spec.match    match(d) -> bool. d = {id, style, title, button1, button2, text}
        spec.handle   handle(d) -> value passed back to samp.events (false hides
                      the dialog). Only the OWNER's handle runs.
        spec.observe  true = runs in every state, return value discarded (probes)
]]
function dialog.register(name, spec)
    assert(type(name) == 'string' and #name > 0, 'akacross.dialog: name required')
    assert(not state.entries[name], 'akacross.dialog: ' .. name .. ' already registered')
    assert(spec and type(spec.match) == 'function', 'akacross.dialog: ' .. name .. ' needs match')
    assert(spec.observe or type(spec.handle) == 'function',
        'akacross.dialog: ' .. name .. ' needs handle')

    state.order[#state.order + 1] = name
    state.entries[name] = spec

    -- An observer never answers, so it never contends.
    if not spec.observe and state.claims then
        pcall(state.claims.claim, CLAIM_PREFIX .. name)
    end
    return dialog
end

function dialog.names()
    local out = {}
    for i, n in ipairs(state.order) do out[i] = n end
    return out
end

-- owns(name) -> bool. Degrades to owned: a mod that cannot read the registry
-- still drives its own dialogs.
function dialog.owns(name)
    local e = state.entries[name]
    if e and e.observe then return true end
    if not state.claims then return true end
    local ok, owns = pcall(state.claims.owns, CLAIM_PREFIX .. name)
    if not ok then return true end
    return owns and true or false
end

-- dispatch(id, style, title, button1, button2, text) -> value or nil: every
-- matching registration in order until one returns non-nil. A handler that
-- throws is logged and ends processing.
function dialog.dispatch(id, style, title, button1, button2, text)
    local d = {
        id = id, style = style, title = title or '',
        button1 = button1, button2 = button2, text = text or '',
    }

    for _, name in ipairs(state.order) do
        local e = state.entries[name]

        local okMatch, matched = pcall(e.match, d)
        if not okMatch then
            state.log(('akacross.dialog: %s match failed: %s'):format(name, tostring(matched)))
        elseif matched then
            if e.observe then
                local okObs, err = pcall(e.handle, d)
                if not okObs then
                    state.log(('akacross.dialog: %s observer failed: %s'):format(name, tostring(err)))
                end
            elseif dialog.owns(name) then
                local okRun, result = pcall(e.handle, d)
                if not okRun then
                    state.log(('akacross.dialog: %s handler failed: %s'):format(name, tostring(result)))
                    return nil
                end
                if result ~= nil then return result end
            end
            -- Not owned: stay passive.
        end
    end
    return nil
end

--- Test seam.
function dialog.reset()
    state.order, state.entries = {}, {}
    return dialog
end

return dialog
