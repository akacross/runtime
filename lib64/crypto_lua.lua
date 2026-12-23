--[[
    crypto_lua for the 64-bit MoonLoader (lib64): the parts of the 32-bit
    crypto_lua.dll (Crypto++) the akacross mods use, reading and writing the
    same data, so a file encrypted by either is the other's too.

      sha256(s)                uppercase hex
      hex_encode/decode, base64_encode/decode
      aes_generate_key/iv()    16 random bytes, base64
      aes_encode(s, key, iv)   AES-128 in CFB mode, base64. key and iv: base64
      aes_decode(s, key, iv)

    The work is done in C, by crypto_lua.dll next to this file (source and
    build: runtime/lib64/native/crypto_lua). ReSAMP's MoonLoader does not
    export Lua's C API, so the DLL cannot be a Lua module itself: this file is
    its interface. Without the DLL the module does not load, as on 32-bit.
]]
local ffi = require 'ffi'
assert(ffi.os == 'Windows' and ffi.arch == 'x64', 'crypto_lua: 64-bit Windows only')

pcall(ffi.cdef, [[
void akcl_hex_encode(const char* in, size_t size, uint8_t* out);
size_t akcl_hex_decode(const char* in, size_t size, uint8_t* out);
void akcl_base64_encode(const char* in, size_t size, uint8_t* out);
size_t akcl_base64_decode(const char* in, size_t size, uint8_t* out);
int32_t akcl_random(uint8_t* out, uint32_t size);
int32_t akcl_sha256(const char* in, size_t size, uint8_t* out);
void akcl_aes128_cfb(const char* in, size_t size, const char* key, const char* iv, int32_t decrypt, uint8_t* out);
]])
-- from this file's folder: a lane has no getWorkingDirectory
local folder = debug.getinfo(1, 'S').source:match('^@(.*[/\\])') or (getWorkingDirectory() .. '\\lib64\\')
local lib = ffi.load(folder .. 'crypto_lua.dll')

local M = { VERSION = 1, _VERSION = '64.2' }

local buffer = ffi.typeof('uint8_t[?]')

local function check(status, what)
    if status ~= 0 then error(('crypto_lua: %s failed (0x%08X)'):format(what, status % 0x100000000), 3) end
end

function M.hex_encode(s)
    local out = buffer(#s * 2 + 1)
    lib.akcl_hex_encode(s, #s, out)
    return ffi.string(out, #s * 2)
end

function M.hex_decode(s)
    local out = buffer(#s + 1)
    return ffi.string(out, lib.akcl_hex_decode(s, #s, out))
end

function M.base64_encode(s)
    local size = math.floor((#s + 2) / 3) * 4
    local out = buffer(size + 1)
    lib.akcl_base64_encode(s, #s, out)
    return ffi.string(out, size)
end

function M.base64_decode(s)
    local out = buffer(math.floor(#s / 4) * 3 + 3)
    return ffi.string(out, lib.akcl_base64_decode(s, #s, out))
end

function M.sha256(data)
    data = tostring(data)
    local digest = buffer(32)
    check(lib.akcl_sha256(data, #data, digest), 'SHA-256')
    return M.hex_encode(ffi.string(digest, 32))
end

local function cfb(data, key, iv, decrypt)
    key, iv = M.base64_decode(key), M.base64_decode(iv)
    if #key ~= 16 or #iv ~= 16 then error('crypto_lua: the key and iv are 16 bytes, base64', 3) end
    local out = buffer(#data + 1)
    lib.akcl_aes128_cfb(data, #data, key, iv, decrypt, out)
    return ffi.string(out, #data)
end

local function random16()
    local out = buffer(16)
    check(lib.akcl_random(out, 16), 'BCryptGenRandom')
    return M.base64_encode(ffi.string(out, 16))
end
M.aes_generate_key, M.aes_generate_iv = random16, random16

function M.aes_encode(plain, key, iv) return M.base64_encode(cfb(plain, key, iv, 0)) end
function M.aes_decode(text, key, iv) return cfb(M.base64_decode(text), key, iv, 1) end

return M
