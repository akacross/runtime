#!/usr/bin/env bash
# Builds the 64-bit cimguidx9 of the newer mimgui versions, for ReSAMP's MoonLoader:
#   ./build.sh [1.92.8] [1.93.1]     both by default
# into ../../akacross/mimgui/v<version>/, next to the few Lua files that differ from lib/akacross/mimgui/v<version>
# (made here from those; everything else is that folder's, unchanged). backend.cpp takes the place of the DX9 and Win32
# backends and draws through the plugin's Mimgui_GetHost (ReSAMP plugins/moonloader/libraries/mimgui/host.h).
# IMGUI_SRC: the pinned clones lib/akacross/mimgui/native/build_v1_93_1.sh uses, only read. Needs luajit and
# x86_64-w64-mingw32-g++. Checks that the DLL exports every function cdefs.lua declares.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
src="${IMGUI_SRC:-/mnt/data/Projects/samp/libraries/imgui-1.93.1-src}"
CC=x86_64-w64-mingw32
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT

pin() {
    local head; head="$(git -C "$1" rev-parse HEAD)"
    [ "$head" = "$2" ] || { echo "$1 is at $head, expected $2" >&2; exit 1; }
}
pin "$src/imgui" 1ddd7ee13d12cf2663ca175141e38398fab39711                      # tag v1.93.1
pin "$src/mimgui" 327a3f0b37183995001a9173df752908188a8f1b                     # 1.92.8 bundle source
pin "$src/mimgui/LuaJIT-ImGui/cimgui" aaac275b4a4a81d200a3c72f8d26ffca06d958d1

