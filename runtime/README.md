# Wine Linux runtime

`linux-runtime.json` names the Voile release (github.com/Zagrios/Voile, GPL-3.0) that this
branch's Linux engine works with. Madeira reads it from this repository (Settings › Runtimes ›
Wine Linux › Download and install) and checks the download against its SHA-256. Madeira does not
redistribute Voile: it downloads Zagrios's release archive.

Only change it after Rocket League (or another game) ran on an iPhone with the new release:
the Neptune guest DLLs of the runtime have to match the engine in the app.

To install by hand, download `voile-<version>.tar.xz` from the release page and pick it in
Madeira with *Install from a file*.
