# runtime

The shared akacross runtime: the `lib/akacross` libraries every akacross
MoonLoader mod for GTA San Andreas / SA-MP is built on (autobind, hud, fastmap,
hitinformer, keybinds and the rest).

You don't install this on its own. Each mod's drop-in zip already carries the
runtime files it needs, and a mod's updater fetches the runtime from this
repository. A runtime fix is one update for every mod at once: it shows up in
any mod's **Interface > Updates** as **Shared runtime**. Installing it reloads
every akacross mod, so none keeps running the old copy.

## Layout

```
moonloader/
  lib/akacross/            the runtime
  lib/akacross/mimgui/     mimgui 1.72, 1.92.8 and 1.93.1 builds behind one loader
  lib/akacross/net.dll     HTTPS client (static libcurl) behind akacross.net
  lib/akacross/manifest.lua   release manifest (hashes for the updater)
  lib64/                   the 64-bit (ReSAMP) versions of what has to differ
```

Players download from `https://updates.akacross.com/akacross/runtime/-/raw/<tag>/`,
with this GitHub repository as the fallback. Each mod's manifest pins its
`lib/akacross` files to the runtime tag it was built against (`v<version>`), so a mod never receives runtime files it was not
tested with.

Needs MoonLoader 026, and SAMPFUNCS and CLEO or moonsamp.

## 32-bit and 64-bit

SA-MP 0.3.7 is a 32-bit game and ReSAMP a 64-bit one. A release is for one of
them, and the updater and the automatic repair only take their own:

| | 32-bit | 64-bit |
|---|---|---|
| Libraries | `moonloader/lib` | `moonloader/lib64` |
| Release file on a branch | `update.json` | `update64.json` |
| Manifest | `lib/<mod>/manifest.lua` | `lib64/<mod>/manifest.lua`, with `arch = "x64"` |

- A manifest without `arch` is 32-bit. One for the other game is refused.
- A downloaded DLL is refused, and an installed one replaced, when its header
  says it was built for the other game.
- The 64-bit game installs nothing that has no 64-bit manifest: no bare entry
  script, no version file, no `files` list.

`tools/manifest64.lua` makes the 64-bit manifest and `update64.json` from a
freshly generated 32-bit manifest; commit both under the same tag.
`luajit tools/arch_test.lua` checks all of this for both games. On a PC, other
tests need `AKACROSS_ARCH=x86` to stand for the 32-bit game.

## Versions

The version is the newest entry of `lib/akacross/changelog.json`; releases are
tagged `v<version>`.

## License

GPL-3.0, see [LICENSE](LICENSE). The bundled mimgui builds keep their own
licenses (`lib/akacross/mimgui/v*/LICENSE`).
