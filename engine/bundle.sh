#!/bin/bash
# Puts the engine into an app bundle: Engine (the page and the guest kernel,
# one script), Guest (Wine, its libraries and the Windows files of a new
# prefix: guest/stage-root.py makes it), and Apple's Metal Shader Converter as
# a signed framework (Direct3D 12's shaders). Run by the app's build.
#   engine/bundle.sh Madeira.app
set -euo pipefail
cd "$(dirname "$0")"
export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH
APP=$1 G=out/guest/stage/Guest
[[ $APP == *.app && -d $APP ]] || { echo "error: not an app bundle: $APP"; exit 1; }
command -v node >/dev/null || { echo "error: node is needed to bundle the engine's scripts"; exit 1; }
[[ -f $G/id ]] || { echo "error: no $PWD/$G; build it: see engine/README.md"; exit 1; }
mkdir -p "$APP/Engine"
cp kernel/runtime.js kernel/unitlink.js kernel/linux/thread_core.js kernel/linux/web/*.{html,js} "$APP/Engine/"
node tools/bundle_kernel.js > "$APP/Engine/linux-kernel.js"
rsync -a --delete "$G/" "${APP:?}/Guest/"

F="$APP/Frameworks/metalirconverter.framework"
mkdir -p "$F"
rsync -a ../app/Madeira/d3d12/libmetalirconverter.dylib "$F/metalirconverter.new"
install_name_tool -id @rpath/metalirconverter.framework/metalirconverter "$F/metalirconverter.new" 2>/dev/null
mv "$F/metalirconverter.new" "$F/metalirconverter"
cat > "$F/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>metalirconverter</string>
	<key>CFBundleIdentifier</key><string>${PRODUCT_BUNDLE_IDENTIFIER:-madeira}.metalirconverter</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>metalirconverter</string>
	<key>CFBundlePackageType</key><string>FMWK</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
	<key>MinimumOSVersion</key><string>${IPHONEOS_DEPLOYMENT_TARGET:-18.0}</string>
</dict>
</plist>
PLIST
# (install_name_tool broke Apple's signature, and an app's signing doesn't sign what's in it)
[[ ${CODE_SIGNING_ALLOWED:-NO} != NO && -n ${EXPANDED_CODE_SIGN_IDENTITY:-} ]] || EXPANDED_CODE_SIGN_IDENTITY=-
codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --timestamp=none "$F"
for f in libmetalirconverter.dylib canary_ps.dxil canary_vs.dxil canary_layout_ps.dxil canary_layout_vs.dxil; do rm -f "${APP:?}/d3d12/$f"; done

# The notices: the app's (app/Madeira/legal, licenses), with what this engine has
# instead of the native one's
N=../app/MadeiraAppStore/notices
cp $N/THIRD-PARTY-NOTICES.md "$APP/legal/"
cp $N/MIT-musl.txt "$APP/legal/LICENSES/"
cp $N/THIRD-PARTY-NOTICES.txt "$APP/licenses/"
cp $N/MIT-musl.txt "$APP/licenses/musl-MIT.txt"
for f in legal/{LICENSE-StikJIT-MPL-2.0,LICENSE-idevice-MIT,LICENSE-isideload-MIT,LICENSES-rppairing-crates}.txt \
         legal/LICENSES/{MIT-NVAPI,rpmalloc-0BSD}.txt licenses/rpmalloc-0BSD.txt; do rm -f "${APP:?}/$f"; done
