#!/usr/bin/env bash
# Builds ../net.dll (32-bit, no runtime DLLs) against a static Schannel libcurl.
# CURL_PREFIX: libcurl's install prefix (include/, lib/libcurl.a).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
prefix="${CURL_PREFIX:-/mnt/data/Projects/samp/libraries/curl-src/i686}"
i686-w64-mingw32-gcc -O2 -shared -static -s -Wall -Wextra \
    -I"$prefix/include" -o "$here/../net.dll" "$here/net.c" \
    "$prefix/lib/libcurl.a" -lsecur32 -lbcrypt -ladvapi32 -lcrypt32 -lws2_32 -liphlpapi
