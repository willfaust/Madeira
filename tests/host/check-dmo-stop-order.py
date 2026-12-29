#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""[movie-skip-hang] the DMO wrapper decommits its output allocators before it takes the streaming lock. Source check;
the behaviour itself is tested by wine/dlls/qasf/tests/dmowrapper.c (testmode 14). Off: env.MADEIRA_DMO_STOP_ORDER = 0.
Run from the repo root."""
import sys
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
src = (ROOT / "wine/dlls/qasf/dmowrapper.c").read_text()
body = src[src.index("static HRESULT dmo_wrapper_cleanup_stream("):]
body = body[:body.index("\n}\n")]
fail = 0
def req(c, w):
    global fail
    print(("ok   " if c else "FAIL ") + w); fail += (not c)
lock, dec = "EnterCriticalSection(&filter->filter.stream_cs);", "IMemAllocator_Decommit("
req(body.count(lock) == 2 and body.find("if (lock_first)\n        " + lock) != -1 and body.index("if (lock_first)") < body.index(dec),
    "the old order only with the off switch")
req("if (!lock_first)\n        " + lock in body and body.index(dec) < body.find("if (!lock_first)") < body.index("IMediaObject_Flush(dmo);"),
    "the lock is taken after the decommit and before the flush")
req("MADEIRA_DMO_STOP_ORDER" in body and "== '0'" in body, "off switch")
req("testmode == 14" in (ROOT / "wine/dlls/qasf/tests/dmowrapper.c").read_text(), "allen's test is there")
req('key: "env.MADEIRA_DMO_STOP_ORDER"' in (ROOT / "app/Madeira/ConfigCatalog.generated.swift").read_text(), "the off switch is in the catalog")
print("PASS" if not fail else "FAILED"); sys.exit(1 if fail else 0)
