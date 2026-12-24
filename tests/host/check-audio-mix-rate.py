#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""audio-mix-rate (env.MADEIRA_AUDIO_MIX_EXACT, on by default): the real ios_mix_stream() of
build/ntdll-unix/audio_null_ios.c is cut out and run on this host. A client at another rate than the output must be used
up at its exact speed, interpolated, without reading past what the game wrote; at the output's rate, and with the switch
at 0, nothing changes. The shared output is stereo and at least 44.1 kHz."""
import os, shutil, subprocess, sys, tempfile
R = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
src = open(os.path.join(R, "build/ntdll-unix/audio_null_ios.c"), encoding="utf-8").read()
bad = 0
def ok(c, what):
    global bad; bad += not c; print(("PASS " if c else "FAIL ") + what)
def func(head):
    i = src.index(head); d = 0
    for j in range(src.index("{", i), len(src)):
        d += {"{": 1, "}": -1}.get(src[j], 0)
        if not d: return src[i:j + 1] + "\n"

dev = src[src.index("static int ios_dev_create_locked("):]
dev = dev[dev.index("    g_dev.rate ="):dev.index("    ios_audio_gain_init();")]
create = func("static NTSTATUS ios_create_stream(void *args)")
ok(0 < create.find("ios_mix_rate_init();") < create.index("ios_dev_attach(s, p->fmt);"), "the switch is read before the output is made")
C = r'''
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uint32_t UINT32, UInt32; typedef unsigned char BYTE;
struct ios_stream { int started, mixable, is_float, sample_bits; UINT32 buffer_frames, channels, frame_bytes, sample_rate, rate_frac;
    BYTE *ring; float mix_gain[12][2]; _Atomic uint64_t write_pos, play_pos, st_short;
    _Atomic uint32_t st_cbs, st_short_cbs, st_cb_max, st_past_wr, st_ring_lap; };
static int g_pp_audio_nan_on; static struct { UINT32 rate, channels; } g_dev;
static int ios_audio_clock_guard_on(void) { return 0; }
static uint64_t ios_frames_ahead(uint64_t a, uint64_t b) { return a - b; }
static _Atomic int g_mix_rate_on = 1;
''' + func("static void ios_mix_rate_init(void)") + func("static inline float ios_ring_sample(") + func("static void ios_mix_stream(") + \
"static void endpoint(const struct ios_stream *s) {\n" + dev + "}\n" + r'''
int main(int argc, char **argv) {
    UINT32 rate = atoi(argv[1]), devr = atoi(argv[2]), slice = atoi(argv[3]), i; int secs = 20;
    struct ios_stream s = {0}; double worst = 0; float out[2 * 4096]; uint64_t made = 0, done = 0;
    ios_mix_rate_init();
    s.started = s.mixable = s.is_float = 1; s.sample_bits = 32; s.channels = 1; s.frame_bytes = 4; s.sample_rate = rate;
    s.buffer_frames = rate / 10; s.mix_gain[0][0] = s.mix_gain[0][1] = 1; s.ring = calloc(s.buffer_frames, 4);
    endpoint(&s); printf("%u %u ", g_dev.rate, g_dev.channels);
    for (; done + slice <= (uint64_t)secs * devr; done += slice) {
        while (made - s.play_pos < s.buffer_frames) { ((float *)s.ring)[made % s.buffer_frames] = (float)sin(2 * M_PI * 440 * (double)made / rate); made++; }
        s.write_pos = made;
        memset(out, 0, sizeof out); ios_mix_stream(&s, out, slice, 2, devr);
        for (i = 0; i < slice; i++) {
            double e = fabs(out[2 * i + 1] - sin(2 * M_PI * 440 * (double)(done + i) / devr)); if (e > worst) worst = e;
        }
    }
    printf("%.3f %.3f ", (double)s.play_pos / rate / ((double)done / devr), worst);
    /* the ring runs dry: only what is there is used up, and nothing past it is read */
    s.write_pos = s.play_pos + 5; memset(out, 0, sizeof out); ios_mix_stream(&s, out, slice, 2, devr);
    printf("%d %u\n", s.play_pos == s.write_pos, s.st_short_cbs);
    return 0;
}
'''
cc = shutil.which("clang") or shutil.which("cc")
with tempfile.TemporaryDirectory() as d:
    open(d + "/t.c", "w").write(C)
    subprocess.run([cc, "-std=gnu11", "-O1", "-g", "-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-Wall", "-Wno-unused-function", "-o", d + "/t", d + "/t.c", "-lm"], check=True)
    base = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}
    base["ASAN_OPTIONS"] = "detect_leaks=0"
    def run(v, *a):
        return subprocess.run([d + "/t", *map(str, a)], env=dict(base, **({"MADEIRA_AUDIO_MIX_EXACT": v} if v else {})), capture_output=True, text=True, check=True).stdout.split()
    for rate, devr, slice in ((44100, 48000, 256), (44100, 48000, 240), (22050, 48000, 256), (96000, 48000, 256), (48000, 44100, 221)):
        new, old = run(None, rate, devr, slice), run("0", rate, devr, slice)
        print("   %d Hz on %d Hz, %d a pass: speed %s (was %s), worst sample error %s (was %s)" % (rate, devr, slice, new[2], old[2], new[3], old[3]))
        ok(new[2] == "1.000" and float(new[3]) < 0.02, "exact speed and a clean tone")
        ok(new[4:] == ["1", "1"], "a dry ring ends at the last sample")
    ok(float(run("0", 44100, 48000, 256)[2]) > 1.002, "0: runs fast, as before")
    ok(run(None, 48000, 48000, 256)[2:] == run("0", 48000, 48000, 256)[2:], "the same rate: no change")
    ok(run(None, 22050, 48000, 256)[:2] == ["48000", "2"] and run("0", 22050, 48000, 256)[:2] == ["22050", "1"], "a 22 kHz mono first client: 48 kHz stereo output (0: 22 kHz mono)")
    ok(run(None, 44100, 48000, 256)[0] == "44100" and run(None, 96000, 48000, 256)[0] == "96000", "44.1 kHz and up keep their rate")
sys.exit(1 if bad else 0)
