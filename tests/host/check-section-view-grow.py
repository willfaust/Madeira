#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Copyright 2026 thebcd69 (BCD); harness from BCD 0.1.1024 (LICENSE-BCD.md), modified for Madeira. Idea: willfaust/Madeira #632 (Dragooon).
"""section-view-grow: a MEM_RESERVE view longer than its file extends the file. Source order, then the helpers on real files."""
from pathlib import Path
import os, re, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
virt = (root / "build/ntdll-unix/virtual_ios.c").read_text()
srv = (root / "build/wineserver/mapping_ios.c").read_text()
ok = True


def check(what, cond, detail=""):
    global ok
    print(("ok   " if cond else "FAIL ") + what + ((" -- " + str(detail)[-1500:]) if (detail and not cond) else ""))
    ok = ok and bool(cond)


def body(text, start):
    i = text.index(start)
    return text[i:text.index("\n}\n", i)]


ms = body(virt, "static unsigned int virtual_map_section(")
order = [ms.index(x) for x in ("free_pe_mapping_info( pe_mapping );", "ios_section_view_grow_ok( alloc_type )", "return STATUS_INVALID_VIEW_SIZE;",
                               "res = map_view_ex( &view,", "if (ios_grow && (res = ios_section_view_grow(", "map_file_into_view_ex( view, unix_handle")]
check("images have left, then the refusal branch, the range, the file, the mapping, in that order", order == sorted(order), order)
check("one refusal is left", ms.count("return STATUS_INVALID_VIEW_SIZE;") == 1)
check("only a grown view accepts a commit", "ios_section_view_grown( view ) ? STATUS_SUCCESS : STATUS_ALREADY_COMMITTED" in virt)
mp = body(srv, "DECL_HANDLER(map_view)")
check("the server's section follows the file before its range check",
      mp.index("mapping->size = st.st_size;") < mp.index("req->start >= mapping->size ||") and "!(mapping->flags & SEC_IMAGE) && mapping->fd" in mp)

