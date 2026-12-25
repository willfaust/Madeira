#!/usr/bin/env bash
# Builds the App Store target (docs/WEB_ENGINE.md) from nothing and makes
# dist/MadeiraAppStore.ipa. The steps and what each one is for:
# engine/README.md. Steps that are done already are skipped or quick, so this
# can be run again after a change. The first run takes hours.
#   tools/build-appstore-ipa.sh
# JOBS limits the parallel compilers. SKIP_OPENGL=1 leaves out OpenGL (Mesa).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 8)}"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

[[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]] || die "Madeira is built on a Mac with Apple silicon."
command -v xcodebuild >/dev/null || die "Xcode is required. Install it from the App Store first."
command -v brew >/dev/null || die "Homebrew is required: https://brew.sh"
[[ ! -e "$ROOT/dist/MadeiraAppStore.ipa" ]] || die "dist/MadeiraAppStore.ipa is there already: move it away first"

log "Tools"
brew install llvm lld cmake ninja meson bison freetype node
node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 24 ? 0 : 1)' || die "Node 24 or later is required (brew upgrade node)."
# (Xcode installs the Metal compiler separately; returns at once when it's there)
xcodebuild -downloadComponent MetalToolchain >/dev/null 2>&1 || true
git -C "$ROOT" submodule update --init madeira-dock
"$ROOT/tools/build/setup-llvm-mingw.sh"
"$ROOT/tools/build/build-llvm-ios.sh"
"$ROOT/engine/setup.sh"

log "The guest: C library, GnuTLS, Wine"
"$ROOT/engine/guest/build-sysroot.sh"
"$ROOT/engine/guest/build-gnutls.sh"
"$ROOT/engine/guest/build-wine.sh"

log "Graphics: the app's half, then the guest's"
"$ROOT/engine/host/graphics/build.sh"
"$ROOT/engine/host/graphics/build-d3d11.sh"
"$ROOT/engine/guest/build-graphics.sh"
if [[ -z "${SKIP_OPENGL:-}" && ! -f "$ROOT/engine/out/guest/opengl/opengl32.dll" ]]; then
  OPENGL_OUT="$ROOT/engine/out/guest/opengl" "$ROOT/build/mesa-d3d12/build.sh"
fi

log "Madeira's own Windows programs"
"$ROOT/engine/guest/build-programs.sh"

log "The translator"
"$ROOT/engine/build_ios.sh"
"$ROOT/engine/build.sh" fexserve

log "The Windows prefix, and what the app ships of the guest"
"$ROOT/engine/guest/make-prefix.sh"
python3 "$ROOT/engine/guest/stage-root.py"

log "The app"
"$ROOT/build/stage-licenses.sh"
"$ROOT/tools/build/package-appstore-ipa.sh"

printf '\n\033[1;32mDone: %s/dist/MadeiraAppStore.ipa\033[0m\n' "$ROOT"
