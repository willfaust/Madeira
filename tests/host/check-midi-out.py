#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""MIDI output (env.MADEIRA_MIDI, on by default). Builds build/ntdll-unix/midi_out_ios.c as it is, plays it through the
winmm driver messages of 64-bit and 32-bit programs with the real sound bank, and listens to what comes out.
The bank comes from tools/fetch-soundfont.sh (app/Madeira/soundfont/TimGM6mb.sf2)."""
import os, shutil, subprocess, sys, tempfile
R = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BANK = os.path.join(R, "app/Madeira/soundfont/TimGM6mb.sf2")
UNIX = os.path.join(R, "build/ntdll-unix")
if not os.path.exists(BANK):
    sys.exit("run tools/fetch-soundfont.sh first: " + BANK + " is missing")

src = open(UNIX + "/audio_null_ios.c", encoding="utf-8").read()
cb = src[src.index("static OSStatus ios_audio_render_cb("):]
cb = cb[:cb.index("\n}\n")]
assert cb.index("g_ios_audio_paused") < cb.index("madeira_midi_render(") < cb.index("ios_apply_gain(") < cb.index("g_bg_mute"), \
    "MIDI is mixed after the pause check and before the volume and the background mute"
print("PASS MIDI follows pause, volume and background mute")

def func(head):
    i = src.index(head); d = 0
    for j in range(src.index("{", i), len(src)):
        d += {"{": 1, "}": -1}.get(src[j], 0)
        if not d: return src[i:j + 1] + "\n"

ENDPOINT = r'''
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#define IOS_MAX_STREAMS 16
#define IOS_AUDIO_SAMPLE_RATE 48000u
#define IOS_AUDIO_CHANNELS 2u
typedef int OSStatus; typedef uint32_t UINT32;
struct ios_stream { int started; UINT32 sample_rate, channels; };
static struct { void *au; int running, failed; UINT32 rate; _Atomic uint64_t cb_epoch; } g_dev;
static pthread_mutex_t g_dev_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_bg_keepalive, g_bg_halt, g_midi_client, fail_create; static _Atomic int g_bg_mute, g_dev_suspended, on;
static _Atomic(struct ios_stream *) g_mix[IOS_MAX_STREAMS];
static int ios_dev_create_locked(struct ios_stream *f) { if (fail_create || g_dev.failed) { g_dev.failed = 1; return -1; } g_dev.au = &g_dev; g_dev.rate = f->sample_rate; return 0; }
static OSStatus AudioOutputUnitStart(void *u) { (void)u; on = 1; return 0; }
static OSStatus AudioOutputUnitStop(void *u) { (void)u; on = 0; return 0; }
static int ios_audio_resume_on(void) { return 0; }
static void ios_dev_suspend_locked(void) {}
static void *ticks(void *x) { for (;;) { usleep(500); if (on) g_dev.cb_epoch++; } return x; }
''' + "".join(map(func, ("static int ios_dev_quiesce(void)", "static void ios_dev_start(void)", "static void ios_dev_stop_if_idle(void)",
    "uint32_t madeira_audio_midi_begin(void)", "int madeira_audio_midi_end(void)", "int madeira_audio_background("))) + r'''
int main(void)
{
    pthread_t t; pthread_create(&t, NULL, ticks, NULL);
    fail_create = 1; assert(!madeira_audio_midi_begin() && !g_dev.failed); fail_create = 0;
    assert(madeira_audio_midi_begin() == 48000 && on && g_dev.running);   /* MIDI alone starts the endpoint */
    ios_dev_stop_if_idle(); assert(on);                                   /* another sound ends: MIDI keeps it */
    madeira_audio_background(0, 1, 1); assert(!on);                       /* halted in the background */
    madeira_audio_background(0, 0, 0); assert(on);                        /* and back */
    assert(madeira_audio_midi_end() == 1 && !on);
    struct ios_stream s = { 1, 0, 0 }; g_mix[0] = &s; ios_dev_start();
    madeira_audio_midi_begin(); assert(madeira_audio_midi_end() == 1 && on);   /* the game's other sound goes on */
    puts("PASS the endpoint starts for MIDI alone, halts in the background, comes back, and stops with the last sound");
    return 0;
}
'''

C = r'''
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
static _Thread_local int rendering;
static _Atomic int rt_allocs;
static void *t_malloc(size_t n) { rt_allocs += rendering; return malloc(n); }
static void *t_realloc(void *p, size_t n) { rt_allocs += rendering; return realloc(p, n); }
static void t_free(void *p) { rt_allocs += rendering; free(p); }
#define TSF_MALLOC t_malloc
#define TSF_REALLOC t_realloc
#define TSF_FREE t_free
#include "midi_out_ios.c"

static _Thread_local void *cur = (void *)1;
static unsigned long window;
static int begun, ended;
static uint32_t rate = 48000;
unsigned long ios_wow_base(void) { return window; }
void *ios_jit_current_peb(void) { return cur; }
uint32_t madeira_audio_midi_begin(void) { begun++; return rate; }
int madeira_audio_midi_end(void) { ended++; return 1; }

static _Thread_local struct notify64 note;   /* winmm has one per call */
static uint32_t send64(uint32_t msg, uint64_t user, uint64_t p1, uint64_t p2)
{
    uint32_t err = 999;
    struct params64 a = { 0, msg, user, p1, p2, (uintptr_t)&err, (uintptr_t)&note };
    madeira_midi_out_message(&a, 1);
    return err;
}
static uint64_t open64(uint64_t hmidi)
{
    uint64_t desc[4] = { hmidi, 0x1111, 0x2222, 0 }, inst = 0;
    assert(!send64(MODM_OPEN, (uintptr_t)&inst, (uintptr_t)desc, 0x30000));
    assert(note.send == 1 && note.msg == MM_MOM_OPEN && note.callback == 0x1111 && note.instance == 0x2222
           && note.device == hmidi && note.flags == 3 && inst);
    return inst;
}
static float buf[2 * 48000 * 2];
static void play(int frames) { memset(buf, 0, sizeof buf); rendering = 1;
    for (int i = 0; i < frames; i += 240) madeira_midi_render(buf + 2 * i, 240, 2);
    rendering = 0; }
static double level(int side, int from, int to) { double s = 0; for (int i = from; i < to; i++) s += buf[2*i+side] * buf[2*i+side]; return sqrt(s / (to - from)); }
static double tone(double hz, int from, int to) { double a = 0, b = 0; for (int i = from; i < to; i++) { a += buf[2*i] * cos(2*M_PI*hz*i/48000); b += buf[2*i] * sin(2*M_PI*hz*i/48000); } return sqrt(a*a+b*b) / (to - from); }
static float peak(int frames) { float p = 0; for (int i = 0; i < 2 * frames; i++) if (fabsf(buf[i]) > p) p = fabsf(buf[i]); return p; }
#define DATA(h, a, b, c) assert(!send64(MODM_DATA, h, (a) | (b) << 8 | (c) << 16, 0))
#define OK(what) puts("PASS " what)
static void sx(uint64_t h, const void *d, uint32_t n)
{
    struct { const void *data; uint32_t len, rec; uint64_t user; uint32_t flags, pad; uint64_t next, res; uint32_t off; } hdr = { d, n };
    assert(send64(MODM_LONGDATA, h, (uintptr_t)&hdr, sizeof hdr) == MIDIERR_UNPREPARED);
    assert(!send64(MODM_PREPARE, h, (uintptr_t)&hdr, sizeof hdr) && hdr.flags == MHDR_PREPARED);
    assert(!send64(MODM_LONGDATA, h, (uintptr_t)&hdr, sizeof hdr));
    assert(hdr.flags == (MHDR_PREPARED | MHDR_DONE) && note.msg == MM_MOM_DONE && note.param_1 == (uintptr_t)&hdr);
    assert(!send64(MODM_UNPREPARE, h, (uintptr_t)&hdr, sizeof hdr) && hdr.flags == MHDR_DONE);
}
static _Atomic int stop;
static void *rt(void *x) { static float b[480]; (void)x; while (!stop) { memset(b, 0, sizeof b); madeira_midi_render(b, 240, 2); usleep(200); } return NULL; }
static void *game(void *x) { cur = x; for (int n = 0; n < 4000; n++) { assert(!send64(MODM_DATA, 0, 0x90 | (n & 15) | (30 + n % 60) << 8 | (n & 1 ? 0 : 90) << 16, 0)); if (n % 64 == 0) usleep(300); } return NULL; }

int main(void)
{
    struct out_caps caps;
    assert(madeira_midi_available());
    assert(send64(MODM_GETNUMDEVS, 0, 0, 0) == 1 && !send64(MODM_GETDEVCAPS, 0, (uintptr_t)&caps, sizeof caps));
    assert(caps.name[0] == 'M' && caps.technology == 2 && caps.channel_mask == 0xFFFF);
    { struct params64 a = { 0, MIDM_GETNUMDEVS }; uint32_t e = 9; a.err = (uintptr_t)&e; a.notify = (uintptr_t)&note; note.send = 7;
      madeira_midi_none_message(&a, 1, 1); assert(!e && !note.send);
      a.msg = AUXDM_GETNUMDEVS; e = 9; a.notify = 1; madeira_midi_none_message(&a, 1, 0); assert(!e); }
    play(480); assert(peak(480) == 0 && !begun);
    OK("one output device, no input or aux device, nothing loaded before a game opens it");

    uint64_t h = open64(0xAB);
    assert(begun == 1);
    DATA(h, 0xC0, 80, 0); DATA(h, 0x90, 69, 100); play(48000);          /* square lead, A4 */
    double on = level(0, 24000, 48000);
    assert(on > 0.005 && tone(440, 24000, 48000) > 10 * tone(466.16, 24000, 48000));
    assert(!send64(MODM_DATA, h, 69, 0)); play(48000);                   /* running status, velocity 0 = note off */
    assert(level(0, 40000, 48000) < on / 100);
    OK("A4 sounds at 440 Hz and stops at note off (running status)");
    DATA(h, 0x90, 69, 100); DATA(h, 0xE0, 0x7F, 0x7F); play(48000);
    assert(tone(493.88, 24000, 48000) > 10 * tone(440, 24000, 48000));
    assert(!send64(MODM_RESET, h, 0, 0)); play(48000); assert(level(0, 24000, 48000) < 1e-4);
    DATA(h, 0x90, 69, 100); play(48000); assert(tone(440, 24000, 48000) > 10 * tone(493.88, 24000, 48000));
    OK("pitch wheel bends two semitones; reset silences, straightens the wheel and keeps the instrument");
    send64(MODM_SETVOLUME, 0, 0x0000FFFF, 0); play(24000); assert(level(0, 0, 24000) > 0.005 && level(1, 0, 24000) == 0);
    uint32_t v; send64(MODM_GETVOLUME, 0, (uintptr_t)&v, 0); assert(v == 0xFFFF);
    send64(MODM_SETVOLUME, 0, 0xFFFFFFFF, 0);
    { const uint8_t mv[] = { 0xF0, 0x7F, 0x7F, 4, 1, 0, 0, 0xF7 }, full[] = { 0xF0, 0x7F, 0x7F, 4, 1, 0x7F, 0x7F, 0xF7 };
      sx(h, mv, sizeof mv); play(4800); assert(peak(4800) == 0); sx(h, full, sizeof full); play(4800); assert(peak(4800) > 0); }
    OK("left/right volume and the master volume message");
    { const uint8_t gm[] = { 0xF0, 0x7E, 0x7F, 9, 1, 0xF7 }; sx(h, gm, sizeof gm); }
    assert(tsf_channel_get_preset_number(g_live->sf, 0) == 80); play(24000); assert(tsf_channel_get_preset_number(g_live->sf, 0) == 0);
    play(24000); DATA(h, 0x99, 38, 110); play(24000);
    assert(level(0, 0, 9600) > 0.002 && tsf_channel_get_preset_bank(g_live->sf, 9) == 0 && strstr(tsf_get_presetname(g_live->sf, tsf_channel_get_preset_index(g_live->sf, 9)), "Standard"));
    OK("General MIDI reset; channel 10 plays the drum kit");

    int sounding = 0;
    for (int p = 0; p < 128; p++) { DATA(h, 0xC1, p, 0); DATA(h, 0x91, 60, 100); play(24000); sounding += peak(24000) > 0.003; send64(MODM_RESET, h, 0, 0); play(2400); }
    printf("%s %d of 128 instruments sound\n", sounding == 128 ? "PASS" : "FAIL", sounding); assert(sounding == 128);
    send64(MODM_RESET, h, 0, 0);
    { static const int prog[] = { 0, 33, 48, 61, 25, 73, 56, 11 }; struct timespec a, b;
      for (int c = 0; c < 8; c++) { DATA(h, 0xC0 | c, prog[c], 0); DATA(h, 0x90 | c, 36 + 7 * c, 100); DATA(h, 0x90 | c, 43 + 7 * c, 100); }
      DATA(h, 0x99, 36, 110); DATA(h, 0x99, 42, 100);
      clock_gettime(CLOCK_MONOTONIC, &a); play(48000); clock_gettime(CLOCK_MONOTONIC, &b);
      printf("%s sixteen notes and drums at once: peak %.2f of full scale, %.1f ms of this CPU per second of music\n", peak(48000) < 1 ? "PASS" : "FAIL",
             peak(48000), (b.tv_sec - a.tv_sec) * 1e3 + (b.tv_nsec - a.tv_nsec) / 1e6); assert(peak(48000) < 1 && peak(48000) > 0.1); }
    for (int i = 0; i < 6000; i++) DATA(h, 0x90, i % 128, 100);
    play(48000); play(48000); play(48000); assert(peak(48000) < 1e-3);
    OK("a flooded queue leaves no hanging note");

    cur = (void *)2; uint64_t h2 = open64(0xCD); assert(begun == 1 && h2 != h);
    assert(!send64(MODM_CLOSE, h, 0, 0) && note.device == 0xCD && g_handles[0].owner == (void *)1);   /* a foreign handle value: only its own closes */
    h2 = open64(0xCD); send64(MODM_SETVOLUME, 0, 0, 0);
    madeira_midi_process_ended((void *)2); assert(g_volume == 0xFFFFFFFF && g_live && !ended);
    cur = (void *)1; DATA(h, 0x90, 60, 100); play(4800); assert(peak(4800) > 0);
    assert(!send64(MODM_CLOSE, h, 0, 0) && note.msg == MM_MOM_CLOSE && note.device == 0xAB && !g_live && ended == 1);
    assert(send64(MODM_DATA, h, 0x90, 0) == MMSYSERR_INVALHANDLE);
    open64(1); madeira_midi_process_ended((void *)1); assert(!g_live && ended == 2);
    OK("a program that ends takes only its own handles; the last one frees the synthesizer");
    rate = 0; { uint64_t d[4] = { 1 }, i = 0; assert(send64(MODM_OPEN, (uintptr_t)&i, (uintptr_t)d, 0) == MMSYSERR_ERROR && !i && !g_live); } rate = 48000;
    OK("no endpoint: the open fails cleanly");

    /* a 32-bit program: every pointer is an offset into its window */
    uint8_t *w = mmap(NULL, 1 << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    window = (unsigned long)w;
    uint32_t *g = (uint32_t *)w;
    #define SEND32(m, u, a, b) do { uint32_t p[7] = { 0, m, u, a, b, 0x100, 0x200 }; g[0x40] = 999; memset(w + 0x200, 0xEE, 64); madeira_midi_out_message(p, 0); } while (0)
    g[0x400 / 4] = 0x77; g[0x404 / 4] = 0x88; g[0x408 / 4] = 0x99; g[0x300 / 4 + 1] = 0x5A5A5A5A;
    SEND32(MODM_OPEN, 0x300, 0x400, 0x30000);
    struct notify32 *n32 = (struct notify32 *)(w + 0x200);
    assert(g[0x40] == 0 && n32->send == 1 && n32->msg == MM_MOM_OPEN && n32->callback == 0x88 && n32->instance == 0x99 && n32->device == 0x77 && n32->flags == 3);
    assert((g[0x300 / 4] & 0xFFFF0000u) == HANDLE_TAG && g[0x300 / 4 + 1] == 0x5A5A5A5A && w[0x220] == 0xEE);
    uint32_t t = g[0x300 / 4];
    SEND32(MODM_DATA, t, 0x643C90, 0); assert(!g[0x40] && !n32->send); play(4800); assert(peak(4800) > 0);
    memcpy(w + 0x600, "\xF0\x7E\x7F\x09\x01\xF7", 6); g[0x500 / 4] = 0x600; g[0x504 / 4] = 6;
    SEND32(MODM_PREPARE, t, 0x500, 32); assert(!g[0x40] && g[0x510 / 4] == MHDR_PREPARED);
    SEND32(MODM_LONGDATA, t, 0x500, 32); assert(!g[0x40] && n32->msg == MM_MOM_DONE && n32->param_1 == 0x500 && g[0x510 / 4] == 3);
    SEND32(MODM_CLOSE, t, 0, 0); assert(!g[0x40] && !g_live);
    window = 0;
    OK("the same from a 32-bit program");

    pthread_t r, a, b;
    pthread_create(&r, NULL, rt, NULL);
    cur = (void *)3; open64(3); cur = (void *)4; open64(4);
    pthread_create(&a, NULL, game, (void *)3); pthread_create(&b, NULL, game, (void *)4);
    pthread_join(a, NULL); pthread_join(b, NULL); stop = 1; pthread_join(r, NULL);
    madeira_midi_process_ended((void *)3); madeira_midi_process_ended((void *)4); assert(!g_live);
    OK("two programs and the render thread at once");
    assert(!rt_allocs); OK("the render thread never allocates");
    return 0;
}
'''
with tempfile.TemporaryDirectory() as d:
    open(d + "/t.c", "w").write(C)
    env = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}
    open(d + "/p.c", "w").write("int main(void){return 0;}")
    ccs = [c for c in map(shutil.which, ("clang", "gcc")) if c]
    cc = next((c for c in ccs if not subprocess.run([c, "-fsanitize=address", "-o", d + "/p", d + "/p.c"], capture_output=True).returncode), None)
    if not cc:
        sys.exit("no compiler with the address sanitizer's runtime")
    for san in ("address,undefined", "thread"):
        subprocess.run([cc, "-std=gnu11", "-O1", "-g", "-Wall", "-Werror", "-Wno-unknown-pragmas", "-Wno-unused-function", "-fsanitize=" + san, "-fno-sanitize-recover=all", "-I", UNIX,
                        "-o", d + "/t", d + "/t.c", "-lm", "-lpthread"], check=True)
        r = subprocess.run([d + "/t"], env=dict(env, MADEIRA_MIDI_SOUNDFONT=BANK), text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        print("== " + san + "\n" + r.stdout, end="")
        if r.returncode:
            sys.exit(r.stderr[-3000:])
    open(d + "/e.c", "w").write(ENDPOINT)
    subprocess.run([cc, "-std=gnu11", "-Wall", "-Werror", "-fsanitize=thread", "-o", d + "/e", d + "/e.c", "-lpthread"], check=True)
    subprocess.run([d + "/e"], check=True)
    # which bank, and the off line
    open(d + "/w.c", "w").write('#include "midi_out_ios.h"\n#include <stdio.h>\nunsigned long ios_wow_base(void){return 0;} void *ios_jit_current_peb(void){return 0;}\n'
        'uint32_t madeira_audio_midi_begin(void){return 0;} int madeira_audio_midi_end(void){return 1;}\nint main(void){return !madeira_midi_available();}\n')
    subprocess.run([cc, "-O1", "-I", UNIX, "-o", d + "/w", d + "/w.c", UNIX + "/midi_out_ios.c", "-lm", "-lpthread"], check=True)
    os.makedirs(d + "/docs/SoundFonts")
    def which(**kw):
        r = subprocess.run([d + "/w"], env=dict(env, **kw), capture_output=True, text=True)
        return r.returncode, r.stderr.strip()
    docs = dict(MADEIRA_DOCS_DIR=d + "/docs")
    assert which(**docs)[0] == 1
    assert which(MADEIRA_MIDI_SOUNDFONT=BANK, MADEIRA_MIDI="0") == (1, "[midi] no MIDI output: env.MADEIRA_MIDI = 0")
    for n in ("b.sf2", "C.SF2"):
        shutil.copy(BANK, d + "/docs/SoundFonts/" + n)
    open(d + "/docs/SoundFonts/a.sf2", "w").write("not a bank" * 200)
    assert which(**docs)[1].endswith("sound bank b.sf2")
    assert which(MADEIRA_MIDI_SOUNDFONT="C.SF2", **docs)[1].endswith("sound bank C.SF2")
    print("PASS no bank or env.MADEIRA_MIDI = 0: no device; the player's own bank is picked by name, else the first usable one")
