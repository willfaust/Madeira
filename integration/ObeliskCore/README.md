# Correctifs après essai Rocket League — 22/11

Rocket League démarre selon le retour utilisateur. Le message d’étape ne peut
plus réapparaître après le chargement. L’audio WSD réactive la session et ses
unités au retour au premier plan/après interruption, avec compteurs de callbacks,
trames consommées et buffers non silencieux. Le silence reste à vérifier sur
iPhone ; ces changements sont compilés mais pas installés pendant l’essai.

# Madeira / Wine Linux — chargement et swap, 22/11

Le chargement lit des marqueurs réels et retire l’écran à la première nouvelle
image 3D Neptune confirmée, après le lanceur GDI/EAC (ABI 5, ADR-0040). L'UI de jeu n'affiche que les libellés fixes, jamais le journal brut.
Swap dans Réglages > Runtimes : Off/1/2/4/6/8 Gio, défaut 8. La taille choisie
est figée au lancement ; pour un fichier non nul, il faut sa taille + 4 Gio libres.
Le budget invité reste 4500 Mio. Off et 8 Gio doivent être comparés sur appareil.
ADR-0038 et ADR-0039 documentent les limites et les essais attendus.

L'archive LKD reconstruite est sélectionnée par `OBELISK_LKD_LIB` ; vérifier
`lkd_set_ram_budget_mb` avec nm. Le snapshot natif 16/11 nécessite aussi les
correctifs RAM/FS et le window-budget-menu.c fournis dans obelisk-ios. La commande
`tools/obelisk/rebuild-lkd.sh VOILE_REPOSITORY OBELISK_REPOSITORY OUTPUT` produit
une reconstruction native isolée et son SHA. Aucun fichier Windows du jeu ni EAC
n'est modifié par ce travail. Le remote Madeira n'est pas poussé.

# Session Madeira / Wine Linux — ABI 4 (22 novembre 2026)

La route de jeu utilise désormais `LibraryModel.begin` et l'écran de session
Madeira, avec sa couche WSD dans l'hôte UIKit de `MadeiraMetalView`.
`SessionInput` garde les fonctions Wine iOS comme fallback ; en Linux il route
clavier/souris vers WSD. Le collecteur Madeira fusionne physique+tactile et
transmet ses snapshots XInput au serveur Obelisk, configuré en mode hôte avant
son démarrage. Pas de second collecteur GameController en Linux.

Les sources de l'adaptateur d'entrée et des compteurs confirmés sont sur
`codex/madeira-session-loading-swap` dans obelisk-ios (ADR-0037). Construire le
framework en indiquant ce checkout dans `OBELISK_INPUT_DIR` et
`OBELISK_DISPLAY_DIR`, chacun vers `ios/ObeliskHello/App`. Les autres archives
restent celles du build `core-ios-1116`. L'ABI doit être 4, avec les exports
exactement égaux à `exports.txt`.

Le HUD utilise les drawables dont `presentedTime > 0`, une fois par drawable.
Les compteurs de buffers WSD ne sont pas des FPS. Frame time utilise l'historique
confirmé, le temps depuis la dernière image et le maximum depuis la dernière
lecture de `take_max_frame_ns`. GPU et swap/donneur Wine iOS ne sont pas affichés
comme métriques Linux. La cadence live Linux et les retours haptiques restent
hors périmètre de cette version.

Validé : build iOS et signature ; tests hôte des mappings/clavier/souris/tactile ;
test du serveur par socket (15 boutons, bornes axes/gâchettes, neutre/retrait).
À tester sur iPhone : commandes dans RL, menus/éditeur/rotation/HUD, sortie puis
Wine iOS après redémarrage. Aucune validation iOS déduite des tests hôte.

---

# Obelisk core packaging experiment

