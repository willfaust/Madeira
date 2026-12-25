# The App Store target and its web engine

`app/Madeira.xcodeproj` has two targets of the same app:

| Target | Engine | Needs | App id |
|---|---|---|---|
| **Madeira** | FEX makes ARM64 code in the app, with JIT | JIT, turned on at each start | `com.willfaust.madeora` |
| **MadeiraAppStore** | this one: WebAssembly, in a web view | nothing | `com.willfaust.madeira-appstore` |

They share the library, the stores, Dock, the controls, Direct3D 12 and most of the
rest. The second is slower and has less memory: a web view gets 2 GB on an iPhone,
and big games come close to it. In shared files, `MADEIRA_WEB_ENGINE` marks
what is only for one of them, the first target's code always first; what only the
second has is in `app/MadeiraAppStore` and `engine`. The host checks read shared files
as the first target has them (`tests/host/targets.py`).

An iPhone app may not make machine code while it runs. A web page may: WebKit
compiles its WebAssembly. So this target runs Windows programs in a web page.

- **Wine** (`engine/deps/wine`: release 11.4 with `engine/patches/wine`) is built as x86-64 *Linux* code, with musl as
  its C library.
- A **translator** (`engine/translator`, on FEX's frontend) turns x86-64 and
  32-bit x86 code, the game's and Wine's alike, into WebAssembly, a piece at a
  time, when it first runs.
- A **guest kernel** in JavaScript (`engine/kernel/linux`) does what Linux does
  for those programs: processes, threads, memory, files, signals, sockets, and
  Windows' synchronization objects (`ntsync.js`).
- The page that all this runs in is a 1x1 web view. It shows nothing. The **app**
  draws the picture, plays the sound, reads the files, talks to the network and
  takes the input.

There is no JIT permission, no debugger, no pairing file, no VPN and no helper
app or extension. `engine/README.md` says how to build it all.

## The parts

| Where | What |
|---|---|
| `engine/translator/` | FEX's IR to WebAssembly (`backend.cpp`), units and their links (`translator.cpp`, `unitlink.cpp`). The app and the Mac tools have the same code. |
| `engine/kernel/runtime.js` | runs translated units: the dispatcher |
| `engine/kernel/linux/kernel.js`, `syscalls.js` | the guest kernel |
| `engine/kernel/linux/thread_core.js` | a guest thread: fetches units, runs them, makes system calls |
| `engine/kernel/linux/pager.js` | guest memory above 4 GB, in pages (see Memory) |
| `engine/kernel/linux/vfs_app.js`, `net.js`, `oss.js`, `compositor.js` | files, sockets, sound and windows, as the kernel sees them |
| `engine/kernel/linux/web/` | the page: `session.js` starts and ends a session, `kworker_web.js` is the kernel's worker, `thread_web.js` a guest thread's, `chan_web.js` and `chan_file.js` the channels, `clock_web.js` ends waits that have a time limit, `input_web.js` and `net_web.js` wait for the app |
| `engine/host/WineSession.swift` | a session, as the app sees it |
| `engine/host/Launch.swift` | what a session runs: the program, its arguments and its environment |
| `engine/host/EngineCalls.swift` | what the interface calls |
| `engine/host/PageServer.swift` | the page's small HTTP server |
| `engine/host/Channels.swift`, `channel/` | the app's end of the channels |
| `engine/host/Translator.swift` | the translator and its cache on disk |
| `engine/host/fs/`, `net/`, `audio/`, `ui/` | files, network, sound, windows and input |
| `engine/guest/` | the scripts that build Wine and the rest of the guest |
| `app/MadeiraAppStore/WinePrefix.m` | makes a new prefix and keeps it up to date |
| `app/MadeiraAppStore/StandIns.swift` | what the shared interface asks of parts this target doesn't have, and which switches are off here (`EngineDefaults`) |
| `engine/deps/wine/dlls/win32u/wasmdrv.c` | Wine's display driver for this engine |
| `engine/deps/dxmt/`, `madeira-d3d12/` | Direct3D 9 to 11, and 12 |

## A session

1. **Prepare** (`WineSession.prepare`). The app makes the prefix if there is none
   (`Documents/wine`, from `prefix-template.tar.gz`), says which folders the guest
   sees, and starts the page's server on `127.0.0.1:47120`.
2. **Start** (`WineSession.start`). `Launch` reads what the interface set
   (`MADEIRA_EXE` and the like), `madeira.cfg` and the game's own config file, and
   makes the program's arguments and environment. The web view opens
   `engine.html`.
3. The page asks `/session` what to run, starts the kernel's worker, and the
   kernel starts Wine's loader, which starts `wineserver` as any Wine does. Each
   guest thread has a Web Worker, its own or a shared one.
4. **End.** The session ends when the program does, and with it the programs it
   started that aren't Wine's own. `MADEIRA_WAIT_CHILDREN = 0` doesn't wait for
   those. The app then asks `wineserver` to save the registry, waits for up to
   five seconds, and closes the web view. The next session can start in the same
   run of the app.

If the web view's process dies, the app reports status 0xC0000017 (no memory):
that is nearly always why.

Windows' services (`services.exe` and what it starts) start when a program asks
for them. The desktop, and a game with **Start Windows services first**
(`MADEIRA_SERVICES=1`), have them from the start. What games ask for often needs none
of them: drives and volumes, adapters, controllers, sound.

A prefix that another version's Wine set up is updated at its first start, which
takes about a minute (`app/MadeiraAppStore/WinePrefix.m`, `Guest/setup`). Windows' files
themselves aren't in the prefix but in the app, under it.

### What the guest sees

| Guest path | On the phone |
|---|---|
| `/` | `Guest/root` in the app: `/opt/wine`, `/lib`, `/etc` (read-only) |
| `/home/user/.wine` | `Documents/wine`, over `Guest/prefix` in the app: Wine's own Windows files are in the app once and not in each prefix |
| `/usr/share/zoneinfo` | the phone's time zones |
| the app, `Documents`, `Application Support`, and the folders of drive letters | their own paths |

The guest's user is `madeira`, so the Windows profile is `C:\users\madeira`.

## The page and the app

The page is served over HTTP on the loopback interface because shared memory
needs a page that is a secure context and cross-origin isolated. Nothing outside
the phone can reach it. WebKit has to have `WebAssembly.Suspending` and
`Atomics.waitAsync`; without them the page reports `unsupported`, and the app says
that a newer iOS is needed.

Requests (`WineSession.answer`):

| Path | What |
|---|---|
| `/session` | what to run: arguments, environment, folder, number of processors, tuning |
| `/event` | `up`; a Windows program started or ended; which threads are busy; `end` with the exit code |
| `/log` | the guest's output, for the app's log |
| `/xlat/...` | the translator: its configuration, a unit's code, regions of hot code |
| `/chan/attach` | opens a channel |
| `/net/wait` | held open until a socket has something to say |
| anything else | a file from the app's `Engine` folder |

HTTP is too slow for what happens thousands of times a second. That goes through
**channels**: a file in the page's private file system which the app maps too.
The page writes a request into it and changes a number, a thread of the app sees
the number, does the work and answers in the same file. There are channels for
translation, files and sockets, the GPU (one per guest thread that uses it),
windows and sound, input, and network events.

## Graphics

- **Direct3D 11 and 10**: the guest's `d3d11.dll` only writes the calls down. DXMT
  itself runs in the app, as arm64 code (`engine/deps/dxmt/src/d3d11/remote`,
  `engine/host/graphics`). `d3d11 = guest` in `madeira.cfg` or a game's config runs
  DXMT among the game's code instead. 32-bit programs always have it there.
  It also gives Unreal Engine's Direct3D 11 calls a thread of their own, as the
  engine has it with Direct3D 12: a tenth more frames in a big game
  (`engine/deps/dxmt/src/d3d11/remote/unreal.h`; `MADEIRA_UNREAL_RHI_THREAD = 0` or the
  game's own argument `-norhithread` turns that off).
- **Direct3D 9**: DXMT, among the game's code.
- **Direct3D 12**: Madeira's own (`madeira-d3d12`), 64-bit programs only. Apple's
  Metal Shader Converter translates its shaders, in the app.
- Whatever runs in the guest ends in *unix calls* to `winemetal.so`, which sends
  them to the app, where Metal is (`engine/deps/dxmt/src/winemetal/wasm`).
- **OpenGL**: Mesa's driver on Direct3D 12 (`build/mesa-d3d12`), for 64-bit
  programs, if the app was built with it. `MADEIRA_OPENGL = 0` turns it off.

## Memory

A web view has a fixed 2 GB of memory on an iPhone. iOS ends it at that line, and
no entitlement moves it: the app's own increased limit doesn't count for it.
Everything of the guest's side has to fit: the game's memory, the translated code
and what WebKit compiles from it. Textures and buffers of Direct3D 11 and what
Metal allocates are in the app, not in the web view.

Guest memory below 4 GB is the page's WebAssembly memory. Above that it is paged:
the kernel keeps the pages in use in a pool of frames, and the others in a file of
the page's private file system, which doesn't count (`pager.js`, `kworker_web.js`). `TUNE` in `session.js` has the sizes; `engine-tune` in
`madeira.cfg` changes them for a test.

## Translated code

A unit is translated once and kept on disk, by the code's own content, so the
second start of a game is faster. The cache is dropped when the translator
changes: its name has a hash of the backend's sources.

WebKit keeps some 20 KB for every small module beside its code, again in each
worker that compiles it, and a big game runs tens of thousands of units in
dozens of threads. So code that keeps running comes in **packs**: up to 128 of one
file's units in one module, which the page compiles once and shares with every
worker. On a Mac, 3,700 units in four workers took 390 MB one by one and 18 MB in
packs. A pack exports one function, which puts the units a thread needs into its
table: WebKit makes an object for every exported one.

Which units go in: those a thread was still running three looks, ten seconds
apart, after it got them, and those asked for a third time. What runs once, most
of a game's start and loads, stays outside: with it in, a thread needed 3 units
of 128, and the web view ran out of memory. Packs are kept with the units
(`PackStore` in `engine/translator/translator.cpp`), so a game's next start has
its code ready and drops nothing it needs a moment later, as it does with the
units outside packs (`evictMs`, `idleFlushMs`, `unitBudget`).
`engine-tune = {"thread":{"packs":false}}` turns packs off, to compare.

## State, and what to work on

It runs 64-bit and 32-bit programs, Steam's client and games through Dock, and games
from the other stores. On an iPhone 18 Pro a game of medium size, 3D and with
Direct3D 11, has reached 40 frames a second. Big ones load, but run at 1 to 8, and
the web view may run out of its 2 GB after some minutes. In the order of what they
would bring:

- **Memory of big games.** What counts is under Memory below: guest memory in use,
  and what WebKit keeps for each piece of code. `memLog` in `engine-tune` writes both
  into the log. An app signed with `increased-memory-limit` gets more for its own side
  (textures, buffers), which big games need too.
- **Speed when a scene changes.** Code that wasn't needed before is fetched, compiled
  and slow at first: up to a third of a game's main thread for tens of seconds.
  Translating a game's code ahead, after its download, would take most of that away.
- **Threads that wait.** `clock_web.js` ends waits with a time limit, since WebKit
  wakes them late by itself. Measured on a Mac; not yet in a big game on an iPhone.
- **A rare hang while a big game loads:** several guest threads share a worker and take
  turns when they wait. One that never waits keeps the others from running. The log
  names it (`a worker says nothing for`).
- **DXMT is older than the other target's.** `engine/setup.sh` pins its base; the patches
  in `engine/patches/dxmt` have to be moved to the one in `dxmt/`.
- **Memory order.** Code that relies on x86's order of writes between threads, without
  locked instructions, can fail (`engine/tests/guest/cas128.c`).

## What this target leaves out

JIT and all that belongs to it, the refresh of a free Apple ID's signing, Wine Linux, the
Xbox library, packages of other graphics DLLs (`.wcp`), Eco mode, Pause, screen effects and
smooth motion. Lists, ratings, automatic repairs and Get Help are made for the other
engine, so they are off, and no logs go out by themselves. `EngineDefaults` in
`StandIns.swift` has these switches; `env.NAME = 1` in `madeira.cfg` turns one on.

## What doesn't work yet

- **Games pause in the background.** iOS stops a web view that isn't on the
  screen.
- **No Vulkan**, and no OpenGL for 32-bit programs.
- **Videos through Media Foundation** have not been checked. Wine is built without
  GStreamer, so nothing decodes H.264 for it.
- One screen mode: the size the session starts with.
- Windows sees one fixed graphics adapter. The card chosen in Settings reaches
  Direct3D (DXGI and Direct3D 9) and nothing else.
- Kernel drivers (some anti-cheat and copy protection) can't run.

## Interfaces Apple doesn't document

`MADEIRA_SIDELOAD` is an Xcode build setting, 1 by default. With it the app uses
interfaces that Apple doesn't document:

- options of WebKit's JavaScript engine (`engine/host/WebKitTuning.swift`): its
  optimizing compiler starts sooner, and replaced code is freed at once. Big games
  need the second one to stay below 2 GB;
- hints for the display's rate and synchronization (`FPSOverlay.swift`,
  `ContentView.swift`);
- experiments with a mouse on an iPhone (`PhonePointer.m`).

None of it needs an entitlement, a developer mode or a debugger, but App Review may
refuse an app for it. With `MADEIRA_SIDELOAD=0` all of it is left out: the app works,
and big games are slower and may run out of memory. `app/MadeiraAppStore/PrivacyInfo.xcprivacy`
says why the app uses the documented interfaces that Apple asks about.

## Looking at a problem

- The app's log has the engine's lines (`[engine]`, `[session]`), and the guest's
  output after them. `docs/LIBRARY.md` says how to share it.
- A Debug build's web view can be inspected with Safari on a Mac.
- Most bugs show without a phone: `engine/tools/linuxrun.js` runs the same kernel,
  translator and Wine on a Mac, with Metal behind `engine/tools/gpuhost`
  (`engine/README.md`).
