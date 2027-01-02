#!/usr/bin/env python3
"""Run the audio driver's own ios_timer_loop (build/ntdll-unix/audio_null_ios.c) on a simulated clock.

A client that never queues more than two 10 ms periods (Microsoft XAudio2 2.7, SDL's WASAPI backend) must not
run dry with MADEIRA_AUDIO_RETRY_MS = 2, a client that fills the ring must be woken exactly as before, and a
paused client must fall back to the 10 ms beat. (audio-short-ring)"""
import os, re, subprocess, sys, tempfile
R = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
src = open(os.path.join(R, "build/ntdll-unix/audio_null_ios.c"), encoding="utf-8").read()

def func(head):
    i = src.index(head); d = 0
    for j in range(src.index("{", i), len(src)):
        d += {"{": 1, "}": -1}.get(src[j], 0)
        if not d: return src[i:j + 1]

parts = "\n".join(func(h) for h in ("static UINT32 ios_audio_lead_ms(void)", "static UINT32 ios_audio_retry_ms(void)",
                                    "static NTSTATUS ios_timer_loop(void *args)"))
parts = "#define IOS_AUDIO_LEAD_MS_DEFAULT 60\n" + parts
C = r'''
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uint32_t UINT32; typedef int NTSTATUS; typedef void *HANDLE;
#define STATUS_SUCCESS 0
#define IOS_AUDIO_SAMPLE_RATE 48000
#define LOG_FN_CALL(n, s) ((void)0)
struct ios_stream { int valid, started, capture; HANDLE event; UINT32 sample_rate, buffer_frames;
    _Atomic uint64_t write_pos, play_pos, st_short; _Atomic uint32_t st_cbs, st_short_cbs, st_cb_max, timer_running, timer_pending;
    _Atomic uint32_t pos_backs, pos_back_max, st_past_wr, st_ring_lap, pos_flips; _Atomic int32_t pos_src, pos_last_src;
    _Atomic uint64_t pos_reported; };
struct timer_loop_params { struct ios_stream *stream; };
static struct { _Atomic uint64_t clamped; } g_dev; static _Atomic int g_dev_suspended;
static struct ios_stream S; static uint64_t T, next_dev, answer, END, wakes; static unsigned cap, q, slice; static uint64_t io_ns, lat_lo, lat_hi; static int paused;
static struct ios_stream *stream_from_handle(struct ios_stream *s) { return s; }
static void ios_audio_timer_thread_rt(void) {}
static void ios_stream_drain(struct ios_stream *s) { (void)s; }
static void ios_mic_watch(struct ios_stream *s) { (void)s; } static UINT32 ios_mic_held(struct ios_stream *s) { (void)s; return 0; }   /* check-audio-microphone.py */
static UINT32 ios_mic_packet(struct ios_stream *s) { (void)s; return 1; }
static int ios_stream_is_live(struct ios_stream *s) { (void)s; return 1; }
static int ios_audio_clock_guard_on(void) { return 0; }
static uint64_t elapsed_frames(struct ios_stream *s) { (void)s; return 0; }
static uint64_t mach_to_ns(uint64_t v) { return v; } static uint64_t ns_to_mach(uint64_t v) { return v; }
static uint64_t mach_absolute_time(void) { return T; }
static uint64_t rnd(void) { static uint64_t x = 88172645463325252ull; x ^= x << 13; x ^= x >> 7; x ^= x << 17; return x; }
static void NtSetEvent(HANDLE e, void *p) { (void)e; (void)p; wakes++; if (!answer) answer = T + lat_lo + rnd() % (lat_hi - lat_lo + 1); }
static void mach_wait_until(uint64_t d) {
    d += 50000;   /* the loop's own cost */
    for (;;) {
        uint64_t n = next_dev; if (answer && answer < n) n = answer;
        if (n > d) break;
        T = n;
        if (answer && n == answer) {
            answer = 0;
            if (!paused && S.write_pos - S.play_pos + q <= cap) S.write_pos += q;   /* one period an event, never past cap */
        } else {
            uint64_t pad = S.write_pos - S.play_pos; unsigned k = pad < slice ? pad : slice;
            S.play_pos += k; S.st_cbs++; if (k < slice) { S.st_short += slice - k; S.st_short_cbs++; }
            next_dev += io_ns;
        }
    }
    T = d; if (T >= END) S.valid = 0;
}
static void usleep(unsigned us) { mach_wait_until(T + us * 1000ull); }
''' + parts + r'''
int main(int c, char **v) {
    struct timer_loop_params p = { &S };
    (void)c; S.valid = S.started = 1; S.event = (HANDLE)1; S.sample_rate = atoi(v[1]); S.buffer_frames = S.sample_rate / 10;
    cap = atoi(v[2]); q = atoi(v[3]); slice = atoi(v[4]); io_ns = strtoull(v[5], 0, 0); lat_lo = strtoull(v[6], 0, 0); lat_hi = strtoull(v[7], 0, 0); paused = atoi(v[8]);
    T = 1; next_dev = io_ns; END = 120000000000ull; S.write_pos = cap;
    freopen("/dev/null", "w", stderr);
    ios_timer_loop(&p);
    printf("%.3f %.1f\n", (double)S.st_short * 1000 / S.sample_rate / 12, (double)wakes / 12); return 0;
}
'''
fails = 0
def ok(c, what):
    global fails; fails += not c; print(("PASS " if c else "FAIL ") + what)
