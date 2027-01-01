#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify the Overwatch 2 Wine FP context, FEX patch stack, and recommendation changes."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
failures = 0


def check(cond, what):
    global failures
    print(("PASS: " if cond else "FAIL: ") + what)
    if not cond:
        failures += 1


# 1. Wine split ARM64 floating-point context flags in signal_arm64_ios.c.
sig = (root / "build/ntdll-unix/signal_arm64_ios.c").read_text(encoding="utf-8")
set_fn = sig[sig.index("NTSTATUS WINAPI NtSetContextThread("):sig.index("NTSTATUS WINAPI NtGetContextThread(")]
get_fn = sig[sig.index("NTSTATUS WINAPI NtGetContextThread("):sig.index("NTSTATUS WINAPI NtGetContextThread(") + 6000]

set_fp = set_fn[set_fn.index("if (flags & (CONTEXT_FLOATING_POINT | CONTEXT_ARM64_FLOATING_POINT_LOW))"):
                set_fn.index("if (flags & CONTEXT_ARM64_X18)")]
get_fp = get_fn[get_fn.index("if (needed_flags & (CONTEXT_FLOATING_POINT | CONTEXT_ARM64_FLOATING_POINT_LOW))"):
                get_fn.index("if (needed_flags & CONTEXT_DEBUG_REGISTERS)")]

check("CONTEXT_ARM64_FLOATING_POINT_LOW" in set_fp and "CONTEXT_ARM64_FLOATING_POINT_HIGH" in set_fp,
      "NtSetContextThread handles LOW and HIGH ARM64 floating-point flags")
check("frame->restore_flags |= CONTEXT_FLOATING_POINT & ~CONTEXT_ARM64;" in set_fp,
      "NtSetContextThread marks frame->restore_flags for floating-point restore")
check("CONTEXT_ARM64_FLOATING_POINT_LOW" in get_fp and "CONTEXT_ARM64_FLOATING_POINT_HIGH" in get_fp,
      "NtGetContextThread handles LOW and HIGH ARM64 floating-point flags")

cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
if cc:
    harness = f"""
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define CONTEXT_ARM64 0x00400000u
#define CONTEXT_FLOATING_POINT (CONTEXT_ARM64 | 0x00000004u)
#define CONTEXT_ARM64_FLOATING_POINT_LOW (CONTEXT_ARM64 | 0x00000040u)
#define CONTEXT_ARM64_FLOATING_POINT_HIGH (CONTEXT_ARM64 | 0x00000080u)

typedef struct {{ uint64_t Low, High; }} VReg;
typedef struct {{
    uint32_t ContextFlags, Fpcr, Fpsr;
    VReg V[32];
}} CONTEXT;
typedef struct {{
    uint32_t restore_flags, fpcr, fpsr;
    VReg v[32];
}} FRAME;

static void run_set(FRAME *frame, const CONTEXT *context, uint32_t flags) {{
    {set_fp}
}}

static void run_get(const FRAME *frame, CONTEXT *context, uint32_t needed_flags) {{
    {get_fp}
}}

int main(void) {{
    FRAME f;
    CONTEXT c;
    memset(&f, 0, sizeof(f));
    memset(&c, 0, sizeof(c));
    for (int i = 0; i < 32; i++) {{
        c.V[i].Low = 0x100u + (uint64_t)i;
        c.V[i].High = 0x200u + (uint64_t)i;
    }}
    c.Fpcr = 0x1234u;
    c.Fpsr = 0x5678u;

    /* LOW updates V0..V15 and Fpcr/Fpsr only, and sets restore_flags. */
    run_set(&f, &c, CONTEXT_ARM64_FLOATING_POINT_LOW & ~CONTEXT_ARM64);
    if (f.fpcr != 0x1234u || f.fpsr != 0x5678u || f.v[0].Low != 0x100u || f.v[15].High != 0x20fu) return 1;
    if (f.v[16].Low != 0 || f.v[31].High != 0) return 2;
    if ((f.restore_flags & (CONTEXT_FLOATING_POINT & ~CONTEXT_ARM64)) == 0) return 3;

    /* HIGH updates V16..V31 only, and sets restore_flags. */
    memset(&f, 0, sizeof(f));
    run_set(&f, &c, CONTEXT_ARM64_FLOATING_POINT_HIGH & ~CONTEXT_ARM64);
    if (f.fpcr != 0 || f.fpsr != 0 || f.v[0].Low != 0 || f.v[15].High != 0) return 4;
    if (f.v[16].Low != 0x110u || f.v[31].High != 0x21fu) return 5;
    if ((f.restore_flags & (CONTEXT_FLOATING_POINT & ~CONTEXT_ARM64)) == 0) return 6;

    /* Get with LOW reads V0..V15 + Fpcr/Fpsr and reports LOW flag. */
    memset(&f, 0, sizeof(f));
    for (int i = 0; i < 32; i++) {{
        f.v[i].Low = 0x300u + (uint64_t)i;
        f.v[i].High = 0x400u + (uint64_t)i;
    }}
    f.fpcr = 0xaaaau;
    f.fpsr = 0xbbbbu;
    memset(&c, 0, sizeof(c));
    run_get(&f, &c, CONTEXT_ARM64_FLOATING_POINT_LOW & ~CONTEXT_ARM64);
    if (c.Fpcr != 0xaaaau || c.Fpsr != 0xbbbbu || c.V[0].Low != 0x300u || c.V[15].High != 0x40fu) return 7;
    if (c.V[16].Low != 0 || (c.ContextFlags & CONTEXT_ARM64_FLOATING_POINT_LOW) != CONTEXT_ARM64_FLOATING_POINT_LOW) return 8;

    /* Get with HIGH reads V16..V31 and reports HIGH flag. */
    memset(&c, 0, sizeof(c));
    run_get(&f, &c, CONTEXT_ARM64_FLOATING_POINT_HIGH & ~CONTEXT_ARM64);
    if (c.Fpcr != 0 || c.V[0].Low != 0 || c.V[16].Low != 0x310u || c.V[31].High != 0x41fu) return 9;
    if ((c.ContextFlags & CONTEXT_ARM64_FLOATING_POINT_HIGH) != CONTEXT_ARM64_FLOATING_POINT_HIGH) return 10;

    return 0;
}}
"""
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "fp_ctx_test.c"
        exe = Path(tmp) / "fp_ctx_test"
        src.write_text(harness, encoding="utf-8")
        build = subprocess.run([cc, "-Wall", "-Wextra", "-Werror", str(src), "-o", str(exe)],
                               capture_output=True, text=True)
        check(build.returncode == 0, "FP context C test builds cleanly" + (": " + build.stderr if build.returncode else ""))
        if build.returncode == 0:
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            check(run.returncode == 0, f"FP context LOW/HIGH set & get behaviour (rc={run.returncode})")

