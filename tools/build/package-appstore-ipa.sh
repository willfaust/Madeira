#!/usr/bin/env bash
# Builds the MadeiraAppStore target and packs it as dist/MadeiraAppStore.ipa,
# signed ad hoc with its entitlements: whoever installs it signs it again.
#   tools/build/package-appstore-ipa.sh
# It deletes nothing: with an .ipa of that name there already, it stops.
# CONFIGURATION: Release (default) or Debug. MADEIRA_SIDELOAD=0 leaves out every
# use of interfaces Apple doesn't document (docs/WEB_ENGINE.md).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NAME=MadeiraAppStore
CONFIGURATION="${CONFIGURATION:-Release}"
DIST="$ROOT/dist"
IPA="$DIST/$NAME.ipa"
DERIVED="$ROOT/app/DerivedData"
APP="$DERIVED/Build/Products/$CONFIGURATION-iphoneos/$NAME.app"
die() { echo "ERROR: $*" >&2; exit 1; }

[[ ! -e "$IPA" ]] || die "$IPA is there already: move it away first"
for path in out/ios/libfexwasm.a out/ios/libdxmt_combined.a out/ios/libdxmt_d3d11.a out/guest/stage/Guest/id \
            deps/FEX/build-ios/FEXCore/Source/libFEXCore.a; do
  [[ -s "$ROOT/engine/$path" ]] || die "engine/$path isn't built (tools/build-appstore-ipa.sh, or engine/README.md)"
done
mkdir -p "$DIST"
LOG="$DIST/$NAME-xcodebuild.log"
if ! xcodebuild -project "$ROOT/app/Madeira.xcodeproj" -scheme $NAME -configuration "$CONFIGURATION" -sdk iphoneos \
  -destination 'generic/platform=iOS' -derivedDataPath "$DERIVED" MADEIRA_SIDELOAD="${MADEIRA_SIDELOAD:-1}" \
  CODE_SIGNING_ALLOWED=NO build > "$LOG" 2>&1; then
  grep -E "error:" "$LOG" | head -20 >&2 || true
  die "the app didn't build: $LOG"
fi

# What a session can't start without
for path in $NAME Engine/engine.html Engine/linux-kernel.js Guest/id Guest/prefix/.madeira-aliases \
            Guest/root/opt/wine/lib/wine/x86_64-unix/ntdll.so prefix-template.tar.gz \
            Frameworks/metalirconverter.framework/metalirconverter; do
  [[ -s "$APP/$path" ]] || die "the app has no $path"
done

ENTITLEMENTS="$DIST/$NAME.entitlements"
sed 's/\$(AppIdentifierPrefix)//' "$ROOT/app/MadeiraAppStore/MadeiraAppStore.entitlements" > "$ENTITLEMENTS"
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --strict "$APP/Frameworks/metalirconverter.framework"
codesign --verify --strict "$APP"

# Payload/<app>, as an .ipa has it: a link stays a link, a program executable
python3 - "$APP" "$IPA" <<'PY'
import os, stat, sys, zipfile
app, ipa = sys.argv[1:]
base = os.path.dirname(app)
with zipfile.ZipFile(ipa, 'x', zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    for folder, folders, files in os.walk(app):
        folders.sort()
        links = [d for d in folders if os.path.islink(os.path.join(folder, d))]
        for name in sorted(files + links):
            path = os.path.join(folder, name)
            info = zipfile.ZipInfo.from_file(path, os.path.join('Payload', os.path.relpath(path, base)), strict_timestamps=False)
            info.external_attr = os.lstat(path).st_mode << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            if os.path.islink(path):
                z.writestr(info, os.readlink(path))
            else:
                with open(path, 'rb') as f:
                    z.writestr(info, f.read())
PY
unzip -tq "$IPA"
