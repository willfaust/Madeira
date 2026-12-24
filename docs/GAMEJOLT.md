# Game Jolt

Settings › Game Jolt › **Add a game**: paste a game's link (`gamejolt.com/games/<name>/<id>`);
Madeira downloads its Windows build and adds it under Other games. On by default;
`env.MADEIRA_GAMEJOLT = 0` turns it off.

- `app/Madeira/SwiftGameJolt/GameJoltAPI.swift`: Game Jolt's website API. Game Jolt's
  official Game API (scores, trophies, sessions, friends) has no call for builds or
  downloads, so Madeira makes the same three requests the website's Download button
  makes: game overview (builds), `builds/get-download-url/<build>` (POST), then the
  token address that answers with the file. No sign-in, so only games anyone can download.
  At most one request a second, a game's answer kept 10 minutes, User-Agent
  `Madeira/<version> (+https://github.com/camhoc/Madeira)`. Unreadable answers become a
  readable error ("its website may have changed"), never a crash.
- `app/Madeira/GameJoltLibrary.swift`: the download, unpack (reusing itch.io's zip/7z
  unpackers and program finder) into `C:\gamejolt\<title>`, the library entry, uninstall,
  and the Settings section. The build picked: a .zip/.7z before an .exe, 64-bit first, then
  the biggest. Installer-only downloads are refused.

Not checked: Game Jolt's terms of service (the page is rendered by JavaScript and could
not be read). Not done: a library tab, a Game Jolt account list, downloads that pause for
game sessions.
