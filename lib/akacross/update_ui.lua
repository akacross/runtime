--[[
    akacross.update_ui - the update UI every mod shares (UPD-1..3), over an
    akacross.updater release{}:

        updateUiM.attach(release, app)   -- the update window, in the mod's registry
        updateUiM.banner(release)        -- top of the menu: "X is available"
        updateUiM.tab(release)           -- the body of the mod's Updates tab

    The window: what the last check found and on which channel; Check again,
    Changes, Repository; installed, latest and stable versions, integrity, and
    where the release information comes from; then the files each button
    would download (akacross.deps' own plan). Update is live only with a
    release and a conflict-free plan; Reinstall fetches it again; an install
    AHEAD of its channel gets Downgrade behind "Allow downgrade". Text only:
    it reads the same whichever icon font a mod merges.

    A mod pinned to an older runtime (akacross.deps' pin loader) says so in
    its tab and in the window.
]]
local M = { _VERSION = '0.3.1' }

local imgui = require('akacross.mimgui')
local style = require('akacross.style')
local scaleM = require('akacross.scale')
local imguiF = require('akacross.imgui_funcs')

local ImVec2, ImVec4 = imgui.ImVec2, imgui.ImVec4
local new = imgui.new

local COL_GOOD = ImVec4(0.35, 0.82, 0.45, 1)
local COL_WARN = ImVec4(0.91, 0.77, 0.28, 1)
local COL_BAD  = ImVec4(1.0, 0.42, 0.42, 1)
local COL_BACK = ImVec4(1.0, 0.62, 0.25, 1)
local DESIGN = {w = 600, h = 520}
local LABEL_W = 96

local function tip(text) if text then imguiF.CustomTooltip(text) end end

--- A button that can be disabled (drawn dim, never clicked); the tooltip says why.
local function button(label, enabled, tooltip, size)
    if not enabled then imgui.PushStyleVar(imgui.StyleVar.Alpha, 0.45) end
    local clicked = imgui.Button(label, size)
    if not enabled then imgui.PopStyleVar() end
    tip(tooltip)
    return clicked and enabled
end

local function openUrl(url)
    if type(url) == 'string' and url:match('^https?://') then os.execute('start "" "' .. url .. '"') end
end

-- Per-release UI state, kept on the release itself.
local function ui(r)
    local u = r.ui
    if not u then
        u = {open = new.bool(false), view = 'update', showAll = new.bool(false), allowBack = new.bool(false),
             changelog = false, rows = nil, key = nil, counts = nil, note = nil,
             checkBuf = new.bool(false), betaBuf = new.bool(false)}
        r.ui = u
    end
    return u
end

--- Open the update window (Details, a command, a toast's follow-up).
function M.open(r)
    local u = ui(r)
    u.open[0], u.changelog = true, false
    if r.status == 'idle' then r:check(false) end
end

-- ---------------------------------------------------------------------------
-- The banner and the Updates tab
-- ---------------------------------------------------------------------------

--- The top of a menu: what an offer stands for, until installed or dismissed.
local function bannerFor(r)
    local version = r:offer()
    if not version then return end
    local id = '##updBanner' .. r.mod
    imgui.TextColored(imgui.GetStyle().Colors[imgui.Col.CheckMark], '%s %s is available.', r.label, version)
    imgui.SameLine()
    local report = r:plan(false)
    local conflict = report.plan and not report.plan.ok
    if imgui.SmallButton((conflict and 'Details' or 'Install now') .. id) then
        if conflict then M.open(r) else r:install(false) end
    end
    tip(conflict and 'The update would break another installed mod - see the update window.'
        or (r.o.entryless and 'Downloads the shared akacross libraries every mod uses, checks each file, then reloads every akacross mod.'
            or 'Downloads the release and every library it needs, checks each file, then reloads.'))
    if not conflict then
        imgui.SameLine()
        if imgui.SmallButton('Details' .. id) then M.open(r) end
        tip('What the update would download, before it does.')
    end
    imgui.SameLine()
    if imgui.SmallButton('Not now' .. id) then r:dismiss() end
end

--- Top of the menu: "X is available", for the mod and for the shared runtime.
function M.banner(r)
    bannerFor(r)
    if r.runtime then bannerFor(r.runtime) end
end

-- The runtime tag this mod's Lua state is pinned to, if any.
local function pinnedTag()
    local ok, deps = pcall(require, 'akacross.deps')
    if not ok or type(deps) ~= 'table' or type(deps.pinnedRuntime) ~= 'function' then return nil end
    return deps.pinnedRuntime()
end

local function pinTip(tag)
    return ('The installed shared runtime no longer serves the libraries this release was built on,\n'
        .. 'so this mod keeps its own copy of the ones that changed (lib\\akacross-pinned\\%s).\n'
        .. 'Updating the mod moves it onto the installed runtime.'):format(tag)
end

--- The body of the mod's Updates tab.
function M.tab(r)
    local u = ui(r)
    style.section('Updates')
    u.checkBuf[0] = r.state.checkForUpdates and true or false
    if imgui.Checkbox('Check for updates at startup##upd', u.checkBuf) then
        r.state.checkForUpdates = u.checkBuf[0]
        r:save()
    end
    tip('Only checks and offers. Nothing is installed until you press Install or type the update command.')
    if #r.channels > 1 then
        imgui.SameLine()
        u.betaBuf[0] = r.state.beta and true or false
        if imgui.Checkbox('Beta##upd', u.betaBuf) then r:setBeta(u.betaBuf[0]) end
        tip('Take beta releases when the beta channel is level with or ahead of main.\nThe channel goes back to main by itself once main catches up.')
    end
    imgui.TextDisabled('%s', ('%s %s - %s (%s channel)'):format(r.label, r.version, r:statusText(), r:branch()))
    if button('Check now##upd', not r:busy(), 'Looks for a newer release and offers it. Installs nothing by itself.') then
        r:check(true)
    end
    imgui.SameLine()
    if imgui.Button('Update window##upd') then M.open(r) end
    tip('What an update or a reinstall would download, the changelog and this install\'s integrity.')
    local rt = r.runtime
    if rt then
        style.section('Shared runtime')
        imgui.TextDisabled('%s', ('%s %s - %s'):format(rt.label, rt.version, rt:statusText()))
        tip('The akacross libraries every akacross mod shares. They update on their own, once for every mod;\nCheck now looks for both.')
        imgui.SameLine()
        if imgui.SmallButton('Runtime window##updRt') then M.open(rt) end
        tip('What a runtime update would download, its changelog and its integrity.')
        local tag = pinnedTag()
        if tag then
            imgui.TextColored(COL_WARN, '%s', ('%s runs on runtime %s until it updates.'):format(r.label, tag))
            tip(pinTip(tag))
        end
    end
end

--- The same, under the name mods used when it sat in the Interface tab.
M.section = M.tab

-- ---------------------------------------------------------------------------
-- The window
-- ---------------------------------------------------------------------------

local function headline(r)
    local s, c = r.status, r.content
    if s == 'checking' then return 'Checking for updates...' end
    if s == 'failed' then return 'Update check failed' end
    if s == 'unpublished' then return r:statusText() end
    if not c then return 'No release information yet' end
    if s == 'new_version' then return 'Update available - ' .. c.version end
    if s == 'beta_version' then return 'Beta update available - ' .. c.version end
    if s == 'outdated' then return 'Update required - ' .. c.version end
    if s == 'ahead' then return ('Installed %s is newer than %s %s'):format(r.version, r:branch(), c.version) end
    return 'Up to date - ' .. r.version
end

local function aheadNote(r)
    if r.status ~= 'ahead' then return nil end
    local kind = r:releaseKind()
    if kind == 'development' then return 'Development build: no branch publishes this version. Nothing to install.' end
    if kind == 'beta_build' then
        return r.state.beta and 'Beta build. Main has not caught up yet.'
            or 'This is a beta build and Beta updates are off, so the check answered with main.'
    end
    return 'This build is newer than the release on this channel.'
end

local function published(c)
    if not c then return nil end
    if not (c.date or c.timestamp) then return nil end
    local when = c.timestamp and os.date('%Y-%m-%d %H:%M', c.timestamp)
        or (tostring(c.date) .. ' ' .. tostring(c.time or ''))
    return ('Published %s%s'):format(when, c.updatedBy and (' by ' .. tostring(c.updatedBy)) or '')
end

local function constraintText(row)
    local parts = {}
    for _, c in ipairs(row.constraints or {}) do
        parts[#parts + 1] = ('%s %s'):format(c.mod, c.range ~= '' and c.range or '(present)')
    end
    return 'Needed by: ' .. (#parts > 0 and table.concat(parts, ', ') or 'nothing')
end

-- The file list for the current view, rebuilt only when the plan, the view or
-- the show-all toggle changes.
local function rows(r)
    local u = ui(r)
    local force = u.view == 'reinstall'
    local report = r:plan(force)
    local key = tostring(report) .. tostring(force) .. tostring(u.showAll[0])
    if u.key == key then return report end
    u.key = key
    local list, counts = {}, {fetch = 0, keep = 0, conflict = 0, modified = 0, bytes = 0}
    local c = r.content
    if report.kind ~= 'none' and c and r.entry then
        local cmp = r.status == 'ahead' and -1 or (c.version == r.version and 0 or 1)
        list[#list + 1] = {mark = cmp == 0 and '=' or (cmp < 0 and '<' or '>'), color = cmp < 0 and COL_BACK or nil,
            path = r.entry, versions = cmp == 0 and (c.version .. ' again') or (r.version .. '  ->  ' .. c.version),
            tip = cmp < 0 and 'Going BACK to an older release. The script itself, installed last.'
                or 'The script itself. Always downloaded, and installed last.'}
        counts.fetch = 1
    end
    if report.kind == 'manifest' and report.plan then
        for _, row in ipairs(report.plan.rows or {}) do
            local x = {path = 'lib/' .. row.path}
            if row.action == 'keep' then
                counts.keep = counts.keep + 1
                x.mark, x.dim, x.versions = '=', true, row.installed or 'present'
                x.tip = 'Already fine for every installed mod.\n' .. constraintText(row)
            elseif row.action == 'modified' then
                counts.modified = counts.modified + 1
                x.mark, x.color, x.versions = '*', COL_WARN, tostring(row.installed) .. '  modified here'
                x.tip = 'The version matches the release but the bytes do not: this copy was edited locally.\nAn update leaves it alone. Reinstall replaces it with the published copy.'
            elseif row.action == 'newer' then
                counts.keep = counts.keep + 1
                x.mark, x.color, x.versions = '=', COL_WARN, tostring(row.installed) .. '  newer'
                x.tip = 'Newer than the release asks for. An update keeps it; Reinstall replaces it.\n' .. constraintText(row)
            elseif row.action == 'conflict' then
                counts.conflict = counts.conflict + 1
                x.mark, x.color, x.versions = '!', COL_BAD, (row.installed or 'missing') .. '  conflict'
                x.tip = 'No available copy satisfies every installed mod.\n' .. constraintText(row)
            else
                counts.fetch = counts.fetch + 1
                if row.action == 'install' then
                    x.mark, x.color, x.versions = '+', COL_GOOD, 'missing  ->  ' .. tostring(row.version)
                elseif row.action == 'downgrade' then
                    x.mark, x.color = '<', COL_BACK
                    x.versions = tostring(row.installed) .. '  ->  ' .. tostring(row.version) .. ' (back)'
                elseif row.action == 'reinstall' then
                    x.mark, x.versions = '=', tostring(row.version) .. ' again'
                else
                    x.mark, x.versions = '>', tostring(row.installed) .. '  ->  ' .. tostring(row.version)
                end
                x.tip = ('Downloaded from the %s release.\n%s'):format(tostring(row.from), constraintText(row))
            end
            if not x.dim or u.showAll[0] then list[#list + 1] = x end
        end
        local okDeps, deps = pcall(require, 'akacross.deps')
        if okDeps and type(deps) == 'table' and deps.planAssets and c and c.modules then
            local okA, assets = pcall(deps.planAssets, c.modules, {includeLazy = true})
            for _, a in ipairs(okA and assets and assets.rows or {}) do
                local mb = a.size and (' (%.1f MB)'):format(a.size / 1048576) or ''
                local x = {path = 'resource/' .. a.path}
                if a.action == 'keep' then
                    counts.keep = counts.keep + 1
                    x.mark, x.dim, x.versions, x.tip = '=', true, 'up to date' .. mb, 'Asset, already the published copy.'
                else
                    counts.fetch = counts.fetch + 1
                    counts.bytes = counts.bytes + (a.size or 0)
                    x.mark, x.color = a.action == 'install' and '+' or '>', a.action == 'install' and COL_GOOD or nil
                    x.versions = (a.action == 'install' and 'missing' or 'republished') .. mb .. (a.lazy and '  on first use' or '')
                    x.tip = a.lazy and 'Asset, downloaded the first time the window that draws it is opened.'
                        or 'Asset, downloaded with the update.'
                end
                if not x.dim or u.showAll[0] then list[#list + 1] = x end
            end
        end
        u.note = nil
    elseif report.kind == 'legacy' then
        for _, path in ipairs(report.files or {}) do
            counts.fetch = counts.fetch + 1
            list[#list + 1] = {mark = '=', path = 'lib/' .. tostring(path), versions = 'download again',
                tip = 'This release has no module manifest, so every listed file is downloaded again.'}
        end
        u.note = 'This release has no module manifest: every listed file is downloaded again.'
    elseif report.kind == 'entry' then
        u.note = 'This release publishes only a version file: the script itself is replaced, the libraries are left as they are.'
    else
        u.note = 'Check for updates to see what a release would change.'
    end
    u.rows, u.counts = list, counts
    return report
end

local function detail(label, value, tooltip)
    imgui.TextDisabled('%s', label)
    imgui.SameLine(scaleM.f(LABEL_W))
    imgui.Text('%s', tostring(value))
    tip(tooltip)
end

local footerBtn = ImVec2(0, 0)

local function drawChangelog(r)
    local u = ui(r)
    local st = r.changelogState
    style.card(u.changelogCard)
    if button('Refresh##updCl', st.status ~= 'loading', 'Fetch the changelog from this channel again.') then r:changelog(true) end
    imgui.SameLine()
    local commits = ('%s/-/commits/%s/'):format(r.o.repo, r:branch())
    if imgui.Button('Commits##updCl') then openUrl(commits) end
    tip(commits .. '\nThe commits behind these releases, in a browser.')
    style.section('History')
    local avail = imgui.GetContentRegionAvail().y - imgui.GetFrameHeightWithSpacing() - imgui.GetStyle().ItemSpacing.y
    if imgui.BeginChild('##updChangelog', ImVec2(0, math.max(scaleM.f(60), avail)), imgui.ChildFlags.Borders) then
        if st.status == 'loading' then
            imgui.TextDisabled('%s', 'Fetching...')
        elseif not st.entries then
            imgui.PushTextWrapPos(0)
            imgui.TextDisabled('%s', st.note or 'No changelog loaded yet - press Refresh.')
            imgui.PopTextWrapPos()
        else
            for i, e in ipairs(st.entries) do
                local tag = e.cmp == 0 and '   installed' or (e.cmp == 1 and '   newer than yours' or '')
                imgui.SetNextItemOpen(e.cmp >= 0, imgui.Cond.FirstUseEver)
                local mark = e.cmp == 0 and COL_GOOD or (e.cmp == 1 and imgui.GetStyle().Colors[imgui.Col.CheckMark] or nil)
                if mark then imgui.PushStyleColor(imgui.Col.Text, mark) end
                local open = imgui.CollapsingHeader(('%s%s%s##updcl%d'):format(e.version, e.date and ('   -   ' .. e.date) or '', tag, i))
                if mark then imgui.PopStyleColor() end
                if open then
                    if #e.changes == 0 then imgui.TextDisabled('%s', 'No entries for this release.') end
                    imgui.PushTextWrapPos(0)
                    for _, change in ipairs(e.changes) do imgui.Bullet(); imgui.TextWrapped('%s', change) end
                    imgui.PopTextWrapPos()
                    imgui.Spacing()
                end
            end
        end
    end
    imgui.EndChild()
    if imgui.Button('Back##updCl') then u.changelog = false end
    tip('Back to the update plan.')
    imgui.SameLine()
    if imgui.Button('Close##updCl') then u.open[0] = false end
end

local function drawWindow(r)
    local u = ui(r)
    if u.changelog then return drawChangelog(r) end
    local c, status, has = r.content, r.status, r:hasRelease()
    style.card(u.card)

    if button('Check again##upd', not r:busy(), 'Fetch the release information from this channel again.') then
        r:check(true); u.key = nil
    end
    imgui.SameLine()
    if imgui.Button('Changes##upd') then u.changelog = true; r:changelog(false) end
    tip('The changelog, without leaving the game.')
    imgui.SameLine()
    if imgui.Button('Repository##upd') then openUrl(r.o.repo) end
    tip(r.o.repo .. '\nOpens in a browser.')
    imgui.SameLine()
    if imgui.Button('Copy link##upd') then setClipboardText(r.o.repo) end
    tip('Copy the repository URL.')
    if #r.channels > 1 then
        imgui.SameLine()
        u.betaBuf[0] = r.state.beta and true or false
        if imgui.Checkbox('Beta##updWin', u.betaBuf) then r:setBeta(u.betaBuf[0]); u.key = nil end
        tip('Take beta releases when the beta channel is level with or ahead of main.\nThe channel goes back to main by itself once main catches up.')
    end
    -- the one-click way out of the usual accident: Beta off on a beta build
    if status == 'ahead' and r:releaseKind() == 'beta_build' and not r.state.beta then
        if imgui.Button('Turn Beta back on##upd') then r:setBeta(true); u.key = nil end
        tip('Beta publishes the version you are running. Switch back to the beta channel.')
    end

    imgui.Spacing()
    detail('Installed', r.version)
    detail('Latest', has and c.version or 'unknown')
    if has and c.lastversion then detail('Stable', c.lastversion, 'The oldest version the release still supports.') end
    local integrity = r:integrity()
    imgui.TextDisabled('%s', 'Integrity')
    imgui.SameLine(scaleM.f(LABEL_W))
    if integrity.state == 'modified' then
        imgui.TextColored(COL_WARN, '%s', r:integritySummary())
        local names = {}
        for _, p in ipairs(integrity.own or {}) do names[#names + 1] = p end
        for _, p in ipairs(integrity.runtime or {}) do names[#names + 1] = p end
        tip('An update leaves these alone; Reinstall replaces them:\n' .. table.concat(names, '\n'))
    else
        imgui.TextDisabled('%s', r:integritySummary())
        tip(integrity.state == 'clean' and 'Every file matches the sha256 the release manifest names.'
            or 'No release manifest matches this version, so there is nothing to check against.\nThat is what a working copy looks like.')
    end
    detail('Source', r:url('update.json'), 'Where the release information comes from. Every file URL is pinned to the release tag.')
    local tag = r.runtime and pinnedTag()
    if tag then
        imgui.TextDisabled('%s', 'Runtime')
        imgui.SameLine(scaleM.f(LABEL_W))
        imgui.TextColored(COL_WARN, '%s', ('runs on %s until it updates'):format(tag))
        tip(pinTip(tag))
    end

    style.section('Files')
    local report = rows(r)
    local counts = u.counts or {fetch = 0, keep = 0, conflict = 0, modified = 0, bytes = 0}
    local function segment(label, view, tooltip)
        local active = u.view == view
        if active then imgui.PushStyleColor(imgui.Col.Button, imgui.GetStyle().Colors[imgui.Col.ButtonActive]) end
        if imgui.Button(label) and not active then u.view, u.key = view, nil end
        if active then imgui.PopStyleColor() end
        tip(tooltip)
    end
    segment('Update plan##upd', 'update', 'What pressing Update downloads.')
    imgui.SameLine()
    segment('Reinstall plan##upd', 'reinstall', 'What pressing Reinstall downloads.')
    imgui.SameLine()
    if imgui.Checkbox('Show unchanged##upd', u.showAll) then u.key = nil end
    if report.kind ~= 'none' then
        imgui.SameLine()
        local summary = ('%d to download%s, %d unchanged%s%s'):format(counts.fetch,
            counts.bytes > 0 and (' (%.1f MB of assets)'):format(counts.bytes / 1048576) or '', counts.keep,
            counts.modified > 0 and (', ' .. counts.modified .. ' modified') or '',
            counts.conflict > 0 and (', ' .. counts.conflict .. ' conflict') or '')
        if counts.conflict > 0 then imgui.TextColored(COL_BAD, '%s', summary) else imgui.TextDisabled('%s', summary) end
    end

    local back = status == 'ahead'
    local footer = imgui.GetFrameHeightWithSpacing() * (back and 2 or 1) + imgui.GetStyle().ItemSpacing.y
    local avail = imgui.GetContentRegionAvail().y - footer
    if imgui.BeginChild('##updFiles', ImVec2(0, math.max(scaleM.f(60), avail)), imgui.ChildFlags.Borders) then
        if u.note then
            imgui.PushTextWrapPos(0); imgui.TextDisabled('%s', u.note); imgui.PopTextWrapPos()
        end
        local versionX = imgui.GetContentRegionAvail().x * 0.58
        for i, x in ipairs(u.rows or {}) do
            imgui.PushID(i)
            imgui.BeginGroup()
            local paint = x.dim and imgui.TextDisabled or imgui.Text
            if x.color then imgui.PushStyleColor(imgui.Col.Text, x.color) end
            paint('%s', x.mark or ' ')
            if x.color then imgui.PopStyleColor() end
            imgui.SameLine(scaleM.f(20))
            paint('%s', x.path)
            imgui.SameLine(versionX)
            if x.color then imgui.PushStyleColor(imgui.Col.Text, x.color) end
            paint('%s', x.versions)
            if x.color then imgui.PopStyleColor() end
            imgui.EndGroup()
            tip(x.tip)
            imgui.PopID()
        end
        if report.kind == 'manifest' and not u.showAll[0] and counts.keep > 0 then
            imgui.TextDisabled('%s', ('%d unchanged file(s) hidden'):format(counts.keep))
        end
    end
    imgui.EndChild()

    -- going back is opt-in: the button says Downgrade and stays dead until ticked
    if back then
        imgui.Checkbox('Allow downgrade##upd', u.allowBack)
        tip(('Tick to enable going back to %s %s.'):format(r:branch(), tostring(c and c.version)))
    elseif u.allowBack[0] then
        u.allowBack[0] = false
    end
    local third = math.max(1, (imgui.GetContentRegionAvail().x - imgui.GetStyle().ItemSpacing.x * 2) / 3)
    footerBtn.x, footerBtn.y = third, 0
    local up = r:plan(false)
    local upConflict = up.plan and not up.plan.ok
    local canUpdate = has and not upConflict and (not back or u.allowBack[0])
    local updateTip = not has and 'No release found yet - press Check again.'
        or upConflict and 'The update would break another installed mod - see the conflicts in Update plan.'
        or back and (u.allowBack[0] and ('Replace %s with the older %s, and its own files with that release\'s copies.'):format(r.version, c.version)
            or ('You are running %s, which is newer than %s. Tick "Allow downgrade" to install it anyway.'):format(r.version, c.version))
        or ('Install %s.'):format(c.version)
    if button((back and 'Downgrade' or 'Update') .. '##updGo', canUpdate, updateTip, footerBtn) then
        u.open[0] = false
        r:install(false)
    end
    imgui.SameLine()
    local again = r:plan(true)
    local againConflict = again.plan and not again.plan.ok
    local canReinstall = has and not againConflict and (not back or u.allowBack[0])
    local reinstallTip = not has and 'No release found yet - press Check again.'
        or againConflict and 'A reinstall would break another installed mod - see Reinstall plan.'
        or back and ('Download %s again over your newer build. Tick "Allow downgrade" first.'):format(c.version)
        or ('Download %s again: the script and its own files. Shared libraries another mod needs newer are left alone.'):format(c.version)
    if button('Reinstall##updGo', canReinstall, reinstallTip, footerBtn) then
        u.open[0] = false
        r:install(true)
    end
    imgui.SameLine()
    if imgui.Button('Close##updGo', footerBtn) then u.open[0] = false end
end

-- attach(release, app[, opts]): the update window in the mod's registry, before
-- app:start() (so the cursor and the layers know it).
function M.attach(r, app, opts)
    opts = opts or {}
    local u = ui(r)
    -- the cards style.card calls back into every frame; built once
    u.card = {
        title = function() return headline(r) end,
        right = function() return r:branch() .. ' channel' end,
        status = function()
            local has, c = r:hasRelease(), r.content
            return aheadNote(r) or (has and published(c)) or (has and ('Release ' .. c.version))
                or 'Check for updates to see what a release would change.'
        end,
    }
    u.changelogCard = {
        title = function() return 'Changelog' end,
        right = function() return (r.changelogState.branch or r:branch()) .. ' channel' end,
        status = function() return r.changelogState.note or 'Press Refresh to fetch the published history.' end,
    }
    local windowM = require('akacross.window')
    local title = ('%s Updates'):format(r.label)
    local res = app.screenRes or ImVec2(1280, 720)
    app.windows:add(title, {
        open = u.open,
        title = function() return title end,
        pos = ImVec2(res.x / 2, res.y / 2),
        pivot = ImVec2(0.5, 0.5),
        size = ImVec2(DESIGN.w, DESIGN.h),
        flags = imgui.WindowFlags.NoResize + imgui.WindowFlags.NoCollapse + imgui.WindowFlags.NoSavedSettings
            + imgui.WindowFlags.NoTitleBar + imgui.WindowFlags.NoScrollbar,
        borderSize = new.float(1),
        dragging = new.bool(true),
        titlebarHeight = new.int(30),
        overlay = new.bool(false),
        role = windowM.ROLE_WINDOW,
        allowCursor = new.bool(true),
        sizer = function(size)
            size.x = scaleM.i(DESIGN.w)
            size.y = scaleM.i(DESIGN.h)
            scaleM.clampToScreen(size, 0.92)
        end,
        draw = function()
            local ok, err = pcall(drawWindow, r)
            if not ok and r.log and r.log.error then r.log.error('update window: %s', tostring(err)) end
        end,
    })
    r.uiAttached = true
    if r.runtime and not r.runtime.uiAttached then M.attach(r.runtime, app, opts) end
    return title
end

return M
