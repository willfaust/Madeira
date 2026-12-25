#!/usr/bin/env python3
"""What programs write to their sound device, on its way to the app's output.

Compiles engine/host/audio/host_audio.m's conversion (sample, madeira_audio_write)
and the output's side of its ring (play) with a ring of its own: each format
OSS names, one to eight channels into two, more than is due, a stream that runs
dry and one that is muted in the background. No device, sound or AVFoundation.
"""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'engine/host/audio/host_audio.m').read_text()


def cut(start, end='\n}\n'):
    i = source.index(start)
    return source[i:source.index(end, i) + len(end)]


code = r'''
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
typedef int32_t OSStatus; typedef uint32_t AVAudioFrameCount;
typedef struct { uint32_t mNumberChannels, mDataByteSize; void *mData; } AudioBuffer;
typedef struct { uint32_t mNumberBuffers; AudioBuffer mBuffers[2]; } AudioBufferList;
enum { noErr };
''' + cut('enum { AFMT_U8', ';') + '\n' + cut('#define RING', '\n') + cut('typedef struct {\n    float buf', '} Ring;') + r'''
static _Atomic int muted; static _Atomic uint64_t rendered;
static Ring ring; static int closed, opened_rate;
static void init_once(void) { }
#define close_stream(key) (closed++)
struct stream { Ring *ring; };
static struct stream stream_for(int id, int rate) { opened_rate = rate; return (struct stream){ &ring }; }
''' + cut('static OSStatus play(') + cut('static float sample(') + cut('void madeira_audio_write(').replace('@(id)', 'id') + r'''
static float out[2][RING];
static void take(uint32_t n) {
    AudioBufferList l = { 2, { { 1, 0, out[0] }, { 1, 0, out[1] } } };
    memset(out, 0x7f, sizeof out);
    assert(!play(&ring, n, &l));
}
static void fresh(void) { memset(&ring, 0, sizeof ring); }
static int near(float a, float b) { return fabsf(a - b) < 1e-4f; }
int main(void) {
    // formats, mono: both ears get it
    uint8_t u8[] = { 0, 128, 255 }; int16_t s16[] = { -32768, 0, 16384 }; int32_t s24[] = { 0x800000, 0, 0x400000 }, s32[] = { INT32_MIN, 0, 1 << 30 }; float f32[] = { -1, NAN, .5f };
    struct { int fmt; const void *p; int width; float last; } f[] = { { AFMT_U8, u8, 1, 127 / 128.0f }, { AFMT_S16_LE, s16, 2, .5f }, { AFMT_S24_LE, s24, 4, .5f }, { AFMT_S32_LE, s32, 4, .5f }, { AFMT_FLOAT, f32, 4, .5f } };
    for (int i = 0; i < 5; i++) {
        fresh();
        madeira_audio_write(1, f[i].fmt, 1, 44100, f[i].p, (uint32_t)(3 * f[i].width));
        assert(ring.in == 3 && opened_rate == 44100);
        assert(near(ring.buf[0][0], -1) && near(ring.buf[0][1], -1) && near(ring.buf[1][0], 0) && near(ring.buf[2][0], f[i].last) && near(ring.buf[2][1], f[i].last));
    }
    puts("PASS: 8, 16, 24 and 32 bits and float; not a number is silence");
    // channels: each in its place, nothing louder than it was with all at once
    for (int ch = 2; ch <= 8; ch++) for (int k = 0; k < ch; k++) {
        float s[8] = {0}; s[k] = 1;
        fresh();
        madeira_audio_write(1, AFMT_FLOAT, ch, 48000, (uint8_t *)s, (uint32_t)(4 * ch));
        float l = ring.buf[0][0], r = ring.buf[0][1];
        if (k == 0) assert(l > .5f && !r);
        else if (k == 1) assert(r > .5f && !l);
        else if (ch >= 6 && k == 2) assert(l > .3f && near(l, r));          // centre
        else if (ch >= 6 && k == 3) assert(!l && !r);                       // the subwoofer
        else if (ch == 4 || (ch >= 6 && k + (ch & 1) < ch)) assert(k & 1 ? r > .3f && !l : l > .3f && !r);  // rear and side, by pairs
    }
    puts("PASS: up to eight channels into two");
    // refused, and closed
    fresh();
    float two[2] = { 1, 1 };
    madeira_audio_write(1, AFMT_FLOAT, 9, 48000, (uint8_t *)two, 8); madeira_audio_write(1, AFMT_FLOAT, 0, 48000, (uint8_t *)two, 8); madeira_audio_write(1, AFMT_FLOAT, 2, 100, (uint8_t *)two, 8);
    assert(!ring.in);
    madeira_audio_write(1, 0, 0, 0, NULL, 0);
    assert(closed == 1);
    // the ring: it gathers a little before it plays, drops the oldest of too much, and silence is written when it's dry
    static float ramp[2 * RING][2];
    for (int i = 0; i < 2 * RING; i++) ramp[i][0] = ramp[i][1] = (float)i;
    madeira_audio_write(1, AFMT_FLOAT, 2, 48000, (uint8_t *)ramp, 256 * 8);
    take(256); assert(out[0][0] == 0 && ring.out == 0);
    madeira_audio_write(1, AFMT_FLOAT, 2, 48000, (uint8_t *)ramp[256], 256 * 8);
    take(256); assert(out[0][0] == 0 && out[1][255] == 255 && ring.out == 256);
    take(300); assert(out[0][255] == 511 && out[0][256] == 0 && out[1][299] == 0 && ring.out == 512);
    madeira_audio_write(1, AFMT_FLOAT, 2, 48000, (uint8_t *)ramp, sizeof ramp);
    assert(ring.in - ring.out == RING && ring.buf[ring.in - 1 & (RING - 1)][0] == 2 * RING - 1);
    muted = 1; take(256); assert(out[0][100] == 0 && ring.out == 768); // (the program goes on in time)
    puts("PASS: gathers, drops the oldest, runs dry and mutes without losing time");
    return 0;
}
'''
with tempfile.TemporaryDirectory(prefix='madeira-audio-') as tmp:
    tmp = Path(tmp)
    (tmp / 'audio.c').write_text(code)
    subprocess.run(['cc', '-O1', '-g', '-fwrapv', '-fsanitize=address,undefined', '-fno-sanitize=shift', '-fno-sanitize-recover=undefined', '-Wno-parentheses', '-Wno-bitwise-op-parentheses', str(tmp / 'audio.c'), '-o', str(tmp / 'audio')], check=True)
    subprocess.run([str(tmp / 'audio')], check=True)
