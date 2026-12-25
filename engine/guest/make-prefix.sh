#!/bin/bash
# A new Windows prefix, made by the Wine that was built, running in the engine
# on this Mac (about a minute): out/guest/macroot/home/user/.wine-template, for
# stage-root.py. Needs engine/build.sh's fexserve and Node 24 or later.
set -euo pipefail
cd -P "$(dirname "$0")"
. ./env.sh
P=$G/macroot/home/user/.wine-template
[ ! -e "$P/system.reg" ] || { echo "there already: $P (move it away for a new one)"; exit 0; }
mkdir -p "$P"
# (no Mono or Gecko: the app offers them itself)
node --experimental-wasm-jspi "$ROOT/engine/tools/linuxrun.js" --timeout 300 --env WINEPREFIX=/home/user/.wine-template --env USER=madeira \
  --env LOGNAME=madeira --env WINEDEBUG=-all /opt/wine/bin/wine wineboot --init > "$G/make-prefix.log" 2>&1
ls "$P/drive_c/windows/system32" | wc -l
