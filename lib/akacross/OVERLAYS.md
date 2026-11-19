# Central HUD overlays

`hud.lua` (native or ImGui) and Autobind's text elements send drawing data to
`overlay_host.lua`. MoonLoader loads that owner on the first `import()` call.
No file naming or script load order is needed.

Higher priorities draw on top. In game:

```
/overlaylayer
/overlaylayer hud:main 300
/overlaylayer autobind:elements 100
/overlaylayer hud:main reset
```

`/layout` toggles the global layout edit (`akacross.window` 0.10.0): every
mod's on-screen elements move and resize at once, with a banner drawn by the
host until Escape, `/layout` again or a mod's Done ends it.

The default priorities are `hud:main = 100` and `autobind:elements = 200`.
Overrides persist in `config/akacross/overlay_layers.json`. Equal priorities
sort by stream name, script path, script ID, then primitive submission order.

The owner draws the **previous game frame** for every participant. This adds
one frame of latency and prevents scripts before/after the owner from submitting
different generations into the same displayed frame. Missing frames expire;
unloaded scripts are removed immediately. Pause, scoreboard, hidden chat and F10
suppress buffered drawing immediately. Producers reconnect after an owner reload
and draw locally while the owner is unavailable; ordering is unavailable during
that fallback. There are no per-frame filesystem writes.

Native and ImGui remain selectable in the HUD. Native-only frames use the
existing native renderer. When any participating overlay submits ImGui commands,
the owner composites **all** participating overlays into one ImGui draw list in
priority order. Native producers such as Autobind do not need an ImGui mode.
The owner recreates fonts and textures from descriptions; native handles,
pointers and callbacks do not cross Lua states. Native rectangles keep square
corners, and text keeps its family, size, flags and colour tags, using the
ImGui backend's existing native-font calibration. Text rasterization and exact
glyph widths can differ slightly in mixed mode. The host has
no interactive windows, disables ImGui input handling, and permanently opts out
of Win32 cursor changes and ImGui software cursor drawing.

Frames that do not change are not redrawn (2026-10-09/10, [docs/PERF.md](../../docs/PERF.md)):
a producer whose commands equal the last accepted ones sends a keep, not the
list (`overlay_client:send`), and the owner reuses its sorted list; a central
pass with `draw.attach{refresh}` is recorded only that often. The owner's own
ImGui frame is deferred into the window composite and held while the stream
list is the one it painted last frame.

A changed frame costs little (owner 0.7.0, client 0.2.0): when only some
commands changed, the producer sends just those as a patch of its last packet,
and every packet travels in a flat text format instead of JSON (an older owner
gets JSON and full packets). The owner keeps one row per command until that
command changes. A frame where one stream changed reuses every other row: no
copy in collect, no re-preparation in the painter, and the streams are merged
in paint order, not sorted.

## Windows: order and input

Scripts that attach an `akacross.window` registry hand their finished ImGui
frame to the owner, which draws every script's windows in layer order, with
the last-clicked script on top among equal layers. Every ImGui context is fed
the same mouse, so the owner also decides input. Before a click, the wheel or
the mouse position reaches a script's context, the `akacross.mimgui.gate`
installed by the loader asks the owner (`coveredAt`) whether another script's
window is on top at that point. If it is, that context sees nothing, so
buttons under the top window cannot be pressed and do not highlight. A press
keeps its route until it is released, so dragging a window across another
still works. Without the owner, every message is delivered as before. The
position is asked about only while the pointer can touch something of the
script's (a pointer up for it, a layout edit, a toast, or one of its windows
within 16 px); clicks and the wheel always ask.

The windows are drawn in ONE render call (host 0.5.0): with 1.72 draw data the
owner builds a single `ImDrawData` holding every producer's draw lists - its own
first - in paint order, so the DX9 renderer captures the device state and uploads
vertices once, not once per script. A script whose windows are held (mimgui
HOLD: `refresh`/`idle` in `akacross.window`) asks the owner to paint its last
frame again (`hold`); that frame's window declarations are renewed with it, so
it still owns its clicks. A frame is painted one more frame after its present
(dispatch order can put a producer after the owner); every stored frame is
forgotten on device lost/reset, because its draw data points at textures the
reset released.

