#!/usr/bin/env python3
"""Verify the X-desktop winproc probe in build/win32u-unix/message_ios.c.

Extracts the production probe block from init_window_call_params() and compiles
it under ASan+UBSan and TSan with a counting getenv() wrapper. Checks:
  - MADEIRA_DESKTOP unset (100,000 calls): 0 log lines, 0 resolutions, 1 getenv().
  - MADEIRA_DESKTOP set (100,000 calls): exactly 30 log lines, 30 resolutions, 1 getenv().
  - 8 concurrent threads x 25,000 calls under TSan: zero data races, exact log
    count (0 when unset, 30 when set), and getenv() called at most once per
    racing init thread (<= 8) and never again after init.
  - build/tools/gen-config-catalog.py still extracts the exact env.MADEIRA_DESKTOP
    entry (including the X-desktop probe note and message_ios.c source).
"""
from __future__ import annotations
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
MSG_SRC = ROOT / "build/win32u-unix/message_ios.c"
CATALOG_GEN = ROOT / "build/tools/gen-config-catalog.py"
CATALOG_SWIFT = ROOT / "app/Madeira/ConfigCatalog.generated.swift"


def extract_probe_block(src: str) -> str:
    fn_start = src.index("static BOOL init_window_call_params(")
    probe_start = src.index("/* X-desktop probe:", fn_start)
    probe_end = src.index("params->hwnd = get_full_window_handle( hwnd );", probe_start)
    block = src[probe_start:probe_end].strip()
    assert "MADEIRA_DESKTOP" in block and "[winproc-dbg]" in block, "unexpected probe block"
    return block


def build_harness(probe_block: str) -> str:
    return f"""
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int BOOL;
typedef unsigned int UINT;
typedef void *HWND;
#define TRUE 1

struct win_proc_params {{
    void *func;
    BOOL ansi;
    void *procA;
    void *procW;
}};

static int g_getenv_calls;
static int g_resolve_calls;

static const char *counted_getenv( const char *name )
{{
    __atomic_fetch_add( &g_getenv_calls, 1, __ATOMIC_RELAXED );
    return getenv( name );
}}

static void get_winproc_params( struct win_proc_params *p, BOOL allow_wow )
{{
    (void)allow_wow;
    __atomic_fetch_add( &g_resolve_calls, 1, __ATOMIC_RELAXED );
    p->procA = (void *)(size_t)0x1001;
    p->procW = (void *)(size_t)0x2002;
}}

#define getenv counted_getenv
static void run_probe_once( struct win_proc_params *params, HWND hwnd, UINT msg, BOOL ansi )
{{
{probe_block}
}}
#undef getenv

struct worker_arg {{
    int calls;
    pthread_mutex_t *mu;
    pthread_cond_t *cv;
    int *ready;
    int total_threads;
}};

static void *worker_main( void *raw )
{{
    struct worker_arg *a = (struct worker_arg *)raw;
    struct win_proc_params params = {{ .func = (void *)(size_t)0x3003, .ansi = 0 }};

    pthread_mutex_lock( a->mu );
    (*a->ready)++;
    if (*a->ready == a->total_threads)
        pthread_cond_broadcast( a->cv );
    else
        while (*a->ready < a->total_threads)
            pthread_cond_wait( a->cv, a->mu );
    pthread_mutex_unlock( a->mu );

    for (int i = 0; i < a->calls; i++)
        run_probe_once( &params, (HWND)(size_t)0x1234, (UINT)(0x0010 + (i & 0xff)), 0 );
    return NULL;
}}

int main( int argc, char **argv )
{{
    int threads = (argc > 1) ? atoi( argv[1] ) : 1;
    int calls = (argc > 2) ? atoi( argv[2] ) : 100000;

    if (threads <= 1)
    {{
        struct win_proc_params params = {{ .func = (void *)(size_t)0x3003, .ansi = 0 }};
        for (int i = 0; i < calls; i++)
            run_probe_once( &params, (HWND)(size_t)0x1234, (UINT)(0x0010 + (i & 0xff)), 0 );
    }}
    else
    {{
        pthread_t tid[16];
        pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
        pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
        int ready = 0;
        struct worker_arg arg = {{ calls, &mu, &cv, &ready, threads }};
        if (threads > 16) return 2;
        for (int t = 0; t < threads; t++)
            if (pthread_create( &tid[t], NULL, worker_main, &arg ) != 0) return 3;
        for (int t = 0; t < threads; t++)
            pthread_join( tid[t], NULL );
    }}

    int after_init_getenv = __atomic_load_n( &g_getenv_calls, __ATOMIC_RELAXED );
    struct win_proc_params tail = {{ .func = (void *)(size_t)0x3003, .ansi = 0 }};
    for (int i = 0; i < 10000; i++)
        run_probe_once( &tail, (HWND)(size_t)0x1234, (UINT)(0x0200 + (i & 0xff)), 0 );
    int final_getenv = __atomic_load_n( &g_getenv_calls, __ATOMIC_RELAXED );

    printf( "getenv=%d post_getenv=%d resolve=%d\\n",
            after_init_getenv,
            final_getenv - after_init_getenv,
            __atomic_load_n( &g_resolve_calls, __ATOMIC_RELAXED ) );
    return 0;
}}
"""


