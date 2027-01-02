#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""audio-own-streams (env.MADEIRA_AUDIO_OWN_STREAMS, on by default): all Windows programs of a session share one table
of sound streams. A program that exits or is ended must take only its own streams with it.
The table's code is cut out of build/ntdll-unix/audio_null_ios.c and run on this host with stand-ins."""
import os, re, shutil, subprocess, sys, tempfile
R = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
src = open(os.path.join(R, "build/ntdll-unix/audio_null_ios.c"), encoding="utf-8").read()
srv = open(os.path.join(R, "build/ntdll-unix/server_ios.c"), encoding="utf-8").read()
bad = 0
def ok(c, what):
    global bad; bad += not c; print(("PASS " if c else "FAIL ") + what)

def func(head):
    i = src.index(head); d = 0
    for j in range(src.index("{", i), len(src)):
        d += {"{": 1, "}": -1}.get(src[j], 0)
        if not d: return src[i:j + 1] + "\n"

wrapper = srv[srv.index("void process_exit_wrapper( int status )\n{"):]
wrapper = wrapper[:wrapper.index("\n}\n")]
ok("ios_audio_process_ended( dead_peb );" in wrapper and "ios_audio_process_ended( session ? session : caller );" in wrapper,
   "a helper's end and the game's own end both reach the table")
ok("s->owner = ios_jit_current_peb();" in func("static NTSTATUS ios_create_stream(void *args)"), "a new stream records its program")
ok("pthread_mutex_init(&g_streams_lock" not in src, "starting a program does not init the shared lock again")

C = r'''
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#define IOS_MAX_STREAMS 16
#define STATUS_SUCCESS 0
#define LOG_FN_CALL(n, s) ((void)0)
typedef int NTSTATUS;
struct ios_stream { void *owner; int valid, started; };
static struct ios_stream *g_streams[IOS_MAX_STREAMS];
static pthread_mutex_t g_streams_lock = PTHREAD_MUTEX_INITIALIZER;
static void *cur; static int detached, stops;
void *ios_jit_current_peb(void) { return cur; }
static void ios_dev_detach(struct ios_stream *s) { (void)s; detached++; }
static void ios_dev_stop_if_idle(void) { stops++; }
static void ios_mic_close(struct ios_stream *s) { (void)s; }   /* check-audio-microphone.py */
static void madeira_midi_process_ended(void *peb) { (void)peb; }   /* check-midi-out.py */
''' + func("static int ios_audio_own_streams_on(void)") + func("static void ios_end_streams(void *peb") + \
    func("void ios_audio_process_ended(void *peb)") + func("static NTSTATUS ios_process_detach(void *args)") + r'''
static struct ios_stream *add(int slot, long peb) { struct ios_stream *s = calloc(1, sizeof *s); s->owner = (void *)peb; s->valid = s->started = 1; return g_streams[slot] = s; }
int main(void) {
    struct ios_stream *game = add(0, 1), *launcher = add(1, 2), *helper = add(2, 3);
    cur = (void *)2; ios_process_detach(NULL);                      /* the launcher closes */
    printf("%d%d%d ", game->started, launcher->started, helper->started);
    ios_audio_process_ended((void *)3);                             /* the helper is ended, no detach */
    printf("%d%d%d ", game->started, launcher->started, helper->started);
    printf("%d %d %d\n", g_streams[0] == game, detached, stops);
    return 0;
}
'''
cc = shutil.which("clang") or shutil.which("cc")
with tempfile.TemporaryDirectory() as d:
    open(d + "/t.c", "w").write(C)
    subprocess.run([cc, "-Wall", "-Werror", "-o", d + "/t", d + "/t.c", "-lpthread"], check=True)
    base = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}
    run = lambda v: subprocess.run([d + "/t"], env=dict(base, **({"MADEIRA_AUDIO_OWN_STREAMS": v} if v else {})), capture_output=True, text=True, check=True).stdout.strip()
    ok(run(None) == run("1") == "101 100 1 2 2", "the game keeps its sound; the launcher's and the helper's end")
    ok(run("0") == "000 000 0 3 0", "0: every stream ends, as before")
sys.exit(1 if bad else 0)
