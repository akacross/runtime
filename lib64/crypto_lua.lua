--[[
    crypto_lua for the 64-bit MoonLoader (lib64): the parts of crypto_lua.dll
    (32-bit, Crypto++) the akacross mods use, reading and writing the same data,
    so a file encrypted by either is the other's too. Checked against the DLL:

      sha256(s)                uppercase hex
      hex_encode/decode, base64_encode/decode
      aes_generate_key/iv()    16 random bytes, base64
      aes_encode(s, key, iv)   AES-128 in CFB mode, base64. key and iv: base64
      aes_decode(s, key, iv)

    Randomness and SHA-256 are Windows' (bcrypt.dll). Without it the module does
    not load, as a missing DLL does not: nothing weaker stands in.
]]
local ffi = require 'ffi'
local bit = require 'bit'
local bxor, band, rshift, lshift, bor = bit.bxor, bit.band, bit.rshift, bit.lshift, bit.bor
local char, byte, concat = string.char, string.byte, table.concat

pcall(ffi.cdef, [[
long __stdcall akcl_random(void* alg, uint8_t* out, unsigned long size, unsigned long flags) __asm__("BCryptGenRandom");
long __stdcall akcl_open(void** alg, const uint16_t* id, const uint16_t* provider, unsigned long flags) __asm__("BCryptOpenAlgorithmProvider");
long __stdcall akcl_create(void* alg, void** hash, uint8_t* object, unsigned long objectSize, const uint8_t* secret,
                           unsigned long secretSize, unsigned long flags) __asm__("BCryptCreateHash");
long __stdcall akcl_data(void* hash, const char* data, unsigned long size, unsigned long flags) __asm__("BCryptHashData");
long __stdcall akcl_finish(void* hash, uint8_t* out, unsigned long size, unsigned long flags) __asm__("BCryptFinishHash");
long __stdcall akcl_destroy(void* hash) __asm__("BCryptDestroyHash");
]])
assert(ffi.os == 'Windows', 'crypto_lua: Windows only')
local bcrypt = ffi.load('bcrypt')

local M = { VERSION = 1, _VERSION = '64.1' }

local function check(status, what)
    if status ~= 0 then error(('crypto_lua: %s failed (0x%08X)'):format(what, status % 0x100000000), 3) end
end

local SYSTEM_PREFERRED_RNG = 2
local function randomBytes(n)
    local buf = ffi.new('uint8_t[?]', n)
    check(bcrypt.akcl_random(nil, buf, n, SYSTEM_PREFERRED_RNG), 'BCryptGenRandom')
    -- The DLL crashes on a key with a zero byte in it: those are drawn again,
    -- so a key made here works there.
    for i = 0, n - 1 do
        while buf[i] == 0 do check(bcrypt.akcl_random(nil, buf + i, 1, SYSTEM_PREFERRED_RNG), 'BCryptGenRandom') end
    end
    return ffi.string(buf, n)
end

