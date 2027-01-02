#!/usr/bin/env python3
"""bcd-audio-clock-guard-1 (Upstream Madeira #655 by TimmyTurner51, via BCD 0.1.1009 by thebcd69).
Compiles the real switch block, struct ios_stream, ios_get_current_padding and ios_get_position cut out of
build/ntdll-unix/audio_null_ios.c against small stubs and checks:
  switch off (unset): answers are exactly the old ones (padding wraps to "full", position follows the source).
  switch on (=1):     padding of the impossible ordering is 0, position never steps back across a source flip.
No Wine runs. Usage: check-audio-clock-guard-port.py
"""
from pathlib import Path
import subprocess, sys, tempfile, os

root = Path(__file__).resolve().parents[2]
src = (root / "build/ntdll-unix/audio_null_ios.c").read_text()

def cut(start, end):
    a = src.index(start)
    return src[a:src.index(end, a)]

assert src.count("madeira fix-marker: bcd-audio-clock-guard-1") == 1
switch = cut("static _Atomic int g_clock_guard = -1;", "/* Madeira: env.MADEIRA_PP_OFF")
stream = cut("struct ios_stream {", "/* ml739: one stream object per client")
padding = cut("static NTSTATUS ios_get_current_padding(void *args) {", "static NTSTATUS ios_get_next_packet_size(")
position = cut("static NTSTATUS ios_get_position(void *args) {", "\n}\n") + "\n}\n"
guard = (root / "build/ntdll-unix/audio_clock_guard.h").read_text()

harness = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdatomic.h>
typedef unsigned char BYTE; typedef uint16_t WORD; typedef uint32_t UINT32, DWORD, UInt32; typedef uint64_t UINT64;
typedef void *HANDLE; typedef int BOOL; typedef int NTSTATUS; typedef int32_t HRESULT; typedef uint64_t stream_handle;
#define STATUS_SUCCESS 0
#define S_OK 0
#define AUDCLNT_E_NOT_INITIALIZED ((HRESULT)0x88890001L)
#define IOS_AUDIO_SAMPLE_RATE 48000u
#define LOG_FN_CALL(i, n) do { } while (0)
struct get_current_padding_params { stream_handle stream; HRESULT result; UINT32 *padding; };
struct get_position_params { stream_handle stream; BOOL device; HRESULT result; UINT64 *pos; UINT64 *qpctime; };
static uint64_t fake_now;                       /* ns */
static uint64_t mach_absolute_time(void) { return fake_now; }
static uint64_t mach_continuous_time(void) { return fake_now; }
static uint64_t mach_to_ns(uint64_t m) { return m; }
""" + guard + switch + stream + r"""
static int fake_live; static uint64_t fake_elapsed;
static int ios_stream_is_live(const struct ios_stream *s) { (void)s; return fake_live; }
static uint64_t elapsed_frames(const struct ios_stream *s) { (void)s; return fake_elapsed; }
static UINT32 ios_mic_held(const struct ios_stream *s) { (void)s; return 0; }   /* check-audio-microphone.py */
static struct ios_stream *stream_from_handle(stream_handle h) { return (struct ios_stream *)(uintptr_t)h; }
""" + padding + position + r"""
static int fails;
static void expect(const char *what, uint64_t got, uint64_t want)
{ if (got != want) { fails++; printf("FAIL %s: got %llu want %llu\n", what, (unsigned long long)got, (unsigned long long)want); } }

int main(int argc, char **argv)
{
    int on = argc > 1 && !strcmp(argv[1], "on");
    struct ios_stream *s = calloc(1, sizeof(*s));
    struct get_current_padding_params pp = { (stream_handle)(uintptr_t)s, 0, NULL };
    struct get_position_params gp = { (stream_handle)(uintptr_t)s, 0, 0, NULL, NULL };
    UINT32 pad = 0; UINT64 pos = 0;
    pp.padding = &pad; gp.pos = &pos;
    if (on) setenv("MADEIRA_AUDIO_CLOCK_GUARD", "1", 1); else unsetenv("MADEIRA_AUDIO_CLOCK_GUARD");
    expect("init returns the switch", (uint64_t)ios_audio_clock_guard_init(), (uint64_t)on);
    expect("on() matches", (uint64_t)ios_audio_clock_guard_on(), (uint64_t)on);
    s->buffer_frames = 4800; s->sample_rate = 48000;
    atomic_store(&s->pos_last_src, -1);

    /* padding, normal ordering: same answer either way */
    fake_live = 1; atomic_store(&s->write_pos, 1000); atomic_store(&s->play_pos, 400);
    ios_get_current_padding(&pp); expect("padding normal", pad, 600);
    /* padding, impossible ordering (play past write): old code says FULL, guard says empty */
    atomic_store(&s->write_pos, 400); atomic_store(&s->play_pos, 1000);
    ios_get_current_padding(&pp); expect("padding play-past-write", pad, on ? 0 : 4800);

    /* position: live 48000, then the endpoint goes away and the synthesized clock says 1000 */
    fake_now = 1000000000ull; fake_live = 1; atomic_store(&s->play_pos, 48000);
    ios_get_position(&gp); expect("position live", pos, 48000);
    fake_live = 0; fake_elapsed = 1000; fake_now += 10000000ull;   /* +10 ms */
    ios_get_position(&gp);
    /* off: the old answer (a step back to 1000). on: re-anchored fallback, 48000 + 10 ms = 48480 */
    expect("position after losing the device", pos, on ? 48480 : 1000);
    /* device back with a play_pos behind what was reported: off steps back, on holds */
    fake_live = 1; atomic_store(&s->play_pos, 48100);
    ios_get_position(&gp); expect("position device back", pos, on ? 48480 : 48100);
    if (on) { expect("one backward step absorbed", atomic_load(&s->pos_backs), 1);
              expect("worst step", atomic_load(&s->pos_back_max), 380); }
    else    { expect("nothing counted when off", atomic_load(&s->pos_backs), 0);
              expect("pos_reported untouched when off", atomic_load(&s->pos_reported), 0); }
    atomic_store(&s->play_pos, 50000);
    ios_get_position(&gp); expect("position moves on", pos, 50000);
    if (!fails) printf("PASS (%s)\n", on ? "switch on" : "switch off: old answers");
    fflush(stdout); free(s);
    return fails != 0;
}
"""
with tempfile.TemporaryDirectory() as d:
    c = Path(d) / "h.c"; c.write_text(harness)
    exe = str(Path(d) / "h")
    subprocess.run([os.environ.get("CC", "cc"), "-std=gnu11", "-Wall", "-Wextra", "-Wno-unused-function", "-Werror",
                    "-fsanitize=address,undefined", str(c), "-o", exe], check=True)
    rc = subprocess.run([exe]).returncode | subprocess.run([exe, "on"]).returncode
sys.exit(rc)
