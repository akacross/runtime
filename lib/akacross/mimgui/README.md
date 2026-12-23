# Versioned mimgui

`require('mimgui')` is the unmodified THE-FYP **v1.7.1** release, built on Dear
ImGui **1.72**. Its six runtime files are restored byte for byte.

Akacross scripts use `require('akacross.mimgui')`. The default is the preserved
modified **1.72** build (wrapper `_VERSION = '1.7.2'`), including `DeferPresent`,
`RenderForeign`, and the DX9 context handling. Change `version` in
[`settings.lua`](settings.lua) to `1.92.8` to select the newer build, then restart
the game so every script, including the shared overlay host, uses that choice.
Existing `config/mimgui` settings were copied to the private 1.72 configuration
directory during this migration; the original settings remain available to stock
mimgui.

For a single script, select a version **before loading any UI modules**:

```lua
local imgui = require('akacross.mimgui.loader').load('1.92.8')
-- Later require('akacross.mimgui') calls return this same instance.
```

The packages are also available directly as `akacross.mimgui.v1_72` and
`akacross.mimgui.v1_92_8` for standalone scripts. Use the selector when importing
the shared akacross UI modules. `_IMGUI_VERSION` reports the Dear ImGui version;
`_VERSION` reports the wrapper version.

| Package | DLL | Configuration directory |
| --- | --- | --- |
| `mimgui` | `lib/mimgui/cimguidx9.dll` | `config/mimgui` |
| `akacross.mimgui.v1_72` | `v1_72/cimguidx9_v1_72.dll` | `config/akacross.mimgui.v1_72` |
| `akacross.mimgui.v1_92_8` | `v1_92_8/cimguidx9_v1_92_8.dll` | `config/akacross.mimgui.v1_92_8` |
| `akacross.mimgui.v1_93_1` | `v1_93_1/cimguidx9_v1_93_1.dll` | `config/akacross.mimgui.v1_93_1` |

Each version has separate Lua module names, DLL names, and ImGui configuration
files. Different MoonLoader scripts have separate Lua states and can select
different versions. Within one Lua state, LuaJIT's FFI types and metatypes are
shared: load only one ImGui binding and reload the script to switch. The guard
rejects mixed loads before registering conflicting types. Stock mimgui remains
available to other scripts that do not load an akacross build.