region = virt[virt.index("/* sectiongrow-test:begin */"):virt.index("/* sectiongrow-test:end */")]
harness = r"""
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#ifndef F_GETPATH
#define F_GETPATH 50   /* Darwin only: the log then says "?" */
#endif
typedef unsigned long SIZE_T;
typedef unsigned int ULONG;
typedef int LONG;
typedef unsigned long long ULONGLONG;
typedef uint64_t mem_size_t;
#define MEM_COMMIT  0x1000
#define MEM_RESERVE 0x2000
#define SEC_FILE 0x00800000
#define STATUS_SUCCESS 0
#define STATUS_INVALID_VIEW_SIZE 0xc000001f
struct file_view { void *base; SIZE_T size; unsigned int protect; };
static LONG InterlockedIncrement( volatile LONG *p ) { return __sync_add_and_fetch( p, 1 ); }
#define MAXLIVE 64
static struct file_view live[MAXLIVE];   /* the views the "process" has */
static struct file_view *find_view( const void *addr, size_t size )
{
    int i;
    for (i = 0; i < MAXLIVE; i++)
        if (live[i].base && (const char *)live[i].base <= (const char *)addr &&
            (const char *)addr + size <= (const char *)live[i].base + live[i].size) return &live[i];
    return NULL;
}
static void make_live( void *base, SIZE_T size )
{
    int i;
    for (i = 0; i < MAXLIVE; i++) if (!live[i].base) { live[i].base = base; live[i].size = size; live[i].protect = SEC_FILE; return; }
    abort();
}
static void kill_live( void *base ) { int i; for (i = 0; i < MAXLIVE; i++) if (live[i].base == base) memset( &live[i], 0, sizeof(live[i]) ); }
""" + region + r"""
#define R(name, val) printf( "RESULT %s=%lld\n", name, (long long)(val) )
static int make_file( const char *dir, const char *name, size_t size, int fill )
{
    char path[PATH_MAX];
    int fd;
    snprintf( path, sizeof(path), "%s/%s", dir, name );
    fd = open( path, O_RDWR | O_CREAT | O_TRUNC, 0644 );
    if (fd < 0) { perror( path ); exit( 2 ); }
    if (fill)
    {
        char buf[4096];
        size_t n;
        memset( buf, 0x5a, sizeof(buf) );
        for (n = 0; n < size; n += sizeof(buf)) if (write( fd, buf, sizeof(buf) ) != (ssize_t)sizeof(buf)) exit( 2 );
        if (ftruncate( fd, (off_t)size )) exit( 2 );
    }
    else if (ftruncate( fd, (off_t)size )) exit( 2 );
    return fd;
}
static long long fsize( int fd ) { struct stat st; fstat( fd, &st ); return st.st_size; }

int main( int argc, char **argv )
{
    const char *mode = argv[1], *dir = argc > 2 ? argv[2] : ".";
    if (!strcmp( mode, "switches" ))
    {
        R( "grow_ok_reserve", ios_section_view_grow_ok( MEM_RESERVE ) );
        R( "grow_ok_commit_only", ios_section_view_grow_ok( MEM_COMMIT ) );
        R( "grow_ok_both", ios_section_view_grow_ok( MEM_RESERVE | MEM_COMMIT ) );
        R( "cap_gb", ios_section_view_cap() >> 30 );
        return 0;
    }
    {
        int fd, p[2], i;
        unsigned int st;
        struct file_view v;
        /* a two-page file asked for 1 GB (LMDB's shape), the caller asked for 100 GB */
        fd = make_file( dir, "data.mdb", 8192, 0 );
        make_live( (void *)0x70000000, 1ull << 30 );
        st = ios_section_view_grow( fd, 8192, 1ull << 30, 100ull << 30, (void *)0x70000000, 1ull << 30 );
        R( "grow_status", st );
        R( "grow_size", fsize( fd ) );
        { struct stat s; fstat( fd, &s ); R( "grow_sparse", (long long)s.st_blocks * 512 < (8 << 20) ); }
        v.base = (void *)0x70000000; v.size = 1ull << 30; v.protect = SEC_FILE;
        R( "grown_yes", ios_section_view_grown( &v ) );
        v.size = 1ull << 20;
        R( "grown_other_size", ios_section_view_grown( &v ) );
        v.base = (void *)0x71000000; v.size = 1ull << 30;
        R( "grown_other_base", ios_section_view_grown( &v ) );
        close( fd );

        /* a file that is not this section's: another size */
        fd = make_file( dir, "other.bin", 8192, 0 );
        make_live( (void *)0x72000000, 1ull << 30 );
        R( "size_mismatch_status", ios_section_view_grow( fd, 4096, 1ull << 30, 1ull << 30, (void *)0x72000000, 1ull << 30 ) );
        R( "size_mismatch_file", fsize( fd ) );
        close( fd );
        /* a pipe */
        if (pipe( p )) return 2;
        R( "pipe_status", ios_section_view_grow( p[0], 0, 1ull << 30, 1ull << 30, (void *)0x73000000, 1ull << 30 ) );
        close( p[0] ); close( p[1] );
        /* a file with no name left */
        fd = make_file( dir, "gone.bin", 8192, 0 );
        { char path[PATH_MAX]; snprintf( path, sizeof(path), "%s/gone.bin", dir ); unlink( path ); }
        R( "unlinked_status", ios_section_view_grow( fd, 8192, 1ull << 30, 1ull << 30, (void *)0x74000000, 1ull << 30 ) );
        R( "unlinked_file", fsize( fd ) );
        close( fd );
        /* no descriptor */
        R( "nofd_status", ios_section_view_grow( -1, 8192, 1ull << 30, 1ull << 30, (void *)0x75000000, 1ull << 30 ) );
        /* grow only: a file longer than the end it is asked to reach is not cut */
        fd = make_file( dir, "long.bin", 1 << 20, 1 );
        make_live( (void *)0x76000000, 1 << 16 );
        R( "never_shrink_status", ios_section_view_grow( fd, 1 << 20, 1 << 16, 1 << 16, (void *)0x76000000, 1 << 16 ) );
        R( "never_shrink_file", fsize( fd ) );
        close( fd );
        /* a capped, nearly full view warns: 7.5 MB written, view of 8 MB, asked 1 GB */
        fd = make_file( dir, "full.mdb", 7864320, 1 );
        make_live( (void *)0x77000000, 8 << 20 );
        R( "warn_status", ios_section_view_grow( fd, 7864320, 8 << 20, 1ull << 30, (void *)0x77000000, 8 << 20 ) );
        close( fd );

        /* the table: the same base again takes its own slot; 16 live views fill it; the 17th is refused with the file untouched;
         * a view that is gone gives its slot back */
        memset( ios_grown_views, 0, sizeof(ios_grown_views) );
        memset( live, 0, sizeof(live) );
        for (i = 0; i < 16; i++)
        {
            char name[32];
            void *base = (void *)(0x100000000ull + (unsigned long long)i * 0x10000000ull);
            snprintf( name, sizeof(name), "t%d.mdb", i );
            fd = make_file( dir, name, 8192, 0 );
            make_live( base, 1 << 20 );
            if (ios_section_view_grow( fd, 8192, 1 << 20, 1 << 20, base, 1 << 20 )) R( "table_fill_failed", i );
            close( fd );
        }
        fd = make_file( dir, "again.mdb", 8192, 0 );
        R( "table_same_base", ios_section_view_grow( fd, 8192, 1 << 20, 1 << 20, (void *)0x100000000ull, 1 << 20 ) );
        close( fd );
        fd = make_file( dir, "t17.mdb", 8192, 0 );
        make_live( (void *)0x300000000ull, 1 << 20 );
        R( "table_17th_status", ios_section_view_grow( fd, 8192, 1 << 20, 1 << 20, (void *)0x300000000ull, 1 << 20 ) );
        R( "table_17th_file", fsize( fd ) );
        kill_live( (void *)0x120000000ull );   /* the view of slot 2 is unmapped */
        R( "table_reuse_status", ios_section_view_grow( fd, 8192, 1 << 20, 1 << 20, (void *)0x300000000ull, 1 << 20 ) );
        R( "table_reuse_file", fsize( fd ) );
        close( fd );
        v.base = (void *)0x300000000ull; v.size = 1 << 20; v.protect = SEC_FILE;
        R( "table_new_grown", ios_section_view_grown( &v ) );
        v.base = (void *)0x120000000ull;
        R( "table_old_grown", ios_section_view_grown( &v ) );
        v.base = (void *)0x130000000ull;
        R( "table_neighbour_grown", ios_section_view_grown( &v ) );
        /* a live entry whose address range is now another kind of view (no SEC_FILE) also gives its slot back */
        {
            int k;
            for (k = 0; k < MAXLIVE; k++) if (live[k].base == (void *)0x130000000ull) live[k].protect = 0;
        }
        fd = make_file( dir, "t18.mdb", 8192, 0 );
        make_live( (void *)0x310000000ull, 1 << 20 );
        R( "table_notfile_reuse_status", ios_section_view_grow( fd, 8192, 1 << 20, 1 << 20, (void *)0x310000000ull, 1 << 20 ) );
        close( fd );
        v.base = (void *)0x130000000ull; v.size = 1 << 20;
        R( "table_notfile_old_grown", ios_section_view_grown( &v ) );
    }
    return 0;
}
"""

