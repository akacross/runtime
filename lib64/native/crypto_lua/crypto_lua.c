/* crypto_lua.dll for the 64-bit MoonLoader: what the akacross mods use of the 32-bit crypto_lua.dll (Crypto++), reading
 * and writing the same data. ReSAMP's MoonLoader doesn't export Lua's C API, so these are plain functions and
 * lib64/crypto_lua.lua gives them their names through ffi. Built by build.sh.
 *
 * Sizes are in bytes, output buffers are the caller's. Randomness and SHA-256 are Windows' (bcrypt.dll). */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <bcrypt.h>
#include <stdint.h>
#include <string.h>

#define API __declspec(dllexport)

/* ---------------------------------------------------------------- hex */

/* out: size * 2 */
API void akcl_hex_encode(const uint8_t* in, size_t size, char* out)
{
    static const char digits[] = "0123456789ABCDEF";
    for (size_t i = 0; i < size; i++)
    {
        out[i * 2] = digits[in[i] >> 4];
        out[i * 2 + 1] = digits[in[i] & 15];
    }
}

static int hex_value(uint8_t c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    c |= 0x20;
    return c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
}

/* out: size at most, the length is returned. What isn't a pair of digits stays as it is */
API size_t akcl_hex_decode(const uint8_t* in, size_t size, uint8_t* out)
{
    size_t n = 0;
    for (size_t i = 0; i < size;)
    {
        const int high = hex_value(in[i]);
        const int low = i + 1 < size ? hex_value(in[i + 1]) : -1;
        if (high >= 0 && low >= 0)
        {
            out[n++] = (uint8_t)(high << 4 | low);
            i += 2;
        }
        else
            out[n++] = in[i++];
    }
    return n;
}

/* ---------------------------------------------------------------- base64 */

