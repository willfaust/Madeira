#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""env.MADEIRA_DMUSIC_WAVE_REWIND: a DirectMusic sound starts at its beginning each time it is played."""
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

s = read('wine/dlls/dmime/performance.c')
i = s.rindex('    case DMUS_PMSGT_WAVE:', 0, s.index('IDirectSoundBuffer_Play(')); case = s[i:s.index('    case DMUS_PMSGT_INTERNAL_SEGMENT_TICK:', i)]
code = r"""
#include <stdio.h>
#include <stdlib.h>
typedef int HRESULT; typedef unsigned DWORD; typedef struct { unsigned nSamplesPerSec, nBlockAlign; } WAVEFORMATEX;
typedef struct { void *punkUser; } DMUS_PMSG; typedef struct { void *punkUser; long long rtStartOffset; } DMUS_WAVE_PMSG;
typedef struct { DWORD pos; int playing; } IDirectSoundBuffer;
#define FAILED(x) ((x) < 0)
#define WARN(...) ((void)0)
#define DMUS_PMSGT_WAVE 1
static DWORD GetEnvironmentVariableA( const char *n, char *v, DWORD c ) { const char *e = getenv( n ); return e ? snprintf( v, c, "%s", e ) : 0; }
static HRESULT IDirectSoundBuffer_GetFormat( IDirectSoundBuffer *b, WAVEFORMATEX *f, DWORD n, void *w ) { f->nSamplesPerSec = 44100; f->nBlockAlign = 4; return 0; }
static HRESULT IDirectSoundBuffer_Stop( IDirectSoundBuffer *b ) { b->playing = 0; return 0; }
static HRESULT IDirectSoundBuffer_SetCurrentPosition( IDirectSoundBuffer *b, DWORD p ) { b->pos = p; return 0; }
static DWORD heard; static HRESULT IDirectSoundBuffer_Play( IDirectSoundBuffer *b, DWORD r, DWORD p, DWORD f ) { heard = b->pos; b->playing = 1; b->pos = 176400; return 0; }
""" + (func(s, 'static void performance_rewind_wave(DMUS_WAVE_PMSG *wave)\n{') if 'performance_rewind_wave(DMUS' in s else '') + r"""
static void play( DMUS_PMSG *msg ) { HRESULT hr; switch (1) {
""" + case + r"""
    } }
int main(void)
{
    IDirectSoundBuffer b = {0}; DMUS_WAVE_PMSG m = { &b, 0 };
    play( (void *)&m ); printf( "%u ", heard ); play( (void *)&m ); printf( "%u ", heard );
    m.rtStartOffset = 5000000; play( (void *)&m ); printf( "%u\n", heard ); return 0;
}
"""
run(code, ((None, '', '0 0 88200', 'unset: each play starts at the beginning, or half a second in when the music asks for that'),
           ('0', '', '0 176400 176400', '0: a second play starts where the first stopped, as before')), 'MADEIRA_DMUSIC_WAVE_REWIND')
sys.exit(bool(bad))