build() {
    local version="$1" dir="v${1//./_}" w="$work/$1"
    local pkg="$root/lib64/akacross/mimgui/$dir" lua="$root/lib/akacross/mimgui/$dir"
    mkdir -p "$w/LuaJIT-ImGui" "$w/bin" "$w/out" "$pkg"
    cp -a "$src/mimgui/lua" "$src/mimgui/imgui-impl" "$w/"
    cp -a "$src/mimgui/LuaJIT-ImGui/cimgui" "$w/LuaJIT-ImGui/"
    local cimgui="$w/LuaJIT-ImGui/cimgui" impl="$w/imgui-impl/dx9_win32"
    local imgui="$cimgui/imgui"
    if [ "$version" = 1.93.1 ]; then   # as build_v1_93_1.sh: the 1.92.8 glue with 1.93's names
        rm -rf "$imgui"; cp -a "$src/imgui" "$imgui"
        sed -i 's/ImGuiTextRange/ImGuiTextFilterItem/g' "$cimgui/imvector_wrappers.h" "$cimgui/imvector_wrappers.cpp"
        sed -i 's/ImDrawFlags_RoundCorners/ImDrawFlags_Round/g' "$impl/mimgui_compat.cpp"
    fi
    grep -q "IMGUI_VERSION *\"$version\"" "$imgui/imgui.h" || { echo "the sources are not imgui $version" >&2; exit 1; }
    printf '#!/bin/sh\nexec %s-gcc "$@"\n' $CC > "$w/bin/gcc"; chmod +x "$w/bin/gcc"   # the generator runs gcc -E
    (cd "$cimgui/generator" && PATH="$w/bin:$PATH" luajit generator.lua gcc internal -DIM_NODEBUGSTEP= > "$w/out/generator.log")
    (cd "$w/lua" && luajit patch_cimgui.lua && luajit patch_imgui_cursor.lua) > /dev/null

    cat > "$w/out/exports.def" <<DEF
LIBRARY cimguidx9_$dir
EXPORTS
    igGetBackgroundDrawList=igGetBackgroundDrawList_Nil
    igGetForegroundDrawList=igGetForegroundDrawList_Nil
    igGetIO=igGetIO_Nil
DEF
    local dll="$pkg/cimguidx9_$dir.dll" flags objs=() f pids=() p
    flags=(-O2 -std=c++17 -w -fno-threadsafe-statics -include "$root/lib/akacross/mimgui/native/v1_93_1/imassert.h"
        -DIMGUI_DISABLE_OBSOLETE_FUNCTIONS=1 -DIMGUI_IMPL_API= -ffile-prefix-map="$w=." -I"$here" -I"$cimgui" -I"$imgui" -I"$w/imgui-impl" -I"$impl")
    for f in "$cimgui/cimgui.cpp" "$imgui"/imgui{,_draw,_demo,_widgets,_tables}.cpp "$impl/mimgui_cursor.cpp" "$impl/mimgui_compat.cpp" "$here/backend.cpp"; do
        objs+=("$w/out/$(basename "$f" .cpp).o")
        $CC-g++ "${flags[@]}" -c "$f" -o "${objs[-1]}" & pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    $CC-g++ -shared -static -s -o "$dll" "${objs[@]}" "$w/out/exports.def" -limm32 -Wl,--no-insert-timestamp

    # every function the bindings declare
    $CC-objdump -p "$dll" | sed -n 's/^\t*\[ *[0-9]*\] *\(+base\[ *[0-9]*\] *\)\?[0-9a-f]* *//p' | sort -u > "$w/out/exports.txt"
    grep -oE '\b(ig|Im|imgui|mimgui)[A-Za-z0-9_]*\(' "$lua/cdefs.lua" | tr -d '(' | sort -u > "$w/out/declared.txt"
    comm -13 "$w/out/exports.txt" "$w/out/declared.txt" > "$w/out/missing.txt"
    echo "$version: $(wc -l < "$w/out/declared.txt") functions declared, $(wc -l < "$w/out/missing.txt") not in the DLL"
    head -20 "$w/out/missing.txt"

    # win32.lua: the game's display scale (v1_72's); dx9.lua: WM_CHAR in the server's charset
    cp "$root/lib64/akacross/mimgui/v1_72/win32.lua" "$pkg/win32.lua"
    sed -i "s/v1_72's/$dir's/; s/ImGui 1.72 and its/ImGui and its/" "$pkg/win32.lua"
    python3 -I - "$lua/dx9.lua" "$pkg/dx9.lua" "$dir" <<'PY'
import sys
s = open(sys.argv[1], newline='').read().replace('\r\n', '\n')
def once(old, new):
    global s
    assert s.count(old) == 1, old
    s = s.replace(old, new)
once('''typedef unsigned short wchar_t;
int __stdcall MultiByteToWideChar(unsigned int CodePage, unsigned long dwFlags, const char* lpMultiByteStr, int cbMultiByte, wchar_t* lpWideCharStr, int cchWideChar);
''', 'unsigned int ImGui_ImplWin32_CharToUnicode(unsigned int character);\n')
once('''    -- GTA:SA uses ANSI WM_CHAR; convert system code page to UTF-16 before ImGui backend.
    if msg == 0x0102 then -- WM_CHAR
        if wparam < 256 then
            local char = ffi.new('char[1]', wparam)
            local wchar = ffi.new('wchar_t[1]', 0)
            if ffi.C.MultiByteToWideChar(0, 0, char, 1, wchar, 1) > 0 then
                wparam = wchar[0]
            end
        end
    end
''', '''    if msg == 0x0102 then -- WM_CHAR: the server's charset
        wparam = lib.ImGui_ImplWin32_CharToUnicode(wparam)
    end
''')
open(sys.argv[2], 'w').write("-- 64-bit: installed over lib/akacross/mimgui/%s's dx9.lua (install-mods.sh), made from it by\n"
    "-- lib64/native/mimgui/build.sh. The DLL draws through ReSAMP. The rest is that file but for WM_CHAR.\n" % sys.argv[3] + s)
PY
    sha256sum "$dll"
}
for v in ${@:-1.92.8 1.93.1}; do build "$v"; done
