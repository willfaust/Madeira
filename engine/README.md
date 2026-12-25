# The engine: how to build and test it

What it is and how it works: `docs/WEB_ENGINE.md`. `tools/build-appstore-ipa.sh`
does everything below in this order and ends with `dist/MadeiraAppStore.ipa`. The
JIT engine's build (`tools/build-ipa.sh`) needs none of this, nor this any of it.

You need a Mac with Apple silicon, Xcode with the iOS SDK, and Homebrew. The first
build takes hours, most of it LLVM and Wine. All outputs go to `engine/out` (ignored by git), except where noted. Each script says
at its top what it makes, and skips or shortens what is done.

## Once

```sh
brew install llvm lld cmake ninja meson bison freetype node nasm
xcodebuild -downloadComponent MetalToolchain
git submodule update --init madeira-dock
engine/setup.sh                      # this engine's Wine, FEX and DXMT -> engine/deps
tools/build/setup-llvm-mingw.sh      # the compiler for Windows code -> toolchains/
tools/build/build-llvm-ios.sh        # LLVM 15.0.7 for DXMT's shader compiler; its sources are used below too
```

`engine/deps` has a commit of each that anyone can fetch, with the patches of
`engine/patches` on top, a commit a patch. To change one, commit there and run
`engine/setup.sh save wine` (or `FEX`, `dxmt`): that writes the patches again.

Node has to be 24 or later: the engine needs `--experimental-wasm-jspi`.

## The guest: what runs as WebAssembly

```sh
engine/guest/build-sysroot.sh        # musl, Linux headers, compiler-rt, libunwind, FreeType, for x86-64 Linux
engine/guest/build-gnutls.sh         # GMP, nettle and GnuTLS, from build/gnutls-ios/src: HTTPS in Wine
engine/guest/build-wine.sh           # Wine's tools for the Mac, then Wine, 64- and 32-bit
```

`build-wine.sh` finds GnuTLS when it configures Wine. If you built GnuTLS after
Wine, run it with `RECONFIGURE=1`. With a target (`build-wine.sh
dlls/win32u/win32u.so`) it makes that and doesn't install.

## Graphics

```sh
engine/host/graphics/build.sh        # the app's half: engine/out/ios/libdxmt_combined.a
engine/host/graphics/build-d3d11.sh  # Direct3D 11 in the app: engine/out/ios/libdxmt_d3d11.a
engine/guest/build-graphics.sh       # the guest's half: the Direct3D DLLs and winemetal.so
OPENGL_OUT=$PWD/engine/out/guest/opengl build/mesa-d3d12/build.sh    # optional: OpenGL for 64-bit programs (downloads pinned sources)
```

The app's half comes first: the guest's Direct3D 12 takes the shader cache's
version from it. `build-graphics.sh` takes step names (`dxmt i386 unix stream
d3d12 tests`) to build only some.

## Madeira's own Windows programs

```sh
engine/guest/build-programs.sh       # Madeira Dock's host, and what Epic's and GOG's games expect
```

They go to `engine/out/guest/programs`. The app hides what it has no program for.

## The translator

```sh
engine/build_ios.sh                  # for the app: engine/out/ios/libfexwasm.a, and FEXCore in engine/deps/FEX/build-ios
engine/build.sh                      # for the Mac: fexserve and fextest
engine/host/net/build.sh             # for the Mac: nethost, the network of linuxrun.js
```

## The prefix, and what the app ships

```sh
engine/guest/make-prefix.sh          # wineboot in the engine, on the Mac: about a minute
engine/guest/stage-root.py           # engine/out/guest/stage/Guest: what goes into the app
```

`stage-root.py --template` also writes `app/MadeiraAppStore/prefix-template.tar.gz`, what a
new prefix starts with. That file is in git: make it again when Wine's registry
or its set of DLLs changed. For a new prefix, move
`engine/out/guest/macroot/home/user/.wine-template` away first.

## The app

Open `app/Madeira.xcodeproj` and build the scheme MadeiraAppStore for a device. Its script phases run
`engine/bundle.sh`, which copies the page and the guest into the app and makes a
framework of Apple's Metal Shader Converter, and `build/wine-mono/bundle.sh`, which
does nothing unless you ran `build/wine-mono/fetch.sh`. After a change to
`engine/kernel` or `engine/guest` build the app again; after one to
`engine/translator` run `engine/build_ios.sh` first.

`MADEIRA_SIDELOAD` is a build setting, 1 by default: `docs/WEB_ENGINE.md` says what 0
leaves out. `tools/build/package-appstore-ipa.sh` builds the app and packs it.

`engine/tools/gen-config-catalog.py` rewrites the list of options in Settings
(`app/MadeiraAppStore/ConfigCatalog.generated.swift`) after an option came or went.

## Tests

Most need no device. From the top of the repository:

```sh
for t in tests/host/check-*.py; do python3 "$t" > /dev/null || echo "failed: $t"; done   # the code both targets share
python3 tests/host/check-launch.py   # a launch, as the app makes it; also check-session-end, check-audio, check-unreal-thread
python3 engine/tools/asmtests.py     # FEX's instruction tests on the translator (needs nasm); -32 for 32-bit code
node engine/tests/regionbox-test.js  # the mailbox threads ask for regions through
engine/tests/build-guest-tests.sh    # Linux and Windows test programs -> engine/out/guest/test
```

The instruction tests have a known result: 2033 of 2226 pass (64-bit) and 162 of
245 (32-bit). Most of the rest use instructions the translator doesn't have.

A program in the guest, on the Mac, with the same kernel, translator and Wine:

```sh
node --experimental-wasm-jspi engine/tools/linuxrun.js /test/ntstress 2000
node --experimental-wasm-jspi engine/tools/linuxrun.js /opt/wine/bin/wine 'Z:\test\wow32.exe'
node engine/tests/net-test.js        # sockets, against servers on this Mac (needs nethost)
```

`FEXWASM_PACKS=1` with `--xopts "cache=DIR"` has units in packs (`docs/WEB_ENGINE.md`):
the first run makes them, the next starts with them.

The same with the app's files (`stage-root.py`'s, a prefix of its own on top), as the
app mounts them: `engine/build.sh hostd`, then set `FEXWASM_APPFS` (`kworker.js` says
how). `machine.exe`, `netwin.exe`, `pads.exe` (with `FEXWASM_PAD`, a controller),
`mouselook.exe` (with `FEXWASM_MOVES`, a mouse's motion),
`glcheck.exe` and `wow32.exe` check what Windows programs see.

Direct3D on the Mac: `engine/tools/gpuhost/build.sh` makes the app's half for macOS
(it needs LLVM's libraries for the Mac: `ninja -C toolchains/llvm-host-build`), and
its header has the command. `engine/guest/build-graphics.sh tests` builds programs
that draw, read the picture back and check it.