/* out: (size + 2) / 3 * 4 */
API void akcl_base64_encode(const uint8_t* in, size_t size, char* out)
{
    static const char digits[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for (size_t i = 0; i < size; i += 3)
    {
        const size_t left = size - i;
        const uint32_t n = (uint32_t)in[i] << 16 | (left > 1 ? (uint32_t)in[i + 1] << 8 : 0) | (left > 2 ? in[i + 2] : 0);
        *out++ = digits[n >> 18];
        *out++ = digits[n >> 12 & 63];
        *out++ = left > 1 ? digits[n >> 6 & 63] : '=';
        *out++ = left > 2 ? digits[n & 63] : '=';
    }
}

static int base64_value(uint8_t c)
{
    if (c >= 'A' && c <= 'Z')
        return c - 'A';
    if (c >= 'a' && c <= 'z')
        return c - 'a' + 26;
    if (c >= '0' && c <= '9')
        return c - '0' + 52;
    return c == '+' ? 62 : c == '/' ? 63 : -1;
}

/* out: size / 4 * 3 + 3 at most, the length is returned. Anything but the 64 digits is skipped (line breaks, padding) */
API size_t akcl_base64_decode(const uint8_t* in, size_t size, uint8_t* out)
{
    size_t n = 0;
    uint32_t value = 0;
    int bits = 0;
    for (size_t i = 0; i < size; i++)
    {
        const int v = base64_value(in[i]);
        if (v < 0)
            continue;
        value = value << 6 | (uint32_t)v;
        bits += 6;
        if (bits >= 8)
        {
            bits -= 8;
            out[n++] = (uint8_t)(value >> bits);
            value &= (1u << bits) - 1;
        }
    }
    return n;
}

/* ---------------------------------------------------------------- random, sha-256: 0 or an NTSTATUS */

/* no zero bytes: the 32-bit DLL crashes on a key with one in it, so a key made here works there */
API int32_t akcl_random(uint8_t* out, uint32_t size)
{
    NTSTATUS status = BCryptGenRandom(NULL, out, size, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
    for (uint32_t i = 0; i < size && status == 0; i++)
        while (out[i] == 0 && status == 0)
            status = BCryptGenRandom(NULL, out + i, 1, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
    return status;
}

/* out: 32. One handle for the process, whichever thread (lanes) comes first */
API int32_t akcl_sha256(const uint8_t* in, size_t size, uint8_t* out)
{
    static BCRYPT_ALG_HANDLE volatile s_algorithm;
    NTSTATUS status;
    if (!s_algorithm)
    {
        BCRYPT_ALG_HANDLE algorithm = NULL;
        status = BCryptOpenAlgorithmProvider(&algorithm, BCRYPT_SHA256_ALGORITHM, NULL, 0);
        if (status != 0)
            return status;
        if (InterlockedCompareExchangePointer((PVOID volatile*)&s_algorithm, algorithm, NULL) != NULL)
            BCryptCloseAlgorithmProvider(algorithm, 0);
    }
    BCRYPT_HASH_HANDLE hash = NULL;
    status = BCryptCreateHash(s_algorithm, &hash, NULL, 0, NULL, 0, 0);
    if (status != 0)
        return status;
    while (size > 0 && status == 0)
    {
        const ULONG part = size > 0x40000000 ? 0x40000000 : (ULONG)size;
        status = BCryptHashData(hash, (PUCHAR)in, part, 0);
        in += part;
        size -= part;
    }
    if (status == 0)
        status = BCryptFinishHash(hash, out, 32, 0);
    BCryptDestroyHash(hash);
    return status;
}

/* ---------------------------------------------------------------- aes-128 in cfb mode (128-bit segments) */

static const uint8_t s_sbox[256] = {
    0x63, 0x7C, 0x77, 0x7B, 0xF2, 0x6B, 0x6F, 0xC5, 0x30, 0x01, 0x67, 0x2B, 0xFE, 0xD7, 0xAB, 0x76,
    0xCA, 0x82, 0xC9, 0x7D, 0xFA, 0x59, 0x47, 0xF0, 0xAD, 0xD4, 0xA2, 0xAF, 0x9C, 0xA4, 0x72, 0xC0,
    0xB7, 0xFD, 0x93, 0x26, 0x36, 0x3F, 0xF7, 0xCC, 0x34, 0xA5, 0xE5, 0xF1, 0x71, 0xD8, 0x31, 0x15,
    0x04, 0xC7, 0x23, 0xC3, 0x18, 0x96, 0x05, 0x9A, 0x07, 0x12, 0x80, 0xE2, 0xEB, 0x27, 0xB2, 0x75,
    0x09, 0x83, 0x2C, 0x1A, 0x1B, 0x6E, 0x5A, 0xA0, 0x52, 0x3B, 0xD6, 0xB3, 0x29, 0xE3, 0x2F, 0x84,
    0x53, 0xD1, 0x00, 0xED, 0x20, 0xFC, 0xB1, 0x5B, 0x6A, 0xCB, 0xBE, 0x39, 0x4A, 0x4C, 0x58, 0xCF,
    0xD0, 0xEF, 0xAA, 0xFB, 0x43, 0x4D, 0x33, 0x85, 0x45, 0xF9, 0x02, 0x7F, 0x50, 0x3C, 0x9F, 0xA8,
    0x51, 0xA3, 0x40, 0x8F, 0x92, 0x9D, 0x38, 0xF5, 0xBC, 0xB6, 0xDA, 0x21, 0x10, 0xFF, 0xF3, 0xD2,
    0xCD, 0x0C, 0x13, 0xEC, 0x5F, 0x97, 0x44, 0x17, 0xC4, 0xA7, 0x7E, 0x3D, 0x64, 0x5D, 0x19, 0x73,
    0x60, 0x81, 0x4F, 0xDC, 0x22, 0x2A, 0x90, 0x88, 0x46, 0xEE, 0xB8, 0x14, 0xDE, 0x5E, 0x0B, 0xDB,
    0xE0, 0x32, 0x3A, 0x0A, 0x49, 0x06, 0x24, 0x5C, 0xC2, 0xD3, 0xAC, 0x62, 0x91, 0x95, 0xE4, 0x79,
    0xE7, 0xC8, 0x37, 0x6D, 0x8D, 0xD5, 0x4E, 0xA9, 0x6C, 0x56, 0xF4, 0xEA, 0x65, 0x7A, 0xAE, 0x08,
    0xBA, 0x78, 0x25, 0x2E, 0x1C, 0xA6, 0xB4, 0xC6, 0xE8, 0xDD, 0x74, 0x1F, 0x4B, 0xBD, 0x8B, 0x8A,
    0x70, 0x3E, 0xB5, 0x66, 0x48, 0x03, 0xF6, 0x0E, 0x61, 0x35, 0x57, 0xB9, 0x86, 0xC1, 0x1D, 0x9E,
    0xE1, 0xF8, 0x98, 0x11, 0x69, 0xD9, 0x8E, 0x94, 0x9B, 0x1E, 0x87, 0xE9, 0xCE, 0x55, 0x28, 0xDF,
    0x8C, 0xA1, 0x89, 0x0D, 0xBF, 0xE6, 0x42, 0x68, 0x41, 0x99, 0x2D, 0x0F, 0xB0, 0x54, 0xBB, 0x16,
};

static uint8_t xtime(uint8_t a)
{
    return (uint8_t)(a << 1 ^ (a >> 7) * 0x1B);
}

static void expand_key(const uint8_t key[16], uint8_t w[176])
{
    uint8_t rcon = 1;
    memcpy(w, key, 16);
    for (int i = 16; i < 176; i += 4)
    {
        uint8_t t[4] = {w[i - 4], w[i - 3], w[i - 2], w[i - 1]};
        if (i % 16 == 0)
        {
            const uint8_t first = t[0];
            t[0] = s_sbox[t[1]] ^ rcon;
            t[1] = s_sbox[t[2]];
            t[2] = s_sbox[t[3]];
            t[3] = s_sbox[first];
            rcon = xtime(rcon);
        }
        for (int k = 0; k < 4; k++)
            w[i + k] = w[i - 16 + k] ^ t[k];
    }
}

/* cfb needs the cipher's forward direction alone */
static void encrypt_block(const uint8_t w[176], const uint8_t in[16], uint8_t out[16])
{
    uint8_t s[16], t[16];
    for (int i = 0; i < 16; i++)
        s[i] = in[i] ^ w[i];
    for (int round = 1; round <= 10; round++)
    {
        /* SubBytes and ShiftRows: column c, row r from column c + r */
        for (int c = 0; c < 4; c++)
            for (int r = 0; r < 4; r++)
                t[c * 4 + r] = s_sbox[s[(c + r) % 4 * 4 + r]];
        if (round < 10)
            for (int c = 0; c < 16; c += 4)
            {
                const uint8_t a = t[c], b = t[c + 1], d = t[c + 2], e = t[c + 3], all = a ^ b ^ d ^ e;
                t[c] = a ^ all ^ xtime(a ^ b);
                t[c + 1] = b ^ all ^ xtime(b ^ d);
                t[c + 2] = d ^ all ^ xtime(d ^ e);
                t[c + 3] = e ^ all ^ xtime(e ^ a);
            }
        for (int i = 0; i < 16; i++)
            s[i] = t[i] ^ w[round * 16 + i];
    }
    memcpy(out, s, 16);
    SecureZeroMemory(s, sizeof(s));
    SecureZeroMemory(t, sizeof(t));
}

/* out: size, not in's memory */
API void akcl_aes128_cfb(const uint8_t* in, size_t size, const uint8_t key[16], const uint8_t iv[16], int32_t decrypt, uint8_t* out)
{
    uint8_t w[176], pad[16];
    const uint8_t* previous = iv;
    expand_key(key, w);
    for (size_t i = 0; i < size; i += 16)
    {
        const size_t part = size - i < 16 ? size - i : 16; /* a short one is the last */
        encrypt_block(w, previous, pad);
        for (size_t k = 0; k < part; k++)
            out[i + k] = in[i + k] ^ pad[k];
        previous = (decrypt ? in : out) + i;
    }
    SecureZeroMemory(w, sizeof(w));
    SecureZeroMemory(pad, sizeof(pad));
}
