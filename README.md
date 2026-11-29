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
```

Players download from `https://updates.akacross.com/akacross/runtime/-/raw/<tag>/`,
with this GitHub repository as the fallback. Each mod's manifest pins its
`lib/akacross` files to the runtime tag it was built against (`v<version>`), so a mod never receives runtime files it was not
tested with.

Needs MoonLoader 026, and SAMPFUNCS and CLEO or moonsamp.

## Versions

The version is the newest entry of `lib/akacross/changelog.json`; releases are
tagged `v<version>`.

## License

GPL-3.0, see [LICENSE](LICENSE). The bundled mimgui builds keep their own
licenses (`lib/akacross/mimgui/v*/LICENSE`).
