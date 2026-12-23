#!/usr/bin/env bash
# Builds lib64/crypto_lua.dll (64-bit). Needs x86_64-w64-mingw32-gcc. Imports system DLLs only.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="${1:-$here/../../crypto_lua.dll}"
x86_64-w64-mingw32-gcc -std=c11 -O2 -Wall -Wextra -Werror -shared -static -s -fno-ident -o "$out" "$here/crypto_lua.c" \
    -lbcrypt -Wl,--no-insert-timestamp
imports="$(x86_64-w64-mingw32-objdump -p "$out" | sed -n 's/^\s*DLL Name: //p' | tr 'A-Z' 'a-z')"
if grep -vxE 'kernel32\.dll|bcrypt\.dll|msvcrt\.dll|api-ms-win-crt-[a-z]+-l1-1-0\.dll' <<< "$imports"; then echo "unexpected imports" >&2; exit 1; fi
sha256sum "$out"
