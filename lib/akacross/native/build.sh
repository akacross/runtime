#!/usr/bin/env bash
# Builds ../core.dll (32-bit, no runtime DLLs) with mingw.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
i686-w64-mingw32-g++ -O2 -std=c++17 -shared -static -s -Wall -Wextra \
    -Wl,--no-insert-timestamp -o "$here/../core.dll" "$here/core.cpp"
