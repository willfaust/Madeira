#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""xact-ended-wave: FAudio's real FACTCue_GetProperties (wine/libs/faudio/src/FACT.c) with its real headers, on a cue whose
sound still plays while one track's wave has ended. That divided by a sample rate of 0 and stopped Resident Evil 4 (2005).
Windows' locks and the sound bank lookup are stand-ins. Run from anywhere."""
import os, pathlib, shutil, subprocess, sys, tempfile

root = pathlib.Path(__file__).resolve().parents[2]
faudio = root / 'wine/libs/faudio'
source = (faudio / 'src/FACT.c').read_text()
failures = 0


def check(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    failures += 0 if condition else 1


def cut(start):
    a = source.index(start)
    return source[a:source.index('\n}\n', a) + 3]


parts = [cut('uint32_t FACTWaveBank_GetWaveProperties('), cut('uint32_t FACTWave_GetProperties(')]
helper = 'static bool FACT_INTERNAL_GetTrackWaveProperties('
if helper in source:
    parts.append(cut(helper))
parts.append(cut('uint32_t FACTCue_GetProperties('))

WINDOWS = '''#pragma once
typedef void *HANDLE; typedef unsigned long DWORD; typedef struct { int x; } CRITICAL_SECTION; typedef struct { int x; } GUID;
'''
HEAD = '''#include "FAudioFX.h"
#include "FACT_internal.h"
#include <signal.h>
#include <unistd.h>
void FAudio_PlatformLockMutex(FAudioMutex mutex) {}
void FAudio_PlatformUnlockMutex(FAudioMutex mutex) {}
void FAudio_Log(char const *msg) {}
uint32_t FACTSoundBank_GetCueProperties(FACTSoundBank *b, uint16_t i, FACTCueProperties *p) { return 0; }
'''
MAIN = r'''
static void *FAUDIOCALL get(size_t n) { return malloc(n); }
static void divided(int s) { static const char m[] = "divided by zero\n"; if (write(1, m, sizeof m - 1)) {} _exit(3); }
static void dirty(void) { volatile char a[4096]; memset((void*) a, 0, sizeof a); }   /* what waveProps finds on the stack */

int main(int argc, char **argv)
{
	const char *mode = argv[1];
	FACTWaveBankEntry entries[2] = {0};
	/* 44100 Hz mono 16 bit, 2 s; 22050 Hz stereo 16 bit, 1 s */
	entries[0].Format.nChannels = 1; entries[0].Format.nSamplesPerSec = 44100; entries[0].Format.wBitsPerSample = 1;
	entries[0].PlayRegion.dwLength = 44100 * 2 * 2;
	entries[1].Format.nChannels = 2; entries[1].Format.nSamplesPerSec = 22050; entries[1].Format.wBitsPerSample = 1;
	entries[1].PlayRegion.dwLength = 22050 * 4;
	FACTAudioEngine engine = {0}; FACTWaveBank bank = {0}; FACTSoundBank sounds = {0};
	char *names[1] = {(char*) "voices"};
	LinkedList list = {0};
	bank.parentEngine = &engine; bank.name = (char*) "voices"; bank.entries = entries; bank.entryCount = 2;
	list.entry = &bank; engine.wbList = strcmp(mode, "bank-gone") ? &list : NULL; engine.pMalloc = get;
	sounds.parentEngine = &engine; sounds.wavebankNames = names;

	uint16_t indices[2] = {0, 1}; uint8_t banks[2] = {0, 0};
	FACTEvent evt[2] = {0}; FACTEventInstance inst[2] = {0};
	evt[0].wave.simple.wave_index = 0;
	evt[1].wave.isComplex = true; evt[1].wave.loopCount = 1;
	evt[1].wave.complex.wave_count = 2; evt[1].wave.complex.wave_indices = indices; evt[1].wave.complex.wavebanks = banks;
	inst[1].valuei = 1;
	FACTWave wave = {0}; wave.parentBank = &bank; wave.index = 0;
	FACTWave second = wave; second.index = 1;
	FACTTrackInstance tracks[2] = {0};
	for (int i = 0; i < 2; i++) { tracks[i].waveEvt = &evt[i]; tracks[i].waveEvtInst = &inst[i]; }
	if (!strcmp(mode, "playing")) { tracks[0].activeWave.wave = &wave; tracks[1].activeWave.wave = &second; }
	if (!strcmp(mode, "one-ended")) tracks[0].activeWave.wave = &wave;
	if (!strcmp(mode, "no-wave")) { tracks[0].waveEvt = NULL; tracks[0].waveEvtInst = NULL; }

	FACTSound sound = {0}; sound.trackCount = 2;
	FACTSoundInstance playing = {0}; playing.sound = &sound; playing.tracks = tracks;
	FACTCueData data = {0}; data.flags = CUE_FLAG_SINGLE_SOUND;
	FACTCue cue = {0}; cue.parentBank = &sounds; cue.data = &data; cue.playingSound = &playing;
	FACTCueInstanceProperties *p = NULL;
	signal(SIGFPE, divided);
	dirty();
	FACTCue_GetProperties(&cue, &p);
	for (int i = 0; i < 2; i++)
	{
		FACTTrackProperties *t = &p->activeVariationProperties.soundProperties.arrTrackProperties[i];
		printf("%u ms %u ch; ", (unsigned) t->duration, (unsigned) t->numChannels);
	}
	return 0;
}
'''
compiler = os.environ.get('CC') or shutil.which('clang') or shutil.which('gcc')
if not compiler:
    sys.exit('no C compiler')
with tempfile.TemporaryDirectory() as t:
    pathlib.Path(t, 'windows.h').write_text(WINDOWS)
    c, exe = pathlib.Path(t, 'cue.c'), pathlib.Path(t, 'cue')
    c.write_text(HEAD + '\n'.join(parts) + MAIN)
    built = subprocess.run([compiler, '-std=gnu11', '-O0', '-w', '-DNDEBUG', '-DFAUDIO_WIN32_PLATFORM', '-I', t, '-I', str(faudio / 'include'),
                            '-I', str(faudio / 'src'), str(c), '-lm', '-o', str(exe)], capture_output=True, text=True)
    if built.returncode:
        sys.exit('does not compile:\n' + built.stderr[-3000:])

    def run(mode, switch=None):
        e = {k: v for k, v in os.environ.items() if k != 'MADEIRA_XACT_ENDED_WAVE'}
        if switch:
            e['MADEIRA_XACT_ENDED_WAVE'] = switch
        return subprocess.run([str(exe), mode], env=e, capture_output=True, text=True).stdout.strip()

    both = '2000 ms 1 ch; 2000 ms 2 ch;'   # the second one is 1 s, played twice
    for mode, want, label in (('playing', both, 'both waves play: length and channels as before'),
                              ('one-ended', both, 'one wave has ended: the same answer, no crash'),
                              ('all-ended', both, 'both waves have ended: the same answer, no crash'),
                              ('bank-gone', '0 ms 0 ch; 0 ms 0 ch;', 'the wave bank is gone: zeros, no crash'),
                              ('no-wave', '0 ms 0 ch; 2000 ms 2 ch;', 'a track that plays no wave: zeros, no crash')):
        got = run(mode)
        check(got == want, f'{label} ({got})')
    check(run('playing', '0') == both, 'switch 0, both waves play: as before')
    check('divided by zero' in run('all-ended', '0'), 'switch 0, ended waves: divides by zero as before')
sys.exit(1 if failures else 0)