# 2. FEX patch stack: core vs opt-in defaults and clean apply/reverse on pinned FEX.
patches = [
    root / "build/fex-patches/0125-fex-noexec-inval.patch",
    root / "build/fex-patches/0126-fex-subpage-read.patch",
    root / "build/fex-patches/0127-fex-section-mtrack.patch",
]
check(all(p.is_file() for p in patches), "patches 0125..0127 exist")
p125, p126, p127 = [p.read_text(encoding="utf-8") for p in patches]
check('getenv("MADEIRA_FEX_NOEXEC_INVAL")' in p125
      and "!(NoExecInval && NoExecInval[0] == '0' && NoExecInval[1] == '\\0')" in p125,
      "0125-fex-noexec-inval defaults on with MADEIRA_FEX_NOEXEC_INVAL=0 off switch")
check('getenv("MADEIRA_FEX_SUBPAGE_READ")' in p126
      and 'Opt && (!strcmp(Opt, "1") || IosNameInList(Opt, AppName))' in p126,
      "0126-fex-subpage-read is opt-in via MADEIRA_FEX_SUBPAGE_READ")
check('ListedHere("MADEIRA_FEX_SECTION_MTRACK")' in p127,
      "0127-fex-section-mtrack is opt-in via MADEIRA_FEX_SECTION_MTRACK")

fex = root / "FEX"
if (fex / "CMakeLists.txt").is_file() and shutil.which("git"):
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp) / "FEX"
        subprocess.run(["git", "-C", str(fex), "worktree", "add", "--detach", "-q", str(work), "HEAD"], check=True)
        try:
            ok = True
            for p in patches:
                r = subprocess.run(["git", "-C", str(work), "apply", str(p)], capture_output=True, text=True)
                if r.returncode != 0:
                    print(r.stderr)
                    ok = False
                    break
            check(ok, "0125..0127 apply cleanly in order on pinned FEX")
            if ok:
                rev_ok = True
                for p in reversed(patches):
                    r = subprocess.run(["git", "-C", str(work), "apply", "--reverse", str(p)], capture_output=True, text=True)
                    if r.returncode != 0:
                        print(r.stderr)
                        rev_ok = False
                        break
                check(rev_ok, "0125..0127 reverse-apply cleanly in reverse order")
        finally:
            subprocess.run(["git", "-C", str(fex), "worktree", "remove", "--force", str(work)], capture_output=True)

# 3. Config catalog, recommendations, and GameOnlyProbes.
catalog = (root / "app/Madeira/ConfigCatalog.generated.swift").read_text(encoding="utf-8")
gen = (root / "build/tools/gen-config-catalog.py").read_text(encoding="utf-8")
for key in ("env.MADEIRA_FEX_NOEXEC_INVAL", "env.MADEIRA_FEX_SUBPAGE_READ", "env.MADEIRA_FEX_SECTION_MTRACK"):
    check(f'"{key}"' in catalog and f'"{key}"' in gen, f"{key} is listed in catalog and generator")

recs = (root / "app/Madeira/GameRecommendations.swift").read_text(encoding="utf-8")
for name in ("battleNet", "battleNetSetupV2", "overwatch2"):
    m = re.search(rf'static let {name} = GameRecommendation\(.*?config: """(.*?)"""', recs, re.S)
    assert m, f"{name} not found"
    lines = {line.strip() for line in m.group(1).splitlines()}
    expected = {
        "env.MADEIRA_SUBPAGE_SWEEP = 0",
        "env.MADEIRA_FEX_SUBPAGE_READ = Overwatch.exe",
        "env.MADEIRA_FEX_SECTION_MTRACK = Overwatch.exe",
        "env.MADEIRA_FEX_CODEBUF_ONCE = 1",
        "env.MADEIRA_EC_STALE_NOEXEC = 1",
        "env.MADEIRA_BLOCK_RING = 0",
    }
    check(expected <= lines and "env.MADEIRA_EC_EXIT_HINT_TRACE = 1" not in lines,
          f"{name} carries Overwatch 2 opt-in settings and drops MADEIRA_EC_EXIT_HINT_TRACE")

bcd = (root / "app/Madeira/LibraryBCD.swift").read_text(encoding="utf-8")
check('Probe(key: "MADEIRA_EC_EXIT_PROBE", steamIDs: [], programs: [], titles: [], words: [])' in bcd
      and 'Probe(key: "MADEIRA_EC_PTR_ORIGIN", steamIDs: [], programs: [], titles: [], words: [])' in bcd,
      "GameOnlyProbes exports MADEIRA_EC_EXIT_PROBE=0 and MADEIRA_EC_PTR_ORIGIN=0 for Overwatch 2")

sys.exit(1 if failures else 0)
