#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_MICROPHONE: programs record from the microphone.

The driver's own recording code is cut out of build/ntdll-unix/audio_null_ios.c and run on this host with a stand-in
for AudioQueue: which device is offered, the samples a program reads, a program that falls behind, and when the
microphone is open. The app's part (permission, audio session) is read from the sources."""
from pathlib import Path
import os, plistlib, re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / "build/ntdll-unix/audio_null_ios.c").read_text(encoding="utf-8")
bad = 0


def ok(what, cond):
    global bad
    bad += not cond
    print(("PASS " if cond else "FAIL ") + what)


def func(head):
    assert src.count(head) == 1, (head, src.count(head))
    i = src.index(head)
    return src[i:src.index("\n}\n", i) + 3]


def line(start):
    i = src.index(start)
    return src[i:src.index("\n", i) + 1]


types = src[src.index("typedef int NTSTATUS;"):src.index("/* ------------------- WoW64 guest window")]
types = types.replace("#define AUDCLNT_E_NOT_INITIALIZED 0x88890001L\n", "")   # there twice
mic = src[src.index("#define IOS_MIC_BUFFERS"):src.index("/* silent-mic. From BCD")]
code = r"""
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef int32_t OSStatus; typedef uint32_t UInt32; typedef struct AudioTimeStamp AudioTimeStamp;
typedef struct AudioStreamPacketDescription AudioStreamPacketDescription;
typedef struct { double mSampleRate; UInt32 mFormatID, mFormatFlags, mBytesPerPacket, mFramesPerPacket, mBytesPerFrame, mChannelsPerFrame, mBitsPerChannel, mReserved; } AudioStreamBasicDescription;
enum { kAudioFormatLinearPCM = 1, kAudioFormatFlagIsFloat = 1, kAudioFormatFlagIsSignedInteger = 4, kAudioFormatFlagIsPacked = 8 };
typedef struct { void *mAudioData; UInt32 mAudioDataByteSize; } *AudioQueueBufferRef;
struct queue; typedef struct queue *AudioQueueRef;
typedef void (*input_cb)(void *, AudioQueueRef, AudioQueueBufferRef, const AudioTimeStamp *, UInt32, const AudioStreamPacketDescription *);
struct queue { input_cb cb; void *ref; AudioStreamBasicDescription f; };
static int open_queues, opened, start_error;
static OSStatus AudioQueueNewInput(const AudioStreamBasicDescription *f, input_cb cb, void *ref, void *l, void *m, UInt32 fl, AudioQueueRef *q)
{ *q = calloc(1, sizeof **q); (*q)->cb = cb; (*q)->ref = ref; (*q)->f = *f; open_queues++; return 0; }
static OSStatus AudioQueueAllocateBuffer(AudioQueueRef q, UInt32 n, AudioQueueBufferRef *b) { return 0; }
static OSStatus AudioQueueEnqueueBuffer(AudioQueueRef q, AudioQueueBufferRef b, UInt32 n, void *d) { return 0; }
static OSStatus AudioQueueStart(AudioQueueRef q, void *t) { if (!start_error) opened++; return start_error; }
static OSStatus AudioQueueDispose(AudioQueueRef q, int now) { open_queues--; free(q); return 0; }
#define LOG_FN_CALL(a, b)
#define IOS_AUDIO_SAMPLE_RATE 48000u
#define IOS_AUDIO_CHANNELS 2u
static _Atomic int g_bg_mute;
static uint64_t T = 1000000000;
static uint64_t mach_absolute_time(void) { return T; }
static uint64_t mach_continuous_time(void) { return T; }
static uint64_t mach_to_ns(uint64_t t) { return t; }
""" + types + line("static const char IOS_DEVICE_NAME[]") + line("static const char IOS_CAPTURE_DEVICE_NAME[]") + \
    line("static const char IOS_MIC_DEVICE_NAME[]") + func("struct ios_stream {").rstrip() + r"""
static struct ios_stream *stream_from_handle(stream_handle h) { return (struct ios_stream *)(uintptr_t)h; }
""" + line("static inline int ios_silent_byte") + mic + func("static int ios_audio_capture_on(void)") + \
    func("static NTSTATUS ios_get_endpoint_ids(void *args)") + func("static NTSTATUS ios_get_capture_buffer(void *args)") + \
    func("static NTSTATUS ios_release_capture_buffer(void *args)") + func("static NTSTATUS ios_get_next_packet_size(void *args)") + r"""
#define CHECK(c) do { if (!(c)) { printf("line %d: %s\n", __LINE__, #c); exit(1); } } while (0)
static struct ios_stream *make(UINT32 rate, UINT32 ch, int bits, int is_float) {
    struct ios_stream *s = calloc(1, sizeof *s);
    s->capture = 2; s->valid = s->started = 1; s->sample_rate = rate; s->channels = ch; s->sample_bits = bits; s->is_float = is_float;
    s->frame_bytes = ch * bits / 8; s->buffer_frames = rate / 10;
    s->ring = calloc(2 * s->buffer_frames, s->frame_bytes); s->render_scratch = calloc(s->buffer_frames, s->frame_bytes);
    ios_mic_open(s); CHECK(s->mic); return s;
}
static void feed(struct ios_stream *s, const void *data, UINT32 bytes) {   /* what the microphone hears */
    struct { void *mAudioData; UInt32 mAudioDataByteSize; } b = { (void *)data, bytes };
    ((AudioQueueRef)s->mic)->cb(s, s->mic, (AudioQueueBufferRef)&b, NULL, 0, NULL);
}
static HRESULT get(struct ios_stream *s, BYTE **d, UINT32 *n, UINT *fl, UINT64 *pos) {
    struct get_capture_buffer_params p = { .stream = (uintptr_t)s, .data = d, .frames = n, .flags = fl, .devpos = pos };
    ios_get_capture_buffer(&p); return p.result;
}
static HRESULT put(struct ios_stream *s, UINT32 n) {
    struct release_capture_buffer_params p = { .stream = (uintptr_t)s, .done = n }; ios_release_capture_buffer(&p); return p.result;
}
static UINT32 next(struct ios_stream *s) {
    UINT32 n = 77; struct get_next_packet_size_params p = { .stream = (uintptr_t)s, .frames = &n }; ios_get_next_packet_size(&p); return n;
}
static void devices(void) {
    char buf[256]; int i;
    struct get_endpoint_ids_params p = { .flow = eCapture, .endpoints = (void *)buf, .size = sizeof buf };
    ios_get_endpoint_ids(&p);
    if (!p.num) { puts("none"); return; }
    for (i = 0; ((WCHAR *)(buf + p.endpoints[0].name))[i]; i++) putchar(((WCHAR *)(buf + p.endpoints[0].name))[i]);
    printf("|%s\n", buf + p.endpoints[0].device);
}
static void samples(void) {
    int16_t in[480]; int next_in = 0, want = 0; BYTE *d; UINT32 n; UINT fl; UINT64 pos; int i, k;
    struct ios_stream *s = make(48000, 2, 16, 0);
    CHECK(((AudioQueueRef)s->mic)->f.mChannelsPerFrame == 1 && ((AudioQueueRef)s->mic)->f.mBytesPerFrame == 2 && ((AudioQueueRef)s->mic)->f.mFormatFlags == 12);
    CHECK(next(s) == 0 && get(s, &d, &n, &fl, &pos) == IOS_AUDCLNT_S_BUFFER_EMPTY && !d && !n);
    for (k = 0; k < 100; k++) {   /* several times round the ring, in pieces that are not packets */
        for (i = 0; i < 441; i++) in[i] = next_in++ % 30000;
        feed(s, in, 441 * 2);
        while (next(s)) {
            CHECK(next(s) == 480 && get(s, &d, &n, &fl, &pos) == S_OK && n == 480 && !fl);
            CHECK(get(s, &d, &n, &fl, &pos) == (HRESULT)0x88890007);   /* already handed out */
            CHECK(put(s, 1) == (HRESULT)0x88890009);
            CHECK(put(s, 0) == S_OK && get(s, &d, &n, &fl, &pos) == S_OK && pos == (UINT64)want);   /* 0: the same packet again */
            for (i = 0; i < 480; i++, want++) CHECK(((int16_t *)d)[2 * i] == want % 30000 && ((int16_t *)d)[2 * i + 1] == want % 30000);
            CHECK(put(s, 480) == S_OK && put(s, 480) == (HRESULT)0x88890007);
        }
    }
    CHECK(want == 100 * 441 / 480 * 480);
}
static void formats(void) {
    BYTE *d; UINT32 n, i; UINT fl; float f[160]; BYTE b[110];
    struct ios_stream *s = make(16000, 1, 32, 1);
    for (i = 0; i < 160; i++) f[i] = i / 200.0f;
    CHECK(((AudioQueueRef)s->mic)->f.mFormatFlags == 9 && ((AudioQueueRef)s->mic)->f.mSampleRate == 16000);
    feed(s, f, sizeof f); CHECK(get(s, &d, &n, &fl, NULL) == S_OK && n == 160 && !memcmp(d, f, sizeof f));
    s = make(11025, 1, 8, 0); memset(b, 200, sizeof b);
    CHECK(((AudioQueueRef)s->mic)->f.mFormatFlags == 8);
    feed(s, b, 110); CHECK(get(s, &d, &n, &fl, NULL) == S_OK && n == 110 && d[0] == 200 && put(s, n) == S_OK);
    g_bg_mute = 1; feed(s, b, 110); CHECK(get(s, &d, &n, &fl, NULL) == S_OK && d[0] == 0x80 && d[109] == 0x80);
}
static void behind(void) {
    int16_t in[480], v = 0; BYTE *d; UINT32 n; UINT fl; UINT64 pos; int i, k;
    struct ios_stream *s = make(48000, 1, 16, 0);
    for (k = 0; k < 25; k++) { for (i = 0; i < 480; i++) in[i] = v++; feed(s, in, sizeof in); }   /* 250 ms into 100 */
    CHECK(get(s, &d, &n, &fl, &pos) == S_OK && fl == 1 && pos == 15 * 480 && ((int16_t *)d)[0] == 15 * 480);
    CHECK(put(s, n) == S_OK && get(s, &d, &n, &fl, &pos) == S_OK && fl == 0 && ((int16_t *)d)[0] == 16 * 480);
}
static void lifetime(void) {
    int16_t in[480] = {0}; int i;
    struct ios_stream *s = make(48000, 2, 16, 0);
    ios_mic_open(s); CHECK(open_queues == 1);
    for (i = 0; i < 1000; i++) { T += 5000000; if (i % 2) feed(s, in, sizeof in); ios_mic_watch(s); }
    CHECK(opened == 1);   /* 5 s of sound: left alone */
    start_error = -1;     /* a call */
    for (i = 0; i < 1000; i++) { T += 5000000; ios_mic_watch(s); }
    CHECK(!s->mic && open_queues == 0);
    start_error = 0;      /* it ended */
    for (i = 0; i < 500; i++) { T += 5000000; ios_mic_watch(s); }
    CHECK(s->mic && opened == 2 && open_queues == 1);
    s->started = 0; ios_mic_close(s); CHECK(open_queues == 0);
    for (i = 0; i < 1000; i++) { T += 5000000; ios_mic_watch(s); }
    ios_mic_open(s); CHECK(open_queues == 0 && opened == 2);   /* stopped: stays closed */
    s->started = 1; s->capture = 1; ios_mic_open(s); CHECK(open_queues == 0);   /* the silent device never opens it */
}
int main(int c, char **v) {
    switch (v[1][0]) { case 'd': devices(); return 0; case 's': samples(); break; case 'f': formats(); break;
                       case 'b': behind(); break; case 'l': lifetime(); break; }
    puts("ok"); return 0;
}
"""
with tempfile.TemporaryDirectory() as d:
    Path(d, "t.c").write_text(code, encoding="utf-8")
    cc = os.environ.get("CC") or shutil.which("cc") or "cc"
    subprocess.run([cc, "-std=gnu11", "-Wall", "-Wno-unused", "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                    "-o", d + "/t", d + "/t.c", "-lpthread"], check=True)

    def run(what, **switches):
        env = {k: x for k, x in os.environ.items() if not k.startswith("MADEIRA_")}
        r = subprocess.run([d + "/t", what], env=dict(env, ASAN_OPTIONS="detect_leaks=0", **switches), capture_output=True, text=True, timeout=30)
        return r.stdout.strip() + ("" if not r.returncode else "\n" + r.stderr[-1500:])

    def same(what, got, want):
        ok(what + ("" if got == want else f" (got {got})"), got == want)

    same("unset or 0: no recording device, as before", [run("d"), run("d", MADEIRA_MICROPHONE="0")], ["none"] * 2)
    same("1: the microphone is offered, also over the silent one",
         [run("d", MADEIRA_MICROPHONE="1"), run("d", MADEIRA_MICROPHONE="1", MADEIRA_AUDIO_CAPTURE="1")], ["iOS Input|ios-mic"] * 2)
    same("the silent device is unchanged", run("d", MADEIRA_AUDIO_CAPTURE="1"), "iOS Null Input|ios-null-input")
    same("every sample arrives once, in order, on every channel; the packet rules are Windows' own", run("samples"), "ok")
    same("float and 8-bit programs get their format; muted in the background it records silence", run("formats"), "ok")
    same("a program that falls behind loses the oldest sound and is told so", run("behind"), "ok")
    same("open only while a stream records; opened again after a call", run("lifetime"), "ok")

for head, call in (("static NTSTATUS ios_stop(void *args)", "ios_mic_close(s);"), ("static NTSTATUS ios_release_stream(void *args)", "ios_mic_close(s);"),
                   ("static void ios_end_streams(void *peb", "ios_mic_close(s);"), ("static NTSTATUS ios_start(void *args)", "ios_mic_open(s);")):
    ok(re.search(r"ios_\w+", head)[0] + " calls " + call, call in func(head))
rel = func("static NTSTATUS ios_release_stream(void *args)")
ok("a released stream's microphone closes before its ring is freed", rel.index("ios_mic_close(s);") < rel.index("free(s->ring);"))
ok("recording the game's own sound (loopback) is still refused, never answered with the microphone",
   "ios_mic" not in func("static NTSTATUS ios_get_loopback_capture_device(void *args)"))

bridge = (root / "app/Madeira/WineProcessBridge.m").read_text(encoding="utf-8")
info = plistlib.loads((root / "app/Madeira/Info.plist").read_bytes())
ok("Info.plist says why (iOS ends an app that asks without it)", bool(info.get("NSMicrophoneUsageDescription")))
ask = bridge.index("if (!madeira_mic_ask() || !madeira_mic_category(mixes))")
ok("the permission is asked for after the game's own lines are exported",
   bridge.index('const char *gameCfg = getenv("MADEIRA_CFG_GAME");') < ask)
ok("one game's switch does not reach the next", bridge.index('unsetenv("MADEIRA_MICROPHONE");') < ask)
ok("without permission the switch is off", 'if (!ok) setenv("MADEIRA_MICROPHONE", "0", 1);' in bridge)
ok("game sound stays on the loudspeaker and rumble keeps working",
   "AVAudioSessionCategoryOptionDefaultToSpeaker" in bridge and "setAllowHapticsAndSystemSoundsDuringRecording:YES" in bridge)
ok("leaving and coming back keep the recording session",
   (root / "app/Madeira/BackgroundRun.swift").read_text(encoding="utf-8").count("madeira_mic_category(") == 2)
ok("the catalog lists it, off by default",
   re.search(r'key: "env\.MADEIRA_MICROPHONE", [^\n]*kind: \.bool, defaultValue: "0"',
             (root / "app/Madeira/ConfigCatalog.generated.swift").read_text(encoding="utf-8")) is not None)
lib = (root / "app/Madeira/Library.swift").read_text(encoding="utf-8")
ok("the switch is in the game page's Controls and in both Session menus",
   lib.count("MicrophoneSection(entry: entry") == 2 and lib.count("\n        microphoneSection\n") == 2)
ok("turning it off writes 0, which wins over madeira.cfg's line", 'metalAPILine(Self.key, value ? "1" : "0"' in lib)
sys.exit(1 if bad else 0)
