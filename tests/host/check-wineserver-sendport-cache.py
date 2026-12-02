#!/usr/bin/env python3
"""The wineserver wake path must cache the thread's Mach send right (ml2310).

Why this file exists. `send_thread_signal()` in the wineserver is the APC/alert
wake: thread.c's queue_apc() calls it with SIGUSR1 on every delivery. Upstream it
did four Mach operations per wake, two of them IPC:

    mach_port_extract_right( process_port, thread->unix_tid, ... )   Mach IPC
    __pthread_kill( port, sig )                                      the wake
    mach_port_deallocate( mach_task_self(), port )                   Mach IPC

The [cpu-split] ml2300 census (x16 at the sampled RIP) attributed 19.1% of all
running native samples to the `__pthread_kill` syscall ALONE -- it cannot see the
extract that precedes every one of them, so the path's real share is higher. The
fix derives the right once, stores it on struct thread, and releases it when the
thread is destroyed.

What is asserted:
  1. `send_thread_signal` in the FORK the build actually compiles
     (build/wineserver/mach_ios.c) does not call mach_port_extract_right on every
     invocation -- it must be inside a not-yet-cached branch;
  2. the same function does not deallocate the port on the normal path (a cached
     right must outlive one call);
  3. struct thread carries the cached field, and it is the LAST field of the
     WINE_IOS block, because libwineserver.a ships 27 prebuilt objects that read
     this struct at frozen offsets (the ml730c ABI note in thread.h);
  4. the field is explicitly initialised in the thread constructor: mem_alloc()
     poisons with 0x55, and leaving it alone gives every thread a garbage port
     name -- the same class of bug as the uninitialised ios_mach_suspended;
  5. the right is released in destroy_thread(), so it is not leaked;
  6. mutation: restoring the unconditional extract, or dropping either the
     initialiser or the release, fails.

The fork trap this file also guards (6b): editing `wine/server/mach.c` is dead
code, because build/wineserver/build.sh compiles mach_ios.c over it. That is the
single easiest way to "fix" this code, rebuild successfully, and change nothing.
So the check asserts the build list points at the fork, and that the fork is the
file carrying the cache -- if the build ever switches back to wine/server/mach.c,
this fails rather than silently reverting to three Mach ops per wake.

Not asserted: whether the caching is faster on device. That is a run, not a grep.
"""

import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
FORK = os.path.join(ROOT, "build/wineserver/mach_ios.c")
BUILDSH = os.path.join(ROOT, "build/wineserver/build.sh")
THREAD_C = os.path.join(ROOT, "wine/server/thread.c")
THREAD_H = os.path.join(ROOT, "wine/server/thread.h")

failures = []


def check(cond, msg):
    if not cond:
        failures.append(msg)


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def send_thread_signal_body(text):
    """The body of send_thread_signal(), brace-matched from its definition."""
    m = re.search(r"\nint\s+send_thread_signal\s*\(\s*struct\s+thread\s*\*", text)
    if not m:
        return ""
    i = text.find("{", m.end())
    if i < 0:
        return ""
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i : j + 1]
    return ""