**22 Nov 2026, ABI 3 (ADR-0036 in obelisk-ios):** the framework also carries the game route:
Neptune's vtest server (guest Mesa to DXMT native, `OBELISK_RENDER_DIR`), the GameController
server (`md_obelisk_input_start`) and the engine settings ObeliskHello used for Rocket League.
Madeira offers an Engine choice (Wine iOS / Wine Linux) on Epic games' details page.
Build inputs: `MADEIRA_OBELISK_DXMT_FRAMEWORK` embeds DXMTNative.framework. The rootfs and the
game's Linux prefix are copied by cable with `tools/obelisk/install-linux-runtime.py`.

This target packages an existing Obelisk iOS Engine/FEXDarwin/LKD build into a
framework. It is an experimental Linux diagnostic route, not a playable game backend. The initial
local probe uses the matching `obelisk-hello` sources and `obelisk-hello-src/build`
archives from November 7. The newer arena/runtime work must be migrated and
validated separately before game testing.

Madeira and Obelisk contain different FEX builds. The local symbol comparison
found 2,240 common strong global symbols; force-loading their static archives
together failed. The framework hides its implementation and exports only the
C API listed in `exports.txt`. Crash reporting retains one explicit
host import, `__mh_execute_header`, which the app must export.

## Build

Use a matching source/build pair; the archives must target iOS arm64, not macOS.

```sh
cmake -S integration/ObeliskCore -B .local/obelisk/core-ios -G Ninja \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.4 \
  -DCMAKE_BUILD_TYPE=Release \
  -DOBELISK_IOS_DIR=/absolute/path/obelisk-hello/ios \
  -DOBELISK_BUILD_DIR=/absolute/path/obelisk-hello-src/build \
  -DOBELISK_VOILE_DIR=/absolute/path/obelisk-hello-src/voile \
  -DOBELISK_DISPLAY_DIR=/absolute/path/obelisk-jit-arena-2026-11-15/App \
  -DOBELISK_WSD_PROTOCOL_DIR=/absolute/path/obelisk-hello-src/voile/wsd
cmake --build .local/obelisk/core-ios
xcrun nm -gjU .local/obelisk/core-ios/ObeliskCore.framework/ObeliskCore
```

`FEX_SRC`, `FEX_BUILD`, `OBELISK_FEXDARWIN_LIB` and `OBELISK_LKD_LIB` can override
the defaults derived from `OBELISK_BUILD_DIR`.

### Current inputs (22 Nov 2026)

The framework is now built from the sources behind the playable iPhone milestone of
16 Nov (`claude/sources-ios-2026-11-17` in the obelisk-ios repository):

| Input | Source |
|---|---|
| `Engine.cpp`, `WsdServer.m` (`OBELISK_IOS_DIR`, `OBELISK_DISPLAY_DIR`) | obelisk-ios `ios/ObeliskHello/App` (iPhone app, 17 Nov), not the Mac bench copy |
| `CodeArena.c` | obelisk-ios `ios/FexHello/App` (16 Nov iPhone version) |
| `FEX_SRC`, `FEX_BUILD` | patched FEX and its iOS build of 16 Nov 16:54 |
| `OBELISK_FEXDARWIN_LIB` | `libfexdarwin_ios.a` of 16 Nov 16:54 |
| `OBELISK_LKD_LIB` | iOS `liblkd.a` of 15 Nov 19:07 (RAM budget ADR-0026, FS cache ADR-0027) |

The LKD archive linked by the 16 Nov app (`/tmp/obelisk-rambudget2`) no longer exists.
The one used here lacks `lkd_set_ram_budget_mb` (in-game menu budget). The engine does
not call it, but a Rocket League route will need LKD rebuilt from
`voile-patches/sources-2026-11-16/`.

The previous build (21 Nov) mixed `Engine.cpp` from 7-8 Nov, FEX/fexdarwin/LKD archives
from 7 Nov, and the WSD server from the Mac bench (`obelisk-jit-arena-2026-11-15/App`).

The symbol output must match `exports.txt` (order aside). The display/input additions
use ABI version 2; FEX, LKD and WSD implementation symbols remain private.

## Device probe

