#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_AUDIO_VOLUME: the volume and mute a game sets are heard."""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile
root = Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text(errors='surrogateescape').replace('\r\n', '\n')
def func(s, head):
    """the function that starts with head, up to its closing brace in the first column"""
    assert s.count(head) == 1, (head, s.count(head))
    a = s.index(head); return s[a:s.index('\n}', a) + 2] + '\n'
def between(s, a, b):
    i = s.index(a); return s[i:s.index(b, i)]
bad = 0
def ok(c, what):
    global bad
    bad += not c; print(('PASS: ' if c else 'FAIL: ') + what)
def run(code, cases, name=None, defs=()):
    """cases: (value of the switch or None, argument, wanted output, what it shows)"""
    with tempfile.TemporaryDirectory() as t:
        Path(t, 't.c').write_text(code, errors='surrogateescape')
        if subprocess.run([os.environ.get('CC') or shutil.which('cc') or 'cc', '-w', '-D_GNU_SOURCE', '-pthread', *defs, '-o', f'{t}/t', f'{t}/t.c', '-lm']).returncode:
            return ok(False, 'the code cut from the source compiles')
        for value, arg, want, what in cases:
            env = {k: v for k, v in os.environ.items() if k != name}
            if value is not None: env[name] = value
            try:
                r = subprocess.run([f'{t}/t', arg], env=env, capture_output=True, text=True, timeout=60, cwd=t)
                got = r.stdout.strip() if r.returncode == 0 else f'exit {r.returncode} {r.stdout.strip()}'
            except subprocess.TimeoutExpired: got = 'no end in 60 s'
            ok(got == want, what if got == want else f'{what} (got {got})')

s = read('build/ntdll-unix/audio_null_ios.c')
def opt(head): return func(s, head) if head in s else ''
PRE = r"""
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
typedef unsigned char BYTE; typedef uint32_t UINT32, UInt32; typedef void *HANDLE; typedef int NTSTATUS, HRESULT; typedef uint64_t stream_handle;
#define STATUS_SUCCESS 0
#define S_OK 0
#define AUDCLNT_E_NOT_INITIALIZED ((HRESULT)0x88890001)
#define IOS_AUDIO_SAMPLE_RATE 48000
#define LOG_FN_CALL(a, b)
static int g_pp_audio_nan_on; static _Atomic int g_mix_rate_on = 1; static struct { void *au; } g_dev = { (void *)1 };
static int ios_audio_clock_guard_on(void) { return 0; }
static uint64_t ios_frames_ahead( uint64_t w, uint64_t p ) { return w > p ? w - p : 0; }
static uint64_t ios_padding_frames( uint64_t w, uint64_t p, uint32_t c ) { return 0; }
static uint64_t ios_clock_hold( uint64_t c, uint64_t p, uint32_t *b ) { return c; }
struct ios_stream; static uint64_t elapsed_frames( const struct ios_stream *s ) { return 0; }
static uint64_t awake = 7200, slept = 28800;   /* seconds since the start of the phone */
static uint64_t mach_absolute_time(void) { return awake * 1000000000; }
static uint64_t mach_continuous_time(void) { return (awake + slept) * 1000000000; }
static uint64_t mach_to_ns( uint64_t t ) { return t; }
struct stream_handle_params { uint64_t stream; HRESULT result; };
struct get_current_padding_params { uint64_t stream; HRESULT result; UINT32 *padding; };
struct get_position_params { uint64_t stream; int device; HRESULT result; uint64_t *pos, *qpctime; };
struct set_volumes_params { uint64_t stream; float master_volume; const float *volumes, *session_volumes; };
""" + s[s.index('struct ios_stream {'):s.index('\n};\n', s.index('struct ios_stream {')) + 4] + r"""
static struct ios_stream *stream_from_handle( uint64_t h ) { return (struct ios_stream *)h; }
""" + func(s, 'static int ios_stream_is_live(')
MAIN = r"""
static struct ios_stream s; static float out[960];
static void setup( int bits, int ch )
{
    static BYTE ring[48000 * 8]; int i;
    memset( &s, 0, sizeof(s) ); memset( ring, 0, sizeof(ring) );
    s.sample_rate = 48000; s.channels = ch; s.frame_bytes = bits / 8 * ch; s.buffer_frames = 4800; s.ring = ring;
    s.sample_bits = bits; s.mixable = 1; s.started = 1; s.write_pos = 4800;
    for (i = 0; i < 12; i++) s.mix_gain[i][0] = s.mix_gain[i][1] = 1;
}
static float peak(void)
{
    float m = 0; int i; memset( out, 0, sizeof(out) ); ios_mix_stream( &s, out, 480, 2, 48000 );
    for (i = 0; i < 960; i++) { float a = out[i] < 0 ? -out[i] : out[i]; if (a > m) m = a; }
    return m;
}
"""
MIX = func(s, 'static inline float ios_ring_sample(') + func(s, 'static void ios_mix_stream(')

code = PRE + MIX + func(s, 'static NTSTATUS ios_set_volumes(void *args) {') + MAIN + r"""
static void vol( float master, float l, float r )
{
    float ch[2] = { l, r }, one[2] = { 1, 1 }; struct set_volumes_params v = { (uint64_t)&s, master, ch, one };
    ios_set_volumes( &v ); printf( "%.2f ", peak() ); s.play_pos = 0;
}
int main(void)
{
    int i; setup( 16, 2 );
    for (i = 0; i < 9600; i++) ((int16_t *)s.ring)[i] = i & 1 ? 0 : 16384;   /* left only */
    s.mix_gain[0][1] = s.mix_gain[1][0] = 0;
""" + ('    memcpy( s.full_gain, s.mix_gain, sizeof(s.full_gain) );\n' if 'full_gain' in s else '') + r"""
    vol( 1, 1, 1 ); vol( 0.5, 1, 1 ); vol( 0, 1, 1 ); vol( 1, 0.25, 1 ); vol( 1, 1, 0 ); puts( "" ); return 0;
}
"""
run(code, ((None, '', '0.50 0.25 0.00 0.12 0.50', 'unset: half volume, mute and the volume of one channel are heard, and full volume comes back'),
           ('0', '', '0.50 0.50 0.50 0.50 0.50', '0: nothing changes, as before')), 'MADEIRA_AUDIO_VOLUME')
create = func(s, 'static NTSTATUS ios_create_stream(void *args)')
ok('memcpy(s->full_gain, s->mix_gain' in create and create.index('memcpy(s->full_gain') < create.index('ios_dev_attach('), 'the full gain is kept before the sound starts')
sys.exit(bool(bad))