local sha256Alg
function M.sha256(data)
    data = tostring(data)
    if not sha256Alg then
        local id = ffi.new('uint16_t[7]')
        for i = 1, 6 do id[i - 1] = byte('SHA256', i) end
        local out = ffi.new('void*[1]')
        check(bcrypt.akcl_open(out, id, nil, 0), 'BCryptOpenAlgorithmProvider')
        sha256Alg = out[0]
    end
    local hash = ffi.new('void*[1]')
    check(bcrypt.akcl_create(sha256Alg, hash, nil, 0, nil, 0, 0), 'BCryptCreateHash')
    local digest = ffi.new('uint8_t[32]')
    local fed = bcrypt.akcl_data(hash[0], data, #data, 0)
    local done = fed == 0 and bcrypt.akcl_finish(hash[0], digest, 32, 0) or fed
    bcrypt.akcl_destroy(hash[0])
    check(done, 'SHA-256')
    return M.hex_encode(ffi.string(digest, 32))
end

function M.hex_encode(s) return (s:gsub('.', function(c) return ('%02X'):format(byte(c)) end)) end
function M.hex_decode(s) return (s:gsub('%x%x', function(h) return char(tonumber(h, 16)) end)) end

local B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
local B64_AT = {}
for i = 1, 64 do B64_AT[byte(B64, i)] = i - 1 end

function M.base64_encode(s)
    local out = {}
    for i = 1, #s, 3 do
        local a, b, c = byte(s, i, i + 2)
        local n = a * 65536 + (b or 0) * 256 + (c or 0)
        local function at(shift) local k = band(rshift(n, shift), 63) + 1; return B64:sub(k, k) end
        out[#out + 1] = at(18) .. at(12) .. (b and at(6) or '=') .. (c and at(0) or '=')
    end
    return concat(out)
end

function M.base64_decode(s)
    local out, n, bits = {}, 0, 0
    for i = 1, #s do
        local v = B64_AT[byte(s, i)]
        if v then
            n, bits = band(n, 0xFFFF) * 64 + v, bits + 6
            if bits >= 8 then
                bits = bits - 8
                out[#out + 1] = char(band(rshift(n, bits), 255))
                n = band(n, lshift(1, bits) - 1)
            end
        end
    end
    return concat(out)
end

-- AES-128, encryption only (CFB needs no more)
local SBOX = {}
do
    local p, q = 1, 1
    repeat
        p = band(bxor(p, lshift(p, 1), p >= 128 and 0x11B or 0), 255)
        q = band(bxor(q, lshift(q, 1)), 255)
        q = band(bxor(q, lshift(q, 2)), 255)
        q = band(bxor(q, lshift(q, 4)), 255)
        if q >= 128 then q = bxor(q, 9) end
        local x = q
        for k = 1, 4 do x = bxor(x, band(bor(lshift(q, k), rshift(q, 8 - k)), 255)) end
        SBOX[p] = bxor(x, 0x63)
    until p == 1
    SBOX[0] = 0x63
end
local function xtime(a) return band(bxor(lshift(a, 1), a >= 128 and 0x1B or 0), 255) end

local function expandKey(key)
    local w = { byte(key, 1, 16) }
    local rcon = 1
    for i = 17, 176, 4 do
        local a, b, c, d = w[i - 4], w[i - 3], w[i - 2], w[i - 1]
        if (i - 1) % 16 == 0 then
            a, b, c, d = bxor(SBOX[b], rcon), SBOX[c], SBOX[d], SBOX[a]
            rcon = xtime(rcon)
        end
        w[i], w[i + 1], w[i + 2], w[i + 3] = bxor(w[i - 16], a), bxor(w[i - 15], b), bxor(w[i - 14], c), bxor(w[i - 13], d)
    end
    return w
end

local function encryptBlock(w, block)
    local s = {}
    for i = 1, 16 do s[i] = bxor(block[i], w[i]) end
    for round = 1, 10 do
        local t = {}
        -- SubBytes and ShiftRows: column c, row r from column c + r
        for c = 0, 3 do
            for r = 0, 3 do t[c * 4 + r + 1] = SBOX[s[((c + r) % 4) * 4 + r + 1]] end
        end
        if round < 10 then
            for c = 1, 13, 4 do
                local a, b, d, e = t[c], t[c + 1], t[c + 2], t[c + 3]
                local all = bxor(a, b, d, e)
                t[c], t[c + 1] = bxor(a, all, xtime(bxor(a, b))), bxor(b, all, xtime(bxor(b, d)))
                t[c + 2], t[c + 3] = bxor(d, all, xtime(bxor(d, e))), bxor(e, all, xtime(bxor(e, a)))
            end
        end
        for i = 1, 16 do s[i] = bxor(t[i], w[round * 16 + i]) end
    end
    return s
end

local function cfb(data, key, iv, decrypting)
    key, iv = M.base64_decode(key), M.base64_decode(iv)
    if #key ~= 16 or #iv ~= 16 then error('crypto_lua: the key and iv are 16 bytes, base64', 3) end
    local w, previous, out = expandKey(key), { byte(iv, 1, 16) }, {}
    for i = 1, #data, 16 do
        local pad, input = encryptBlock(w, previous), { byte(data, i, i + 15) }
        local output = {}
        for k = 1, #input do output[k] = bxor(input[k], pad[k]) end
        out[#out + 1] = char(unpack(output))
        previous = decrypting and input or output   -- a short one is the last
    end
    return concat(out)
end

function M.aes_generate_key() return M.base64_encode(randomBytes(16)) end
function M.aes_generate_iv() return M.base64_encode(randomBytes(16)) end
function M.aes_encode(plain, key, iv) return M.base64_encode(cfb(plain, key, iv, false)) end
function M.aes_decode(text, key, iv) return cfb(M.base64_decode(text), key, iv, true) end

return M
