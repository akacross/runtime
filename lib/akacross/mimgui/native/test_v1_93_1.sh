#!/usr/bin/env bash
# Tests mimgui_dx9.patch: builds v1_93_1/dx9_render_test.cpp against upstream
# imgui_impl_dx9.cpp and against the patched copy, runs both under Wine in a
# throwaway prefix, and compares their DRAW lines (the same draws, states and
# vertex/index bytes). IMGUI_SRC as in build_v1_93_1.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
src="${IMGUI_SRC:-/mnt/data/Projects/samp/libraries/imgui-1.93.1-src}"
imgui="$src/imgui"
work="$(mktemp -d)"
trap 'WINEPREFIX="$work/prefix" wineserver -k 2>/dev/null || true; rm -rf "$work"' EXIT

python3 "$here/../../test/gen_fake_d3d9.py" /usr/i686-w64-mingw32/include/d3d9.h > "$work/fake_d3d9.h"
tr -d '\r' < "$imgui/backends/imgui_impl_dx9.cpp" > "$work/upstream_dx9.cpp"
cp "$work/upstream_dx9.cpp" "$work/patched_dx9.cpp"
patch -s "$work/patched_dx9.cpp" < "$here/v1_93_1/mimgui_dx9.patch"

cxx=(i686-w64-mingw32-g++ -O2 -std=c++17 -static -w -I"$imgui" -I"$imgui/backends" -I"$work")
for f in imgui imgui_draw imgui_widgets imgui_tables; do "${cxx[@]}" -c "$imgui/$f.cpp" -o "$work/$f.o"; done
core=("$work/imgui.o" "$work/imgui_draw.o" "$work/imgui_widgets.o" "$work/imgui_tables.o")
"${cxx[@]}" -o "$work/upstream.exe" "$here/v1_93_1/dx9_render_test.cpp" "$work/upstream_dx9.cpp" "${core[@]}" -limm32
"${cxx[@]}" -DPATCHED -o "$work/patched.exe" "$here/v1_93_1/dx9_render_test.cpp" "$work/patched_dx9.cpp" "${core[@]}" -limm32

export WINEPREFIX="$work/prefix" WINEDEBUG=-all
status=0
(cd "$work" && wine upstream.exe > upstream.txt 2>/dev/null) || status=1
(cd "$work" && wine patched.exe > patched.txt 2>/dev/null) || status=1
tr -d '\r' < "$work/upstream.txt" | grep -v '^DRAW' || true
tr -d '\r' < "$work/patched.txt" | grep -v '^DRAW' || true
tr -d '\r' < "$work/upstream.txt" | grep '^DRAW' > "$work/u.draws" || true
tr -d '\r' < "$work/patched.txt" | grep '^DRAW' > "$work/p.draws" || true
n=$(wc -l < "$work/u.draws")
if [ "$n" -gt 0 ] && cmp -s "$work/u.draws" "$work/p.draws"; then
    echo "draws: $n DRAW lines, identical (draw calls, states at each draw, vertex and index bytes)"
else
    echo "draws: DIFFER"; diff "$work/u.draws" "$work/p.draws" | head -20; status=1
fi
exit $status
