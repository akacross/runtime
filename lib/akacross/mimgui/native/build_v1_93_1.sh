#!/usr/bin/env bash
# Builds ../v1_93_1 (Dear ImGui 1.93.1): cimgui bindings generated against
# imgui v1.93.1, Lua bindings from LuaJIT-ImGui's generator, xrlmdev/mimgui's
# DX9/Win32 glue, and a 32-bit cimguidx9_v1_93_1.dll (mingw, static, no
# runtime DLLs). The same steps as xrlmdev/mimgui's CMakeLists.txt.
# IMGUI_SRC: holds clones `imgui` (v1.93.1) and `mimgui` (xrlmdev, with
# submodules). Needs luajit, patch and i686-w64-mingw32-g++.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$here/../v1_93_1"
src="${IMGUI_SRC:-/mnt/data/Projects/samp/libraries/imgui-1.93.1-src}"
work="$src/work"

pin() {
    local head; head="$(git -C "$1" rev-parse HEAD)"
    [ "$head" = "$2" ] || { echo "$1 is at $head, expected $2" >&2; exit 1; }
}
pin "$src/imgui" 1ddd7ee13d12cf2663ca175141e38398fab39711                      # tag v1.93.1
pin "$src/mimgui" 327a3f0b37183995001a9173df752908188a8f1b                     # 1.92.8 bundle source
pin "$src/mimgui/LuaJIT-ImGui" 72f571e3099db76bb66224ef389064619d9c0f27
pin "$src/mimgui/LuaJIT-ImGui/cimgui" aaac275b4a4a81d200a3c72f8d26ffca06d958d1

rm -rf "$work"
cp -a "$src/mimgui" "$work"
rm -rf "$work/LuaJIT-ImGui/cimgui/imgui"
cp -a "$src/imgui" "$work/LuaJIT-ImGui/cimgui/imgui"
cimgui="$work/LuaJIT-ImGui/cimgui"
imgui="$cimgui/imgui"
out="$work/out"
# 1.93.1 renamed ImGuiTextFilter's ImGuiTextRange to ImGuiTextFilterItem.
sed -i 's/ImGuiTextRange/ImGuiTextFilterItem/g' "$cimgui/imvector_wrappers.h" "$cimgui/imvector_wrappers.cpp" \
    "$work/lua/imgui_post.lua" "$work/lua/imgui_post_cdefs.lua"
mkdir -p "$out" "$work/bin" "$pkg"

# Both generators run `gcc -E`: preprocess for the Windows target.
printf '#!/bin/sh\nexec i686-w64-mingw32-gcc "$@"\n' > "$work/bin/gcc"
chmod +x "$work/bin/gcc"
export PATH="$work/bin:$PATH"

(cd "$cimgui/generator" && luajit generator.lua gcc internal -DIM_NODEBUGSTEP= > "$out/cimgui_generator.log")
(cd "$work/lua" && luajit patch_cimgui.lua && luajit patch_imgui_cursor.lua)
luajit "$work/tools/concat_files.lua" "$out/imgui_post_combined.lua" \
    "$work/lua/imgui_post.lua" "$work/lua/imgui_compat_legacy.lua"
(cd "$work/LuaJIT-ImGui/lua" && luajit generator.lua \
    "$work/lua/imgui_base_cdefs.lua" "$out/cdefs.lua" \
    "$work/lua/imgui_base.lua" "$out/imgui.lua" \
    "$out/imgui_post_combined.lua" "$work/lua/imgui_post_cdefs.lua" > "$out/lua_generator.log")
luajit "$work/tools/inject_imfont_scale.lua" "$out/imgui.lua"
luajit "$here/v1_93_1/package.lua" "$out" "$pkg"

# Upstream's 1.93.1 Win32 backend with mimgui's cursor and input changes.
tr -d '\r' < "$imgui/backends/imgui_impl_win32.cpp" > "$out/imgui_impl_win32.cpp"
patch -s "$out/imgui_impl_win32.cpp" < "$here/v1_93_1/mimgui_win32.patch"

# Upstream's 1.93.1 DX9 backend, saving and restoring only the states it sets
# with a state block recorded once per device instead of a D3DSBT_ALL block per
# call (test_v1_93_1.sh checks it against upstream on a fake device).
tr -d '\r' < "$imgui/backends/imgui_impl_dx9.cpp" > "$out/imgui_impl_dx9.cpp"
patch -s "$out/imgui_impl_dx9.cpp" < "$here/v1_93_1/mimgui_dx9.patch"

impl="$work/imgui-impl/dx9_win32"
# 1.93 renamed ImDrawFlags_RoundCorners* to ImDrawFlags_Round*.
sed 's/ImDrawFlags_RoundCorners/ImDrawFlags_Round/g' "$impl/mimgui_compat.cpp" > "$out/mimgui_compat.cpp"
i686-w64-mingw32-g++ -O2 -std=c++17 -shared -static -s -fno-threadsafe-statics -w \
    -include "$here/v1_93_1/imassert.h" -DIMGUI_DISABLE_OBSOLETE_FUNCTIONS=1 -DIMGUI_IMPL_API= \
    -I"$cimgui" -I"$imgui" -I"$imgui/backends" -I"$work/imgui-impl" -I"$impl" \
    -o "$pkg/cimguidx9_v1_93_1.dll" \
    "$cimgui/cimgui.cpp" "$imgui/imgui.cpp" "$imgui/imgui_draw.cpp" "$imgui/imgui_demo.cpp" \
    "$imgui/imgui_widgets.cpp" "$imgui/imgui_tables.cpp" \
    "$out/imgui_impl_dx9.cpp" "$out/imgui_impl_win32.cpp" \
    "$impl/mimgui_cursor.cpp" "$out/mimgui_compat.cpp" "$here/v1_93_1/exports.cpp" \
    "$here/v1_93_1/cimguidx9.def" -limm32 -ldwmapi -lgdi32 -Wl,--no-insert-timestamp

# IM_ASSERT must log, never abort the game.
text="$(strings "$pkg/cimguidx9_v1_93_1.dll")"
grep -qF 'IM_ASSERT(%s)' <<< "$text" || { echo "IM_ASSERT is not routed to the log" >&2; exit 1; }
# System DLLs and the UCRT only, like core.dll.
imports="$(i686-w64-mingw32-objdump -p "$pkg/cimguidx9_v1_93_1.dll" | sed -n 's/^\s*DLL Name: //p' | tr 'A-Z' 'a-z' | sort -u)"
extra="$(grep -vxE 'kernel32\.dll|user32\.dll|gdi32\.dll|imm32\.dll|dwmapi\.dll|msvcrt\.dll|advapi32\.dll|shell32\.dll|ole32\.dll|api-ms-win-crt-[a-z]+-l1-1-0\.dll' <<< "$imports" || true)"
[ -z "$extra" ] || { echo "unexpected imports: $extra" >&2; exit 1; }
cp "$work/LICENSE" "$pkg/LICENSE"
sha256sum "$pkg"/cimguidx9_v1_93_1.dll "$pkg"/cdefs.lua "$pkg"/imgui.lua