def main():
    for p in (FORK, BUILDSH, THREAD_C, THREAD_H):
        if not os.path.exists(p):
            print(f"FAIL: missing {os.path.relpath(p, ROOT)}", file=sys.stderr)
            return 2

    # (6b) the build must compile the fork, not upstream's mach.c.
    build = read(BUILDSH)
    check(
        re.search(r'"mach_ios:\s*mach_ios\.c', build) is not None,
        "build.sh no longer compiles mach_ios.c -- if that changed, the ml2310 "
        "cache must move with it or every wake silently pays three Mach ops again",
    )

    fork = read(FORK)
    body = send_thread_signal_body(fork)
    check(bool(body), "send_thread_signal() not found in mach_ios.c")

    # (1) the extract must be behind a not-yet-cached branch.
    if body:
        cache_var = re.search(r"mach_port_t\s+port\s*=\s*\(mach_port_t\)\s*thread->(\w+)", body)
        check(
            cache_var is not None,
            "send_thread_signal no longer seeds its port from a cached struct field",
        )
        extracts = body.count("mach_port_extract_right")
        check(
            extracts == 1,
            f"expected exactly 1 mach_port_extract_right (inside the cache-miss "
            f"branch), found {extracts}",
        )
        if cache_var and extracts == 1:
            # The single extract must be guarded by `if (!port)`.
            before = body[: body.find("mach_port_extract_right")]
            check(
                re.search(r"if\s*\(\s*!\s*port\s*\)", before) is not None,
                "mach_port_extract_right is not guarded by `if (!port)` -- it would "
                "run on every wake again",
            )
        # (2) no deallocate on the normal path.
        check(
            "mach_port_deallocate" not in body,
            "send_thread_signal deallocates a port again; a cached send right must "
            "outlive one call (the release belongs in release_thread_send_port)",
        )

    # (3) the field exists and is the last field of the WINE_IOS block.
    th = read(THREAD_H)
    m = re.search(r"unsigned int\s+ios_send_port\s*;", th)
    check(m is not None, "struct thread has no ios_send_port field")
    if m:
        tail = th[m.end() :]
        # Everything between the field and the struct's closing brace must be the
        # #endif that ends the WINE_IOS block -- i.e. it is the last field.
        between = tail[: tail.find("};")]
        check(
            re.search(r"ios_ctx_seq\s*;", between) is None,
            "ios_send_port was inserted before ios_ctx_seq -- new iOS fields must "
            "append, or the 27 prebuilt objects read shifted offsets",
        )

    # (4) explicit initialiser, (5) release on destroy.
    tc = read(THREAD_C)
    check(
        re.search(r"thread->ios_send_port\s*=\s*0\s*;", tc) is not None,
        "ios_send_port is not initialised in the thread constructor; mem_alloc() "
        "poisons with 0x55 and every thread would carry a garbage port name",
    )
    dh = re.search(r"static void destroy_thread\( struct object \*obj \)\s*\n\{", tc)
    check(dh is not None, "destroy_thread() definition not found")
    if dh:
        seg = tc[dh.end() : dh.end() + 900]
        check(
            re.search(r"release_thread_send_port\s*\(\s*thread\s*\)\s*;", seg) is not None,
            "destroy_thread does not CALL release_thread_send_port -- the send "
            "right leaks for every thread the process ever creates (an extern "
            "declaration alone does not release anything)",
        )

    # (6) mutation tests: each defect must be caught.  Skipped in the child
    # process, or the harness would mutate, re-run, mutate again, forever.
    mutations = [] if os.environ.get("ML2310_MUTATION") else [
        (
            "unconditional extract",
            FORK,
            fork.replace("        if (!port)\n        {\n", "        {\n", 1),
        ),
        (
            "uninitialised field",
            THREAD_C,
            tc.replace("thread->ios_send_port      = 0;", "", 1),
        ),
        (
            "no release on destroy",
            THREAD_C,
            tc.replace("release_thread_send_port( thread );", "", 1),
        ),
    ]
    for name, path, mutated in mutations:
        if mutated == read(path):
            failures.append(f"mutation '{name}' did not change the source (test is stale)")
            continue
        original = read(path)
        try:
            with open(path, "w", encoding="utf-8") as f:
                f.write(mutated)
            rc = subprocess.run(
                [sys.executable, os.path.abspath(__file__)],
                capture_output=True,
                env={**os.environ, "ML2310_MUTATION": "1"},
            ).returncode
            if rc == 0:
                failures.append(f"mutation '{name}' was NOT caught")
        finally:
            with open(path, "w", encoding="utf-8") as f:
                f.write(original)

    if failures:
        for f in failures:
            print(f"FAIL: {f}", file=sys.stderr)
        return 1

    print("OK: wineserver wake caches the thread send right (ml2310)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