with tempfile.TemporaryDirectory() as d:
    open(d + "/t.c", "w").write(C)
    subprocess.run([os.environ.get("CC", "cc"), "-std=gnu11", "-O1", "-fno-builtin", "-w", "-o", d + "/t", d + "/t.c"], check=True)
    def run(retry, *a):
        env = {k: x for k, x in os.environ.items() if not k.startswith("MADEIRA_")}
        if retry is not None: env["MADEIRA_AUDIO_RETRY_MS"] = str(retry)
        return tuple(map(float, subprocess.run([d + "/t", *map(str, a)], env=env, check=True, capture_output=True, text=True).stdout.split()))
    # rate cap period slice io_ns answer_lo answer_hi paused: the four shapes in the player logs
    shapes = {"XAudio2 2.7, 48 kHz (FFXIII, RE6)": (48000, 960, 480, 240, 4988000), "SDL, 44.1 kHz (Hearts of Iron IV)": (44100, 882, 441, 221, 5000000),
              "SDL, 10.67 ms (SpaceEngine)": (44100, 942, 471, 236, 5333000)}
    for name, s in shapes.items():
        for lat in ((100000, 600000), (200000, 3000000)):
            a, b = run(None, *s, *lat, 0), run(2, *s, *lat, 0)
            print(f"  {name} answer {lat[0]/1e6}-{lat[1]/1e6} ms: gaps per 10 s {a[0]} -> {b[0]} ms, wakes {a[1]:.0f} -> {b[1]:.0f}")
            ok(b[0] < 0.5 and b[0] <= a[0], f"{name}: no gaps with the switch on")
            ok(b[1] < 7000, f"{name}: at most ~600 wakes a second")
    ok(any(run(None, *s, 200000, 3000000, 0)[0] > 5 for s in shapes.values()), "the old beat does run dry in this model")
    full = (48000, 4800, 480, 240, 4988000, 100000, 600000, 0)
    ok(run(None, *full) == run(2, *full), "a client that fills the ring: identical with and without the switch")
    ok(run(None, *full) == run(0, *full) == run(77, *full), "0 or a bad value: as unset")
    pa = run(2, 48000, 960, 480, 240, 4988000, 100000, 600000, 1); pb = run(None, 48000, 960, 480, 240, 4988000, 100000, 600000, 1)
    print("  paused client wakes per 10 s", pb[1], "->", pa[1]); ok(pa[1] < pb[1] + 20, "a paused client falls back to the 10 ms beat")
sys.exit(1 if fails else 0)