The local app test links the framework using `-Wl,-needed_framework,ObeliskCore`,
embeds it in the app's Frameworks directory and signs the framework and app with
the same development identity. A mandatory dylib load plus a surviving app
process checks load-time coexistence. Xcode's Debug configuration can put the
load command in `Madeira.debug.dylib` rather than the small main executable.

The initial coexistence test does **not** call `md_obelisk_run` or initialize Linux/FEX. It does not
validate execution, signal handling, JIT pool sharing, restart behavior, accounts,
rendering, touch controls or HUD telemetry for Linux. Madeira's UI and launch
route remain on Wine iOS.

## Offline Linux execution route

`ObeliskLinux.swift` adds a separate diagnostic in Settings > Runtimes when both
the framework and guest assets are present. It opens a 256 MiB JIT arena through
Madeira's StikJIT allocator, detaches the debugger as ObeliskHello does, verifies
a small JIT function returns 42, and invokes the C ABI.
The guest command runs `wine --version` followed by `wine cmd /c ver`. Success
requires status zero plus both expected output markers, not just a launch.

Stage an existing iOS guest directory with `tools/obelisk/stage-guest.py --source
/absolute/path/to/guestfiles` (Python 3.9+). Opt into bundling with the Xcode build
settings `MADEIRA_OBELISK_CORE_FRAMEWORK` (the built framework directory) and
`MADEIRA_OBELISK_GUESTFILES` (the staged `app/Madeira/obelisk-guestfiles` directory).
The optional bundle phase copies and signs the framework; ordinary Madeira
builds need neither input and do not offer this diagnostic.

The rootfs and persistent Linux home/prefix live in Application Support under
`ObeliskLinux`. The Linux home and, for graphical sessions, a private WSD socket
directory are mounted into the guest. Native Wine's
prefix, account files and installed games are not mounted. Logs go to
Documents/logs; Documents/obelisk-linux-result.json records the verified result.
Starting this test locks out native Wine launches for the rest of the process,
including after an error. Restart the app before switching backends.

## Graphical Notepad probe

Settings > Runtimes > Notepad · Wine Linux starts the WSD server on the main
thread, mounts it at `/run/obelisk`, and runs the Linux Wine distribution's
Notepad. `ObeliskLinuxDisplay.swift` hosts the server's CAMetalLayer using
Madeira's GameSurfaceLayout aspect-fit mapping. Direct touch becomes a mouse
press/drag/release; a two-finger pan becomes scrolling. The Keyboard button
shows a basic ASCII software keyboard. UIKit physical-key transitions use the
Obelisk Mac-keycode map. Holds are released on backgrounding or dismissal.

The server and composition shader currently come from the November 15 arena
checkout; its protocol headers come from `obelisk-hello-src/voile/wsd`, as in
that checkout's own link recipe. These source paths are explicit CMake inputs.
The existing offscreen `mac/wsd-compose-test.m` validates the actual shared
composition shader's four corners and outside pixels on macOS. It is not a
replacement for device interaction testing.

The screen labels WSD's cumulative window, presentation and buffer counts.
These are **not FPS** and do not yet drive Madeira's native HUD. Back dismisses
the surface without killing the Linux session; Show Linux desktop reopens it.
Close Notepad to end the guest command, and restart before starting any other
session. Game launching, store handoffs, the touch-control editor, controller
integration and full HUD telemetry remain unconnected for Linux.

## Before enabling Linux launches

- Use and record the intended current Obelisk source/build revisions.
- Prepare a separate Linux rootfs and Wine prefix, with explicit game mounts.
- Initialize only one backend per process; require app restart after a session.
- Audit the engine's process-wide environment, signal handlers and stdout/stderr
  redirection before starting it in Madeira.
- Route store preparation through the app's existing account stores; validate
  Steam handoff paths, Epic launch arguments, EA licenses/services and GOG setup
  against the Linux namespace. Do not copy credentials into prefixes or logs.
- Add display, input and telemetry adapters before advertising those features.
  Linux WSD counters are not interchangeable with Madeira's visible-frame counter.
