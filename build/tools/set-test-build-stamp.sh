#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# (test-defaults, job L) Stamp an app bundle as an internal test build (1) or a public build (0).
#   build/tools/set-test-build-stamp.sh <Payload/Madeira.app | Info.plist> <0|1>
# Run it with 1 on the internal iPhone/iPad IPAs and with 0 on the public-ID restamp (the same binary), BEFORE
# signing, next to the MadeiraSharedConfigsKey / bundle-id steps. Writes Info.plist key MadeiraTestBuild (string).
# With 1, the switches that have a testDefault in the settings catalog start ON (TestDefaults.swift); with 0 or no
# key, the normal defaults. Every bundle Info.plist inside the app (extensions) gets the same value.
set -eu
target="${1:?usage: set-test-build-stamp.sh <app bundle or Info.plist> <0|1>}"
value="${2:?usage: set-test-build-stamp.sh <app bundle or Info.plist> <0|1>}"
case "$value" in 0|1) ;; *) echo "value must be 0 or 1" >&2; exit 2 ;; esac
if [ -d "$target" ]; then
    plists=$(find "$target" -name Info.plist -not -path '*/_CodeSignature/*' | sort)
else
    plists="$target"
fi
[ -n "$plists" ] || { echo "no Info.plist under $target" >&2; exit 1; }
for p in $plists; do
    if command -v /usr/libexec/PlistBuddy >/dev/null 2>&1; then
        /usr/libexec/PlistBuddy -c "Delete :MadeiraTestBuild" "$p" >/dev/null 2>&1 || true
        /usr/libexec/PlistBuddy -c "Add :MadeiraTestBuild string $value" "$p"
    else
        # Linux / CI without PlistBuddy: binary or XML plists through Python's plistlib.
        python3 - "$p" "$value" <<'PY'
import plistlib, sys
path, value = sys.argv[1], sys.argv[2]
with open(path, 'rb') as f:
    data = f.read()
fmt = plistlib.FMT_BINARY if data.startswith(b'bplist') else plistlib.FMT_XML
d = plistlib.loads(data)
d['MadeiraTestBuild'] = value
with open(path, 'wb') as f:
    plistlib.dump(d, f, fmt=fmt)
PY
    fi
    echo "[test-defaults] $p: MadeiraTestBuild = $value"
done
