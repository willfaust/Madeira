# BCD Wine patch scripts used by build-optin-dlls.sh

Copied unchanged on 2026-12-09 from BCD by thebcd69 (https://github.com/thebcd69/bcd-games, commit c3e6e1b, tools/):
- patch-wine-combase-implicit-mta.py   (Copyright 2026 thebcd69, BCD Material, GPL-3.0-only + LICENSE-BCD.md)
- patch-wine-dxdiagn-directshow.py     (Copyright 2026 Russell Barton, GPL-3.0-or-later, via BCD)

They are run only by build/wine-pe/build-optin-dlls.sh, against a scratch state of wine/: each script edits one
Wine file, the module is built, the result ships as arm64ec-windows/<name>-optin.dll, and the Wine file is restored
with git checkout. The shipped combase.dll and dxdiagn.dll are never changed. A script whose anchor
text is not found exits non-zero and that -optin DLL is simply not built. The Wine file edits stay under Wine's
LGPL-2.1-or-later (the scripts add a "Modified by BCD" notice in the patched file).