The draw-list strokes (`AddRect`, `AddPolyline`, `PathStroke`,
`AddRectFilled`, `PathRect`) take both the 1.93 and the 1.72 argument order on
every build (see [Which API to write](#which-api-to-write)). This replaces the
newer bundle's numeric argument guessing, which could round one corner, drop
the minimap border, or pass invalid stroke flags to native ImGui.
`AddImage` and `AddImageQuad` also adapt legacy texture handles without probing
`handle[0]` in `pcall` on every draw. The new ABI receives a by-value scratch
reference; dynamic atlas references keep their live `_TexData` pointer.

The 1.92.8 package includes xrlmdev's upstream legacy compatibility wrappers.
Its six upstream `_c` struct tags are renamed to their canonical names (such as
`struct ImVec2` and `struct ImVec4`) so carbJsonConfig can load saved 1.72 values
and write compatible type labels. This changes LuaJIT type names only; native
layouts and DLL entry points are unchanged.
Application settings keep their existing `config/<mod>` paths across both
versions. `carbJsonConfig` also accepts either vector-tag spelling and writes
canonical labels, including when loading an unmodified upstream binding.
An incomplete config load blocks saving that table, so skipped fields cannot
be overwritten with defaults. A successful reload or explicit config reset
allows saves again.
Both bundles now carry the deferred-rendering extensions `DeferPresent` and
`RenderForeign`, so cross-mod window compositing works on either. It is still
same-version only: `ImDrawData`'s layout is not stable across ImGui releases,
so the overlay host compares `_IMGUI_VERSION` and refuses a pointer from a
different build, and those producers render locally instead. Existing UI and
font behavior on 1.92.8 still needs in-game validation before making it the
default.
Both also offer `OnUpdate(cb)` (run at the start of the updater tick, before
the Conditions) and `OnWindowMessage(cb)` (run first in mimgui's message
handler), so a module like `akacross.cursor` needs no lua_thread or handler
of its own.

A subscription can also shorten the updater's work (both versions): `CanHold`/
`OnHold` (HOLD: no frame is built, the overlay host paints the last one),
`Idle` (IDLE: nothing can show until a window opens, so the tick is skipped)
and `Sleep`/`OnSleep`/`OnStop` (SLEEP: the updater waits until the next redraw
is due instead of ticking every frame). `akacross.app` answers all of them.

## Which API to write

New and ported UI code targets the **1.93.1 API**. The loader applies
[`compat193.lua`](compat193.lua) so that code also runs on 1.92.8 and 1.72:

| 1.93.1 | On 1.72 |
| --- | --- |
| `PushID(x)`, `RadioButton`, `MenuItem`, `TreeNode`, `PushStyleVar`, `GetID` (type-dispatched) | dispatched to `PushIDInt`/`PushIDStr`/… |
| `PushID_Int`, `Combo_Str`, `RadioButton_IntPtr`, … | the 1.72 spelling without the underscore |
| `BeginChild(id, size, ChildFlags.Borders \| FrameStyle \| AlwaysUseWindowPadding)` | border bool, frame colours and padding pushed for the child |
| `PushFont(font, size)` | the baked font, scaled with `SetWindowFontScale` until `PopFont` |
| `DrawFlags.Round*`, `ChildFlags`, `MouseButton`, `TabItemFlags`, `Col.TabSelected` | 1.93 values, translated where 1.72 differs |
| `AddRect(a, b, col, rounding, thickness, flags)`, `AddPolyline(..., thickness, flags)`, `PathStroke(col, thickness, flags)`, `AddRectFilled(..., flags)` | the 1.72 corner mask and closed bool |
| `AddNgon`, `AddBezierCubic`/`Quadratic`, `AddCircle` with automatic segments, trailing `flags` | emulated |

What 1.72 does not have (tables, multi-select, dynamic font sizes beyond
scaling, `ImTextureRef`) stays missing: feature-test it (`if imgui.BeginTable then`).
`ImDrawFlags_Stroke*` placement means nothing below 1.93.

The draw-list strokes accept both argument orders on every build, told apart
by shape: a 6th argument that is 1.93 flags (0 or a multiple of 16) or a
non-integer 5th means 1.93, a nil 5th or a boolean `closed` means 1.72, and
five arguments are 1.93 (`thickness`). So unported mods keep working while
their shared libraries move. `mimgui_compat193_test.lua` checks the shapes, the
1.72 C arguments, and that every name `lib/akacross` calls exists on 1.93.1
and on 1.72 with the layer.

### Fonts

1.92.8 and 1.93.1 draw any size from one face; 1.72 draws a face at the size
it was baked at. `akacross.font_atlas.dynamicFonts()` tells them apart.

- `akacross.app` builds its faces once. On a UI-scale change the dynamic
  builds set each face's `LegacySize` (and `style.FontSizeBase`) in place:
  no atlas clear, no texture rebuild, and `PushFont(app:font(name))` draws at
  the new size. 1.72 clears and re-bakes as before. An app with a custom
  `fonts.build` always re-bakes.
- `app:fontSize(name)` is a face's current pixel size, for
  `imgui.PushFont(font, size)`; window pushers take `:font(ptr, size)`.
- `akacross.draw_imgui` (HUD text) keeps one face per file on the dynamic
  builds and draws each size from it at once: no settle delay, no compaction,
  no font cap per size. 1.72 bakes per size.
- On 1.72, `PushFont(font, size)` with a size other than the baked one scales
  the window's font (blurrier); bake the sizes a 1.72 player needs.

`font_atlas_test.lua`, `draw_imgui_dynamic_test.lua` and, under Wine,
`mimgui_fonts_native_test.lua` cover both paths.

## Running 1.72-era code on the newer builds

[`compat72.lua`](compat72.lua) keeps unported code running: it bridges the
names cimgui renamed, and the loader applies it on 1.92.8 and 1.93.1. The
shared runtime and every mod in this tree now speak the 1.93.1 API
(`mimgui_compat193_test.lua` sweeps them), so compat72 only serves releases
and third-party scripts that have not moved yet. Most of the
difference is naming rather than behaviour:

| 1.72 | 1.92.8 | Handled by |
| --- | --- | --- |
| `require('mimgui')` | `require('mimgui.new')` | the selector: `require('akacross.mimgui')` either way |
| `imgui.DrawCornerFlags` | `imgui.DrawFlags` | `ImGuiEnumRemap` in the bundle's `init.lua` |
| `imgui.PushFont(font)` | `PushFont(font, size)` | argument shim in the bundle's `imgui.lua` |
| `ImTextureID` | `ImTextureRef` | upstream keeps `ImTextureID` working |
| `imgui.GetGlyphRangesCyrillic()` | same | restored when the bundle is built |
| `BeginChild(id, size, bool, flags)` | third argument is `ChildFlags` | upstream still accepts `true`/`false` |
| `PushIDStr`, `ComboStr`, `MenuItemBool`, … | `PushID_Str`, `Combo_Str`, `MenuItem_Bool`, … | `compat72.lua` |
| `GetWindowPos_nonUDT2`, … | `GetWindowPos`, … | `compat72.lua` |

The suffix change is cimgui's overload disambiguation: 1.72 glued it on,
1.92.8 separates it with an underscore. The `_nonUDT2` variants returned small
structs through an out-parameter; the newer binding returns them by value, so
the plain name already behaves the way the old `_nonUDT2` one did. Both are
therefore plain aliases.

Name aliases in `compat72.lua` never overwrite a name the bundle already
defines. Stroke and image adapters intentionally replace wrappers with
corrected argument handling. `mimgui_compat72_test.lua` checks that every
bridged name was really in 1.72, really exists in 1.92.8 under the mapped
name, and that **no** 1.72 name is left unbridged - a typo in either column
would otherwise only surface as a nil call in game.

The image adapters also remove per-call exception probes and temporary
texture references from `Image`/`ImageWithBg`, and preserve legacy image
tints. See [the skin performance investigation](../../../docs/MIMGUI_SKIN_PERFORMANCE.md)
for native measurements, migration notes and in-game profiling commands.

## 1.93.1 (testing only)

`v1_93_1` is Dear ImGui **1.93.1** with the same Lua wrapper and akacross
extensions as 1.92.8. It is not in the release manifest and `settings.lua`
does not offer it; load it per script with
`require('akacross.mimgui.loader').load('1.93.1')`
([`tests/mimgui_1931_test.lua`](../../../tests/mimgui_1931_test.lua) does).
compat72 applies to it as to 1.92.8.

[`native/build_v1_93_1.sh`](native/build_v1_93_1.sh) rebuilds the whole
package from pinned clones (imgui v1.93.1, xrlmdev/mimgui and its
LuaJIT-ImGui/cimgui submodules): cimgui's generator is run against 1.93.1 with
the mingw preprocessor, LuaJIT-ImGui's generator writes the Lua, and
`i686-w64-mingw32-g++` builds a static DLL that imports only system DLLs and
the UCRT, like `core.dll`. D3DX is found at run time. A failed `IM_ASSERT` does
not abort the game: each failing check is written once to
`logs\mimgui_1931_asserts.log` (the 1.72 and 1.92.8 DLLs compile asserts out). The output is
byte-reproducible; [`SOURCES.json`](SOURCES.json) has the pins and hashes.

What 1.72-era code meets on 1.93.1 beyond 1.92.8:

- Draw-list strokes follow 1.93's geometry: `AddLine` loses its +0.5 offset,
  closed shapes stroke inside, `AddCircle` keeps its full radius. Lines and
  thin outlines can move by half a pixel. `io.ConfigDebugDrawListDefaultsToStrokeLegacy`
  (or `ImDrawFlags_StrokeLegacy` per call) restores the old placement.
- `ImDrawFlags_RoundCorners*` is `ImDrawFlags_Round*`, `ImDrawListFlags_*`
  merged into `ImDrawFlags_*`. The package declares the old names, and
  `imgui.DrawCornerFlags` maps to the new ones.
- `ImDrawData.CmdListsCount` is gone: use `CmdLists.Size`.
- `SetColorEditOptions` is gone (compat72 writes `io.ConfigColorEditFlags`);
  `ImGuiTextRange` is `ImGuiTextFilterItem` (compat72 aliases it).
- `StyleColorsDark` is greyer, and the DX9 backend sends pre-transformed
  vertices (faster with software vertex processing).

## 64-bit MoonLoader (ReSAMP)

The same three versions and `settings.lua` choice. 1.72 is compiled into
ReSAMP's MoonLoader. 1.92.8 and 1.93.1 are 64-bit DLLs in
`runtime/lib64/akacross/mimgui/`, built by
[`lib64/native/mimgui/build.sh`](../../../lib64/native/mimgui/build.sh) from the
sources above; they draw through the plugin's `Mimgui_GetHost` instead of
D3D9. `cdefs.lua`, `imgui.lua` and `init.lua` are the 32-bit packages' own.
With a DLL missing or a plugin without that export, the loader prints why and
uses 1.72 (`loader.fallback`).

## carbJsonConfig

`require('carbJsonConfig')` stays the unmodified upstream library, the same way
stock `mimgui` does. akacross code requires
[`akacross.carbJsonConfig`](../carbJsonConfig.lua) instead.

The fork exists because of this dual build: cjc persists a cdata value's full
struct tag as the config's type label, and upstream 1.92.8 names its vector
tags `ImVec2_c` / `ImVec4_c`. Without normalising, a config written under one
build would not load under the other and would silently fall back to defaults.
The fork canonicalises those two tags on read and write, and additionally
refuses to save a table whose load reported problems, so a partial read cannot
overwrite good settings.

[`SOURCES.json`](SOURCES.json) records the source URLs, latest inspected commit,
original snapshot hashes, and installed bundle hashes. The newer version is
**1.92.8**, as named by [xrlmdev/mimgui](https://github.com/xrlmdev/mimgui), not
1.98.2. The native DLL and generated bindings come from the same release asset;
they must be updated together. The release manifest generator includes both
bundles and treats their native files as matched vendor dependencies.

Validation: all three DLLs loaded with 32-bit Windows LuaJIT under Wine. The
native smoke check verifies the reported version, ImGui structure sizes, context
creation, vector operations, ABGR conversion, and rejection of mixed versions.
Run `lib/akacross/test/mimgui_native_test.lua` with argument `stock`, `1.72`,
`1.92.8` or `1.93.1` in separate Windows LuaJIT processes. It stubs the
MoonLoader memory patch and does not initialize DirectX or simulate in-game
input; for the newer builds it also builds two whole frames.
`lib/akacross/test/mimgui_dx9_test.lua` draws through the DX9 backend on a real
D3D9 device (Wine's) and checks the backbuffer.
