/* Sound under Wine: plays two seconds of a tone with waveOut and says how long
 * that took, by the program's clock and by the device's position.
 *   tone.exe [seconds] */
#include <windows.h>
#include <mmsystem.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    int seconds = argc > 1 ? atoi(argv[1]) : 2, frames = 48000 * seconds;
    WAVEFORMATEX f = { WAVE_FORMAT_PCM, 2, 48000, 48000 * 4, 4, 16, 0 };
    HWAVEOUT out;
    HANDLE done = CreateEventA(NULL, FALSE, FALSE, NULL);
    printf("devices %u\n", waveOutGetNumDevs());
    MMRESULT r = waveOutOpen(&out, WAVE_MAPPER, &f, (DWORD_PTR)done, 0, CALLBACK_EVENT);
    if (r) { printf("FAIL waveOutOpen %u\n", r); return 1; }
    WaitForSingleObject(done, 1000);
    short *buf = malloc(frames * 4);
    for (int i = 0; i < frames; i++) buf[2 * i] = buf[2 * i + 1] = (short)(6000 * sin(i * 440 * 6.283185307 / 48000));
    WAVEHDR h = { (LPSTR)buf, frames * 4 };
    waveOutPrepareHeader(out, &h, sizeof h);
    DWORD t0 = GetTickCount();
    waveOutWrite(out, &h, sizeof h);
    while (!(h.dwFlags & WHDR_DONE) && GetTickCount() - t0 < 1000u * seconds + 5000) WaitForSingleObject(done, 100);
    DWORD took = GetTickCount() - t0;
    MMTIME at = { TIME_SAMPLES };
    waveOutGetPosition(out, &at, sizeof at);
    int ok = (h.dwFlags & WHDR_DONE) && took > 1000u * seconds - 300 && took < 1000u * seconds + 700 && at.u.sample >= (DWORD)frames - 4800;
    printf("%s %d s of sound in %lu ms, %lu samples of %d played\n", ok ? "ok  " : "FAIL", seconds, took, at.u.sample, frames);
    waveOutReset(out);
    waveOutClose(out);
    return !ok;
}