A script that wants no pointer need not tick every frame (mimgui SLEEP, host
0.9.0): it `stick`s its held frame once, which the owner then paints on every
frame - renewing its declarations - until the next `present` or a `release`,
and its updater sleeps until the next redraw is due (at most `app.SLEEP_MS`,
16 ms). It releases when it has nothing to show. With nothing to show (no
window visible, no toast or pointer) it looks again every `app.IDLE_MS`
(33 ms): a tick costs about the same however little it does, so a menu opens,
or an overlay whose conditions turn true shows, up to two 60 Hz frames late. An older owner has no
`stick`, and the script holds frame by frame as before. A frame or stream
already stuck is not stuck, held or kept again (client 0.2.6): nothing crosses
to the owner until it changes.

A `present` renews the script's window declarations too (host 0.9.3,
`presentRenews`), so a client tells the owner about a window only when its
layer, box or visibility changed, and once a second all the same. A script
whose frames the owner does not take, or an older owner, is told every frame.

Command streams stick the same way (`stickStream` / `releaseStream`): a stuck
stream's last packet is painted, and kept, until a newer one or a release.
`akacross.draw` does it for its pass. A producer calling `client:send()` itself
opts in with `client:sticky(true)`, and must then `releaseStream()` on every
present it does not draw, or its last packet stays on screen.

## Integrating another primitive HUD

With `akacross.draw`, opt in before attaching the pass:

```lua
draw.central('my_script:overlay', 150)
draw.attach(drawOverlay, overlayVisible)
-- Inside drawOverlay, offsets can order individual elements across streams:
draw.layer(0)
draw.box(10, 10, 100, 20, 0xAA000000)
draw.layer(10)
draw.text(font, 'Example', 12, 12, -1)
```

Layers are offsets from the stream priority and reset to zero for each pass.

Text measured by the producer is not always the text on screen: in a mixed
frame the owner draws native text with ImGui, whose glyph widths differ from
GDI's. A text command may therefore carry `align` (0 left, 0.5 centre, 1
right), which makes its x the anchor: the owner (0.4.0) measures the string
with the renderer that draws it and aligns it there. A `tag` asks the owner to
report that width back; `overlay_client:widths(stream)` returns `{tag = px}`
for the last frame drawn, which is what drag boxes and screen-edge clamps
should use. `client:supports('widths')` says whether the running owner does
this; an older owner ignores both fields, so send a pre-aligned x to it.
Create fonts/textures through `akacross.draw` so it can describe them. Existing
measurement and hit testing remain in the producer. A custom producer can use
`overlay_client.new(stream, priority):submit(backend, commands)`; the command
format is exercised in `test/overlay_test.lua` and validated by `overlay_queue`.

This initial integration covers the main HUD and Autobind's native text
elements. Other scripts' ImGui windows (including passive window-based panels),
menus and third-party rendering retain their existing rendering paths. They
do not acquire a global order until adapted to submit primitives. The renderer
does not control native SA-MP chat or the SAMPFUNCS console.

## Toasts: one stack for every mod

Every mod draws its own toasts (`akacross.notifications`), from the same
screen corner. With the owner running, each mod reports its toasts' heights
once a frame through `overlay_client:toasts(corner, "id:room,...")` and gets
back each toast's distance from the corner (`"id:offset,..."`). The owner
(`akacross.overlay_toasts`) orders toasts by when it first saw them, across all
mods, so the newest toast of any mod sits at the corner and the others stack
above it. Each mod still places, animates and draws its own cards. A mod that
stops reporting drops out after two game frames, and an unloaded one at once.
Without the owner, or with an owner older than 0.3.0, each mod stacks alone.

## Validation

Run `luajit lib/akacross/test/overlay_toasts_test.lua` for the shared toast
stack and `notifications_test.lua` for two mods sharing it. Run
`overlay_patch_test.lua` for the flat format, patches, the merge order and the
painter's reuse of unchanged rows. Run
`luajit lib/akacross/test/overlay_test.lua` for frame boundaries, layer
ordering, invalid packets, unload/reload, mixed backend composition, resource
cleanup and fallback behavior. Also run the existing draw, draw_imgui, render
and Autobind HUD tests. `test/overlay_mixed_test.lua` specifically exercises
ImGui/native interleaving, a deferred native queue, fonts, icons and backend
switches. In-game verification is still required: overlap the two
HUDs, swap priorities, switch HUD backend, reload each producer and the host,
toggle pause/scoreboard/F10 and exercise device reset (Alt-Tab).
