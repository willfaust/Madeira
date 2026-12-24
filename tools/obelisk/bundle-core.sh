#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
# Opt-in only. A normal Madeira build needs no Obelisk sources or guest assets.
set -euo pipefail
app="${CODESIGNING_FOLDER_PATH:?Xcode app output required}"
framework="${MADEIRA_OBELISK_CORE_FRAMEWORK:-}"
guest="${MADEIRA_OBELISK_GUESTFILES:-}"
dxmt="${MADEIRA_OBELISK_DXMT_FRAMEWORK:-}"
if [[ -z "$framework" && -z "$guest" ]]; then
    rm -rf "$app/Frameworks/ObeliskCore.framework" "$app/Frameworks/DXMTNative.framework" "$app/obelisk-guestfiles"
    exit 0
fi
[[ -s "$framework/ObeliskCore" && -f "$framework/Info.plist" ]] || {
    echo "error: MADEIRA_OBELISK_CORE_FRAMEWORK must name the built iOS framework"; exit 1;
}
[[ -s "$guest/runtime-id.txt" && -f "$guest/wine/bin/wine" ]] || {
    echo "error: Stage the Linux guest files and set MADEIRA_OBELISK_GUESTFILES"; exit 1;
}
mkdir -p "$app/Frameworks"
rm -rf "$app/Frameworks/ObeliskCore.framework" "$app/Frameworks/DXMTNative.framework" "$app/obelisk-guestfiles"
ditto "$framework" "$app/Frameworks/ObeliskCore.framework"
ditto "$guest" "$app/obelisk-guestfiles"
# An IPA re-signed on a device (SideStore, KravaSigner) loses symlinks; Wine never starts (bouza, PR #1 on madeira-linux).
[[ "${MADEIRA_OBELISK_KEEP_SYMLINKS:-0}" == 1 ]] || python3 "$(dirname "$0")/flatten-symlinks.py" "$app/obelisk-guestfiles"
# (linux-steam-start) The small Linux program that runs Valve's own client beside a Steam game.
steam_guest="$(cd "$(dirname "$0")" && pwd)/steam-guest/madeira-steam-guest"
[[ -s "$steam_guest" ]] || { echo "error: tools/obelisk/steam-guest/madeira-steam-guest is missing"; exit 1; }
ditto "$steam_guest" "$app/obelisk-guestfiles/madeira-steam-guest"
# Optional: the game route's renderer (Neptune -> DXMT native, ADR-0036). Without it, only the probes run.
if [[ -n "$dxmt" ]]; then
    [[ -s "$dxmt/DXMTNative" ]] || { echo "error: MADEIRA_OBELISK_DXMT_FRAMEWORK must name DXMTNative.framework"; exit 1; }
    ditto "$dxmt" "$app/Frameworks/DXMTNative.framework"
fi
# The engine zips were made on a Mac: they carry AppleDouble files (._Info.plist, ._ObeliskCore, .__CodeSignature,
# _CodeSignature/._CodeResources). They are not in _CodeSignature/CodeResources, so a re-signer (Sideloadly 0xe8008001
# "Failed to verify code signature ... ObeliskCore.framework") sees unsealed extra files. Remove them; the author's
# ad-hoc signature and CodeResources (Info.plist only) stay valid because no sealed file changes.
for fw in "$app/Frameworks/ObeliskCore.framework" "$app/Frameworks/DXMTNative.framework"; do
    [[ -d "$fw" ]] || continue
    find "$fw" \( -name '._*' -o -name '.DS_Store' -o -name '__MACOSX' \) -prune -exec rm -rf {} +
    if find "$fw" -type l | grep -q .; then echo "error: symlink inside $fw"; exit 1; fi
    find "$fw" -type f -exec xattr -c {} + 2>/dev/null || true
done
if [[ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" && "${CODE_SIGNING_ALLOWED:-}" != NO ]]; then
    codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --timestamp=none "$app/Frameworks/ObeliskCore.framework"
    if [[ -d "$app/Frameworks/DXMTNative.framework" ]]; then
        codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --timestamp=none "$app/Frameworks/DXMTNative.framework"
    fi
fi
