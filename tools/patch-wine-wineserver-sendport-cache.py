#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
# Portions copyright 2026 TimmyTurner51: the change to server/thread.h and server/thread.c, taken from
# https://github.com/willfaust/Madeira (pull request #656) under LGPL-2.1-or-later and written as a build-time
# script for BCD in December 2026. See THIRD-PARTY-NOTICES.md.
# Copyright 2026 thebcd69 (BCD): the script and its check; BCD's section 7 terms (LICENSE-BCD.md) apply to those, not to the Wine lines it writes.
# Taken for Madeira on Dec 11 2026 from BCD 0.1.1009 (https://github.com/thebcd69/bcd-games, commit 438afa4), unchanged except
# this note. madeira fix-marker: bcd-sendport-cache-1. The field it adds is only used with env.MADEIRA_SENDPORT_CACHE = 1
# (build/wineserver/mach_ios.c); with the switch off it stays 0.
"""Cache the client thread's Mach control port send right on struct thread (Madeira #656, ml2310).

Appends `unsigned int ios_send_port;` at the end of struct thread's `#ifdef WINE_IOS` block (preserving
prebuilt libwineserver.a ABI offsets), zeroes it in init_thread_structure(), and calls
release_thread_send_port(thread) in destroy_thread().

Idempotent (marker "madeira-bcd: wineserver-sendport-cache-v1"); a moved anchor is refused by name
and the files are left untouched.
Usage: patch-wine-wineserver-sendport-cache.py [WINE-DIR]
"""
from pathlib import Path
import sys

MARKER = "madeira-bcd: wineserver-sendport-cache-v1"

TH_OLD = """    unsigned long long     ios_ctx_frame;
    unsigned int           ios_ctx_seq;
#endif
};"""

TH_NEW = """    unsigned long long     ios_ctx_frame;
    unsigned int           ios_ctx_seq;
    /* """ + MARKER + """ (Upstream Madeira #656, TimmyTurner51): cached Mach control port send right
     * for send_thread_signal(). Appended at the END of the WINE_IOS block to preserve frozen offsets
     * in libwineserver.a's prebuilt objects. 0 == MACH_PORT_NULL. */
    unsigned int           ios_send_port;
#endif
};"""

TC_INIT_OLD = """    thread->ios_ctx_frame      = 0;
    thread->ios_ctx_seq        = 0;
#endif"""

TC_INIT_NEW = """    thread->ios_ctx_frame      = 0;
    thread->ios_ctx_seq        = 0;
    thread->ios_send_port      = 0;   /* """ + MARKER + """ */
#endif"""

TC_DESTROY_OLD = """    struct thread *thread = (struct thread *)obj;
    assert( obj->ops == &thread_ops );

    list_remove( &thread->entry );"""

TC_DESTROY_NEW = """    struct thread *thread = (struct thread *)obj;
    assert( obj->ops == &thread_ops );

#ifdef WINE_IOS
    {   /* """ + MARKER + """: drop the cached Mach send right before destroying the thread. */
        extern void release_thread_send_port( struct thread * );
        release_thread_send_port( thread );
    }
#endif
    list_remove( &thread->entry );"""


def patch_one(path: Path, replacements, label: str) -> str:
    text = path.read_text()
    if all(MARKER in text and text.count(new) == 1 for _old, new in replacements):
        return "already"
    for old, _new in replacements:
        if text.count(old) != 1:
            sys.exit(
                f"patch-wine-wineserver-sendport-cache: anchor not found once in {path} ({label}); nothing written"
            )
    updated = text
    for old, new in replacements:
        updated = updated.replace(old, new, 1)
    path.write_text(updated)
    return "patched"


def main():
    root = Path(sys.argv[1] if len(sys.argv) > 1 else "wine")
    th = root / "server/thread.h"
    tc = root / "server/thread.c"
    r1 = patch_one(th, [(TH_OLD, TH_NEW)], "server/thread.h")
    r2 = patch_one(tc, [(TC_INIT_OLD, TC_INIT_NEW), (TC_DESTROY_OLD, TC_DESTROY_NEW)], "server/thread.c")
    if r1 == "already" and r2 == "already":
        print("wineserver sendport cache: already patched")
    else:
        print("wineserver sendport cache: patched")


if __name__ == "__main__":
    main()
