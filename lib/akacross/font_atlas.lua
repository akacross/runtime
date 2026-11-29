-- Shared failure handling for rebuilding an mimgui font atlas on the render thread.
-- On builds with dynamic fonts (1.92+) the atlas is built once and a scale
-- change resizes the faces in place (opts.resize); 1.72 re-bakes them.
local M = { _VERSION = '0.3.0' }
-- The default `log`: the script's logger (akacross.log), or print without it.
local DEFAULT_LOG do
    local ok, logM = pcall(require, 'akacross.log')
    DEFAULT_LOG = (ok and type(logM) == 'table' and logM.scope) and logM.scope('fonts').line or print
end
local Atlas = {}
Atlas.__index = Atlas

--- dynamicFonts() -> true when this state's ImGui draws any size from one
--- face (1.92+: ImFontBaked exists).
function M.dynamicFonts()
    return (pcall(require('ffi').typeof, 'ImFontBaked'))
end
-- Every atlas made in this state, for compact().
local instances = setmetatable({}, {__mode = 'k'})

function M.new(opts)
    assert(type(opts) == 'table', 'akacross.font_atlas: options required')
    assert(type(opts.imgui) == 'table', 'akacross.font_atlas: imgui required')
    assert(type(opts.scale) == 'table', 'akacross.font_atlas: scale required')
    assert(type(opts.build) == 'function', 'akacross.font_atlas: build(fonts) required')
    local atlas = setmetatable({
        imgui = opts.imgui,
        scale = opts.scale,
        build = opts.build,
        ready = opts.ready or function() return true end,
        log = opts.log or DEFAULT_LOG,
        label = opts.label or 'UI',
        baked = nil,
        disabled = false,
        -- resize(): set each face's size; only with dynamic fonts.
        resize = opts.resize,
        dynamic = opts.resize ~= nil and M.dynamicFonts(),
        built = false,
    }, Atlas)
    instances[atlas] = true
    return atlas
end

-- compact() -> true when this state's one atlas was rebuilt, which drops the
-- faces akacross.draw_imgui no longer holds. With none or several it does
-- nothing: a second atlas's Clear() would free the first one's faces.
function M.compact()
    local only, n = nil, 0
    for atlas in pairs(instances) do only, n = atlas, n + 1 end
    if n ~= 1 then return false end
    return only:rebuild(true) == true
end

function M.firstExisting(paths, exists)
    exists = exists or doesFileExist
    for _, path in ipairs(paths or {}) do
        if exists(path) then return path end
    end
    return nil
end

-- Add a named face set in deterministic order. Callers retain policy over
-- sizes and icon merging through measure/after callbacks.
function M.buildFaces(fonts, order, faces, opts)
    opts = opts or {}
    if opts.measure then opts.measure() end
    for _, key in ipairs(order) do
        local face = assert(faces[key], 'akacross.font_atlas: unknown face ' .. tostring(key))
        local size = face.size[0]
        if opts.path then
            face.ptr = fonts:AddFontFromFileTTF(opts.path, size)
        else
            face.ptr = fonts:AddFontDefault()
        end
        if opts.after then opts.after(key, face, size) end
    end
    return faces
end

-- Declare a dynamic ordered face set once and receive its atlas build callback.
-- `sizes[key]` may be a number or a function evaluated on every rebuild.
function M.faceSet(opts)
    assert(opts and opts.newFloat and opts.order and opts.sizes,
        'akacross.font_atlas.faceSet: newFloat, order and sizes are required')
    local faces = {}
    local function sizeOf(key)
        local value = assert(opts.sizes[key], 'akacross.font_atlas: missing size for ' .. tostring(key))
        return type(value) == 'function' and value() or value
    end
    for _, key in ipairs(opts.order) do
        faces[key] = {size = opts.newFloat(sizeOf(key)), ptr = nil}
    end
    local function build(fonts)
        return M.buildFaces(fonts, opts.order, faces, {
            path = opts.path and opts.path() or nil,
            measure = function()
                for _, key in ipairs(opts.order) do faces[key].size[0] = sizeOf(key) end
            end,
            after = opts.after,
        })
    end
    return faces, build
end

function Atlas:seed(factor)
    self.baked = factor or self.scale.get()
    return self.baked
end

function Atlas:fallback()
    if self.baked then
        self.imgui.GetIO().FontGlobalScale = self.scale.get() / self.baked
    end
end

--- rebuild(force) -> true once the faces are at the current scale. With
--- dynamic fonts only the first build (or `force`) clears the atlas.
function Atlas:rebuild(force)
    if self.disabled or not self.ready() then self:fallback(); return false end
    if self.dynamic and self.built and not force then
        local ok, err = pcall(self.resize)
        if ok then
            self.baked = self.scale.get()
            self.imgui.GetIO().FontGlobalScale = 1.0
            return true
        end
        self.log(('[%s] font resize failed, re-baking: %s'):format(self.label, tostring(err)))
    end
    local ok, err = pcall(function()
        self.imgui.InvalidateFontsTexture()
        local fonts = self.imgui.GetIO().Fonts
        fonts:Clear()
        -- Clear() freed every face in this state's atlas, akacross.draw's
        -- HUD faces too: tell it before anything can measure through one.
        local drawImgui = package.loaded['akacross.draw_imgui']
        if type(drawImgui) == 'table' and drawImgui.atlasCleared then
            drawImgui.atlasCleared()
        end
        self.build(fonts)
        self.imgui.CreateFontsTexture()
    end)
    if ok then
        self.baked = self.scale.get()
        self.built = true
        self.imgui.GetIO().FontGlobalScale = 1.0
        return true
    end
    self.disabled = true
    self:fallback()
    self.log(('[%s] font atlas rebuild failed, fell back to FontGlobalScale: %s')
        :format(self.label, tostring(err)))
    return false, err
end

function Atlas:isDisabled() return self.disabled end

return M