def run_case(exe: Path, threads: int, calls: int, desktop_val: str | None) -> tuple[int, int, int, int, int, str]:
    env = os.environ.copy()
    if desktop_val is None:
        env.pop("MADEIRA_DESKTOP", None)
    else:
        env["MADEIRA_DESKTOP"] = desktop_val
    res = subprocess.run([str(exe), str(threads), str(calls)], env=env, capture_output=True, text=True)
    log_lines = sum(1 for line in res.stderr.splitlines() if "[winproc-dbg]" in line)
    getenv_calls = -1
    post_getenv = -1
    resolve_calls = -1
    for tok in res.stdout.strip().split():
        if tok.startswith("getenv="):
            getenv_calls = int(tok.split("=", 1)[1])
        elif tok.startswith("post_getenv="):
            post_getenv = int(tok.split("=", 1)[1])
        elif tok.startswith("resolve="):
            resolve_calls = int(tok.split("=", 1)[1])
    return res.returncode, getenv_calls, post_getenv, resolve_calls, log_lines, res.stderr


def check_catalog() -> tuple[bool, str]:
    spec = importlib.util.spec_from_file_location("gen_config_catalog", CATALOG_GEN)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    opts = mod.scan()
    matches = [o for o in opts if o["key"] == "env.MADEIRA_DESKTOP"]
    if len(matches) != 1:
        return False, f"expected 1 env.MADEIRA_DESKTOP entry, got {len(matches)}"
    entry = matches[0]
    if not entry["note"].startswith("X-desktop probe:"):
        return False, f"unexpected catalog note: {entry['note']!r}"
    if "build/win32u-unix/message_ios.c" not in entry["sources"]:
        return False, f"missing message_ios.c in {entry['sources']}"
    rendered = mod.render([entry]).splitlines()
    rendered_line = next((line for line in rendered if 'key: "env.MADEIRA_DESKTOP"' in line), None)
    swift_lines = CATALOG_SWIFT.read_text().splitlines()
    swift_line = next((line for line in swift_lines if 'key: "env.MADEIRA_DESKTOP"' in line), None)
    if rendered_line is None or swift_line is None:
        return False, f"missing env.MADEIRA_DESKTOP line (rendered={rendered_line is not None} swift={swift_line is not None})"
    if rendered_line != swift_line:
        return False, f"catalog drift: got={rendered_line!r} want={swift_line!r}"
    return True, f"sources={entry['sources']}"


def main() -> int:
    cc = os.environ.get("CC") or shutil.which("clang") or shutil.which("cc")
    assert cc, "C compiler (clang/cc) not found"

    probe_block = extract_probe_block(MSG_SRC.read_text())
    harness_src = build_harness(probe_block)
    failures = []

    def check(label: str, cond: bool, detail: str) -> None:
        status = "PASS" if cond else "FAIL"
        print(f"{status}: {label} ({detail})")
        if not cond:
            failures.append(f"{label}: {detail}")

    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        src = tmp / "probe.c"
        src.write_text(harness_src)

        asan_exe = tmp / "probe_asan"
        subprocess.run(
            [cc, "-std=gnu11", "-O1", "-g", "-Wall", "-Wextra", "-Werror", "-pthread",
             "-fsanitize=address,undefined", "-fno-sanitize-recover=all", str(src), "-o", str(asan_exe)],
            check=True,
        )

        rc, g, pg, r, logs, err = run_case(asan_exe, 1, 100000, None)
        check("ASan single-thread unset (100k+10k calls)",
              rc == 0 and g == 1 and pg == 0 and r == 0 and logs == 0,
              f"rc={rc} getenv={g} post_getenv={pg} resolve={r} logs={logs}")

        rc, g, pg, r, logs, err = run_case(asan_exe, 1, 100000, "1")
        check("ASan single-thread set=1 (100k+10k calls)",
              rc == 0 and g == 1 and pg == 0 and r == 30 and logs == 30,
              f"rc={rc} getenv={g} post_getenv={pg} resolve={r} logs={logs}")

        rc, g, pg, r, logs, err = run_case(asan_exe, 1, 100000, "0")
        check("ASan single-thread set=0 parity (100k+10k calls)",
              rc == 0 and g == 1 and pg == 0 and r == 30 and logs == 30,
              f"rc={rc} getenv={g} post_getenv={pg} resolve={r} logs={logs}")

        rc, g, pg, r, logs, err = run_case(asan_exe, 1, 100000, "")
        check("ASan single-thread set='' empty-string parity (100k+10k calls)",
              rc == 0 and g == 1 and pg == 0 and r == 30 and logs == 30,
              f"rc={rc} getenv={g} post_getenv={pg} resolve={r} logs={logs}")

        tsan_exe = tmp / "probe_tsan"
        subprocess.run(
            [cc, "-std=gnu11", "-O1", "-g", "-Wall", "-Wextra", "-Werror", "-pthread",
             "-fsanitize=thread", str(src), "-o", str(tsan_exe)],
            check=True,
        )

        rc, g, pg, r, logs, err = run_case(tsan_exe, 8, 25000, None)
        has_race = "ThreadSanitizer" in err
        check("TSan 8x25k+10k concurrent unset",
              rc == 0 and not has_race and 1 <= g <= 8 and pg == 0 and r == 0 and logs == 0,
              f"rc={rc} race={has_race} getenv={g} post_getenv={pg} resolve={r} logs={logs}")

        rc, g, pg, r, logs, err = run_case(tsan_exe, 8, 25000, "1")
        has_race = "ThreadSanitizer" in err
        check("TSan 8x25k+10k concurrent set",
              rc == 0 and not has_race and 1 <= g <= 8 and pg == 0 and r == 30 and logs == 30,
              f"rc={rc} race={has_race} getenv={g} post_getenv={pg} resolve={r} logs={logs}")

    cat_ok, cat_detail = check_catalog()
    check("gen-config-catalog.py env.MADEIRA_DESKTOP entry unchanged", cat_ok, cat_detail)

    if failures:
        print(f"FAILED ({len(failures)} checks)")
        return 1
    print("ALL CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