env0 = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}
env0["ASAN_OPTIONS"] = "detect_leaks=0"
with tempfile.TemporaryDirectory() as t:
    src, exe = Path(t) / "sg.c", Path(t) / "sg"
    src.write_text(harness)
    b = subprocess.run([os.environ.get("CC", "cc"), "-std=gnu11", "-Wall", "-Wno-unused-function", "-fsanitize=address,undefined",
                        "-fno-sanitize-recover=undefined", "-o", str(exe), str(src)], capture_output=True, text=True)
    check("the helpers compile", b.returncode == 0, b.stderr)

    def run(mode, extra={}):
        r = subprocess.run([str(exe), mode, t], capture_output=True, text=True, env=dict(env0, **extra))
        return r, {k: int(v) for k, v in re.findall(r"^RESULT (\w+)=(-?\d+)$", r.stdout, re.M)}

    if b.returncode == 0:
        G, C = "MADEIRA_SECTION_VIEW_GROW", "MADEIRA_SECTION_VIEW_CAP_GB"
        for extra, want in (({}, (0, 0, 0, 16)), ({G: "0"}, (0, 0, 0, 16)), ({G: "1"}, (1, 0, 1, 16)), ({G: "1", C: "4"}, (1, 0, 1, 4)),
                            ({G: "1", C: "48"}, (1, 0, 1, 48)), ({G: "1", C: "49"}, (1, 0, 1, 16)), ({G: "1", C: "x"}, (1, 0, 1, 16))):
            r, v = run("switches", extra)
            got = tuple(v.get(k) for k in ("grow_ok_reserve", "grow_ok_commit_only", "grow_ok_both", "cap_gb"))
            check("switches %s" % extra, r.returncode == 0 and got == want, (got, r.stderr))
        r, v = run("files")
        BAD = 0xc000001f
        want = {"grow_status": 0, "grow_size": 1 << 30, "grow_sparse": 1, "grown_yes": 1, "grown_other_size": 0, "grown_other_base": 0,
                "size_mismatch_status": BAD, "size_mismatch_file": 8192, "pipe_status": BAD, "unlinked_status": BAD, "unlinked_file": 8192,
                "nofd_status": BAD, "never_shrink_status": 0, "never_shrink_file": 1 << 20, "table_same_base": 0,
                "table_17th_status": BAD, "table_17th_file": 8192, "table_reuse_status": 0, "table_reuse_file": 1 << 20,
                "table_new_grown": 1, "table_old_grown": 0, "table_neighbour_grown": 1, "table_notfile_reuse_status": 0,
                "table_notfile_old_grown": 0, "warn_status": 0}
        check("runs clean", r.returncode == 0 and "table_fill_failed" not in v, r.stderr)
        for k, w in want.items():
            check(k, v.get(k) == w, (v.get(k), w))
        check("a nearly full capped view warns", "WARNING" in r.stderr, r.stderr)
print("PASS: section-view-grow" if ok else "FAILED: section-view-grow")
sys.exit(0 if ok else 1)
