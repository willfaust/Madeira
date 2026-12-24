// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 thebcd69 (BCD)
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
//
// Taken from https://github.com/thebcd69/bcd-games (build/ntdll-unix/bcd_midi_ios.c) and modified for Madeira on
// 2026-12-23: the winmm message protocol in both widths is from there. Changed: the sound is made by TinySoundFont
// (tsf.h, MIT, Bernhard Schelling) and mixed into Madeira's own endpoint instead of a second audio engine; handles
// belong to the Windows program that opened them; long data and running status go by handle; left/right volume.
//
// One output device exists, id 0, "Madeira GM Synthesizer". The path:
//   game -> winmm -> mmdevapi -> audio_null_ios.c -> madeira_midi_out_message -> event queue
//   endpoint callback -> madeira_midi_render -> queue -> TinySoundFont -> the mix
// The synthesizer belongs to the render thread while it is published in g_live: every other thread only queues
// events. It is loaded at the first open and freed with the last handle, so a game without MIDI pays nothing.
//
// Sharing the endpoint is what makes pause, the volume setting, background mute and halt, and the restart after a
// call work for MIDI without any code here. It also keeps Madeira at one RemoteIO unit (audio_null_ios.c, ml1026).

#include "midi_out_ios.h"

#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dirent.h>
#include <strings.h>
#include <sys/stat.h>
#include <time.h>
#ifdef __APPLE__
#include <CoreFoundation/CoreFoundation.h>
#endif

#define TSF_IMPLEMENTATION
#define TSF_STATIC
#define TSF_NO_STDIO   /* its file reader is called through a cast function pointer: bank_load below instead */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#include "tsf.h"
#pragma clang diagnostic pop

/* mmsystem.h, mmddk.h */
enum { DRVM_INIT = 100, DRVM_EXIT, DRVM_DISABLE, DRVM_ENABLE };
enum { MODM_GETNUMDEVS = 1, MODM_GETDEVCAPS, MODM_OPEN, MODM_CLOSE, MODM_PREPARE, MODM_UNPREPARE, MODM_DATA,
       MODM_LONGDATA, MODM_RESET, MODM_GETVOLUME, MODM_SETVOLUME };
enum { MIDM_GETNUMDEVS = 53, AUXDM_GETNUMDEVS = 3 };
enum { MMSYSERR_NOERROR = 0, MMSYSERR_ERROR = 1, MMSYSERR_BADDEVICEID = 2, MMSYSERR_ALLOCATED = 4,
       MMSYSERR_INVALHANDLE = 5, MMSYSERR_NOTSUPPORTED = 8, MMSYSERR_INVALPARAM = 11,
       MIDIERR_UNPREPARED = 64, MIDIERR_STILLPLAYING = 65 };
enum { MM_MOM_OPEN = 0x3C7, MM_MOM_CLOSE = 0x3C8, MM_MOM_DONE = 0x3C9 };
enum { MHDR_DONE = 1, MHDR_PREPARED = 2, MHDR_INQUEUE = 4 };
#define CALLBACK_TYPEMASK 0x00070000u

/* MIDIOUTCAPSW: 84 bytes in both widths */
struct out_caps {
    uint16_t mid, pid;
    uint32_t version;
    uint16_t name[32];
    uint16_t technology, voices, notes, channel_mask;
    uint32_t support;
};
_Static_assert(sizeof(struct out_caps) == 84, "MIDIOUTCAPSW");

/* dlls/mmdevapi/unixlib.h in both widths; aux_message_params is the same block without `notify` */
struct params64 { uint32_t dev_id, msg; uint64_t user, param_1, param_2, err, notify; };
struct params32 { uint32_t dev_id, msg, user, param_1, param_2, err, notify; };
struct notify64 { int32_t send; uint16_t dev_id, msg; uint64_t param_1, param_2, callback; uint32_t flags; uint64_t device, instance; };
struct notify32 { int32_t send; uint16_t dev_id, msg; uint32_t param_1, param_2, callback, flags, device, instance; };
_Static_assert(sizeof(struct notify64) == 56 && sizeof(struct notify32) == 32, "notify_context");

extern unsigned long ios_wow_base(void);   /* the 32-bit program's window; 0 in a 64-bit one */
extern void *ios_jit_current_peb(void);    /* virtual_ios.c: which Windows program is calling */

static void *guest_ptr(uint64_t p, int wide)
{
    if (!p) return NULL;
    return (void *)(uintptr_t)(wide ? p : ios_wow_base() + (uint32_t)p);
}

/* ------------------------------------------------------------------ the synthesizer */

#define VOICES      96
#define QUEUE_SIZE  4096u           /* events; a power of two */
#define EV_RESET    0xFFu           /* pseudo status: silence, controllers to their defaults, programs kept */
#define EV_GM_ON    0xFEu           /* pseudo status: the same, and every program back to piano */
/* A full arrangement stays under full scale (check-midi-out.py measures it); the endpoint clamps what does not. */
#define SYNTH_GAIN_DB -8.0f
#define MAX_BANK_BYTES (64ll * 1024 * 1024)   /* samples take twice the file's size in memory */

struct synth {
    tsf *sf;
    _Atomic uint32_t head, tail;    /* written by the game threads (under g_lock) / by the render thread */
    _Atomic int overflow;
    uint32_t queue[QUEUE_SIZE];
};
static _Atomic(struct synth *) g_live;
static _Atomic uint32_t g_volume = 0xFFFFFFFFu;   /* midiOutSetVolume: left in the low word, right in the high one */
static void *g_volume_owner;                      /* the program that set it: its end restores full volume */
static _Atomic uint32_t g_master = 127;           /* the master volume system exclusive message, 0..127 */

/* TinySoundFont's own "reset all controllers" also resets volume, pan and bank. MIDI's RP-015 keeps those. */
static void reset_controllers(tsf *sf, int ch)
{
    tsf_channel_set_sustain(sf, ch, 0);
    tsf_channel_set_pitchwheel(sf, ch, 8192);
    tsf_channel_midi_control(sf, ch, 11, 127);
    tsf_channel_midi_control(sf, ch, 43, 127);
    tsf_channel_midi_control(sf, ch, 101, 127);
    tsf_channel_midi_control(sf, ch, 100, 127);
}

static void channel_defaults(tsf *sf, int ch)
{
    tsf_channel_midi_control(sf, ch, 121, 0);
    reset_controllers(sf, ch);
    tsf_channel_midi_control(sf, ch, 7, 100);
    tsf_channel_set_presetnumber(sf, ch, 0, ch == 9);
}

static void synth_event(tsf *sf, uint32_t ev)
{
    uint8_t status = (uint8_t)ev, d1 = (ev >> 8) & 0x7F, d2 = (ev >> 16) & 0x7F;
    int ch = status & 0x0F;

    if (status >= 0xF0) {
        for (ch = 0; ch < 16; ch++) {
            tsf_channel_sounds_off_all(sf, ch);
            if (status == EV_GM_ON) channel_defaults(sf, ch);
            else reset_controllers(sf, ch);
        }
        return;
    }
    switch (status & 0xF0) {
    case 0x80: tsf_channel_note_off(sf, ch, d1); break;
    case 0x90: tsf_channel_note_on(sf, ch, d1, d2 / 127.0f); break;
    case 0xB0:
        if (d1 == 121) reset_controllers(sf, ch);
        else tsf_channel_midi_control(sf, ch, d1, d2);
        break;
    case 0xC0: tsf_channel_set_presetnumber(sf, ch, d1, ch == 9); break;
    case 0xE0: tsf_channel_set_pitchwheel(sf, ch, d1 | d2 << 7); break;
    }
}

/* Real-time thread: no lock, no allocation (voices and channels are made in synth_open), no log. */
void madeira_midi_render(float *out, uint32_t frames, uint32_t channels)
{
    struct synth *s = atomic_load_explicit(&g_live, memory_order_acquire);
    float block[2 * 256], left, right;
    uint32_t tail, head, volume, f, n;

    if (!s || !channels) return;
    head = atomic_load_explicit(&s->head, memory_order_acquire);
    tail = atomic_load_explicit(&s->tail, memory_order_relaxed);
    for (; tail != head; tail++) synth_event(s->sf, s->queue[tail % QUEUE_SIZE]);
    atomic_store_explicit(&s->tail, tail, memory_order_release);
    /* events were lost, a note-off may be one of them: no note hangs */
    if (atomic_exchange_explicit(&s->overflow, 0, memory_order_relaxed)) synth_event(s->sf, EV_RESET);

    volume = atomic_load_explicit(&g_volume, memory_order_relaxed);
    left = right = (float)atomic_load_explicit(&g_master, memory_order_relaxed) / 127.0f;
    left *= (float)(volume & 0xFFFF) / 65535.0f;
    right *= (float)(volume >> 16) / 65535.0f;
    for (; frames; frames -= n, out += (size_t)n * channels) {
        n = frames > 256 ? 256 : frames;
        tsf_render_float(s->sf, block, (int)n, 0);
        for (f = 0; f < n; f++) {
            float l = block[2 * f] * left, r = block[2 * f + 1] * right;
            if (channels == 1) out[f] += 0.5f * (l + r);
            else { out[(size_t)f * channels] += l; out[(size_t)f * channels + 1] += r; }
        }
    }
}

/* Under g_lock. */
static void synth_push(uint32_t ev)
{
    struct synth *s = atomic_load_explicit(&g_live, memory_order_relaxed);
    uint32_t head;
    if (!s) return;
    head = atomic_load_explicit(&s->head, memory_order_relaxed);
    if (head - atomic_load_explicit(&s->tail, memory_order_acquire) >= QUEUE_SIZE) {
        atomic_store_explicit(&s->overflow, 1, memory_order_relaxed);
        return;
    }
    s->queue[head % QUEUE_SIZE] = ev;
    atomic_store_explicit(&s->head, head + 1, memory_order_release);
}

/* ------------------------------------------------------------------ the sound bank */

static int usable_bank(const char *path, char *out, size_t size)
{
    struct stat st;
    char head[12];
    FILE *f;
    size_t n;
    if (strlen(path) >= size || stat(path, &st) || !S_ISREG(st.st_mode)) return 0;
    if (st.st_size < 1024 || st.st_size > MAX_BANK_BYTES || !(f = fopen(path, "rb"))) return 0;
    n = fread(head, 1, sizeof head, f);
    fclose(f);
    if (n != sizeof head || memcmp(head, "RIFF", 4) || memcmp(head + 8, "sfbk", 4)) return 0;
    strcpy(out, path);
    return 1;
}

/* The player's own bank first (env.MADEIRA_MIDI_SOUNDFONT, then Documents/SoundFonts), then the bundled one. */
static int find_bank(char *out, size_t size)
{
    const char *named = getenv("MADEIRA_MIDI_SOUNDFONT");   /* the .sf2 file MIDI music is played with: a name in Documents/SoundFonts, or a full path; unset: the first .sf2 there, else Madeira's own */
    const char *docs = getenv("MADEIRA_DOCS_DIR");
    char dir[1024], path[1024], best[256] = "";

    if (named && named[0] == '/' && usable_bank(named, out, size)) return 1;
    if (docs && docs[0]) {
        DIR *d;
        struct dirent *e;
        snprintf(dir, sizeof dir, "%s/SoundFonts", docs);
        if (named && named[0] && named[0] != '/'
            && snprintf(path, sizeof path, "%s/%s", dir, named) < (int)sizeof path && usable_bank(path, out, size)) return 1;
        if ((d = opendir(dir))) {
            while ((e = readdir(d))) {
                size_t n = strlen(e->d_name);
                if (n < 5 || n >= sizeof best || e->d_name[0] == '.' || strcasecmp(e->d_name + n - 4, ".sf2")) continue;
                if (best[0] && strcasecmp(e->d_name, best) >= 0) continue;
                if (snprintf(path, sizeof path, "%s/%s", dir, e->d_name) < (int)sizeof path && usable_bank(path, out, size))
                    strcpy(best, e->d_name);
            }
            closedir(d);
            if (best[0]) return snprintf(path, sizeof path, "%s/%s", dir, best) < (int)sizeof path && usable_bank(path, out, size);
        }
    }
#ifdef __APPLE__
    {
        CFURLRef url = CFBundleCopyResourceURL(CFBundleGetMainBundle(), CFSTR("TimGM6mb"), CFSTR("sf2"), CFSTR("soundfont"));
        int ok = url && CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof path) && usable_bank(path, out, size);
        if (url) CFRelease(url);
        return ok;
    }
#else
    return 0;
#endif
}

int madeira_midi_available(void)
{
    static _Atomic int said;
    const char *e = getenv("MADEIRA_MIDI");   /* 0: Windows programs see no MIDI device and their MIDI music is silent, as before; unset/1: MIDI music plays */
    char bank[1024];
    int off = e && e[0] == '0' && !e[1], ok = !off && find_bank(bank, sizeof bank);
    if (!atomic_exchange(&said, 1)) {
        if (ok) fprintf(stderr, "[midi] MIDI output available, sound bank %s\n", strrchr(bank, '/') + 1);
        else fprintf(stderr, "[midi] no MIDI output: %s\n", off ? "env.MADEIRA_MIDI = 0" : "no sound bank in the app or in Documents/SoundFonts");
    }
    return ok;
}

/* ------------------------------------------------------------------ handles */

#define MAX_HANDLES 16
#define HANDLE_TAG  0x4D490000u   /* stored in winmm's dwDriverInstance, which comes back as `user` */

struct handle {
    void *owner;                  /* PEB of the program; NULL: free */
    uint64_t hmidi, callback, instance;
    uint32_t flags;
    uint8_t running;              /* running status */
};
static struct handle g_handles[MAX_HANDLES];
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static struct { unsigned notes, programs, controllers, other, sysex; time_t since; } g_count;

/* Every program shares g_lock, and Wine ends a thread with a signal: one that died holding the lock would hang the
 * next program to touch MIDI. The signals wait until the lock is free. */
static void lock_midi(sigset_t *old)
{
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGQUIT);
    sigaddset(&set, SIGUSR1);
    sigaddset(&set, SIGUSR2);
    pthread_sigmask(SIG_BLOCK, &set, old);
    pthread_mutex_lock(&g_lock);
}

static void unlock_midi(const sigset_t *old)
{
    pthread_mutex_unlock(&g_lock);
    pthread_sigmask(SIG_SETMASK, old, NULL);
}

static int bank_read(void *f, void *ptr, unsigned int size) { return (int)fread(ptr, 1, size, f); }
static int bank_skip(void *f, unsigned int count) { return !fseek(f, count, SEEK_CUR); }

static tsf *bank_load(const char *path)
{
    struct tsf_stream stream = { fopen(path, "rb"), bank_read, bank_skip };
    tsf *sf;

    if (!stream.data) return NULL;
    sf = tsf_load(&stream);
    fclose(stream.data);
    return sf;
}

static int synth_open(void)
{
    char bank[1024];
    struct synth *s;
    struct timespec t0, t1;
    uint32_t rate;
    int ch;

    clock_gettime(CLOCK_MONOTONIC, &t0);
    if (!find_bank(bank, sizeof bank)) { fprintf(stderr, "[midi] open failed: no sound bank\n"); return 0; }
    if (!(s = calloc(1, sizeof *s))) return 0;
    if (!(s->sf = bank_load(bank)) || !tsf_set_max_voices(s->sf, VOICES)) {
        fprintf(stderr, "[midi] open failed: %s could not be loaded\n", strrchr(bank, '/') + 1);
        if (s->sf) tsf_close(s->sf);
        free(s);
        return 0;
    }
    if (!(rate = madeira_audio_midi_begin())) {
        fprintf(stderr, "[midi] open failed: no audio endpoint\n");
        madeira_audio_midi_end();
        tsf_close(s->sf);
        free(s);
        return 0;
    }
    tsf_set_output(s->sf, TSF_STEREO_INTERLEAVED, (int)rate, SYNTH_GAIN_DB);
    for (ch = 15; ch >= 0; ch--) channel_defaults(s->sf, ch);   /* 15 first: all sixteen in one allocation */
    atomic_store_explicit(&g_master, 127, memory_order_relaxed);
    memset(&g_count, 0, sizeof g_count);
    g_count.since = time(NULL);
    atomic_store_explicit(&g_live, s, memory_order_release);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    fprintf(stderr, "[midi] synthesizer up: %s at %u Hz, %ld ms\n", strrchr(bank, '/') + 1, rate,
            (long)((t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_nsec - t0.tv_nsec) / 1000000));
    return 1;
}

static void synth_close_if_unused(void)
{
    struct synth *s;
    int i;
    for (i = 0; i < MAX_HANDLES; i++) if (g_handles[i].owner) return;
    if (!(s = atomic_exchange(&g_live, NULL))) return;
    if (madeira_audio_midi_end()) { tsf_close(s->sf); free(s); }   /* else the render thread may still be in it: leave it */
    fprintf(stderr, "[midi] closed after %ld s: %u notes, %u program changes, %u controllers, %u other, %u system exclusive\n",
            (long)(time(NULL) - g_count.since), g_count.notes, g_count.programs, g_count.controllers, g_count.other, g_count.sysex);
}

void madeira_midi_process_ended(void *peb)
{
    sigset_t old;
    int i, held = 0;
    if (!peb) return;
    lock_midi(&old);
    for (i = 0; i < MAX_HANDLES; i++)
        if (g_handles[i].owner == peb) { memset(&g_handles[i], 0, sizeof g_handles[i]); held = 1; }
    if (g_volume_owner == peb) {
        g_volume_owner = NULL;
        atomic_store_explicit(&g_volume, 0xFFFFFFFFu, memory_order_relaxed);
    }
    if (held) {
        synth_push(EV_RESET);   /* the program's last notes must not ring on under another one's */
        synth_close_if_unused();
    }
    unlock_midi(&old);
}

/* The caller's handle: by the tag, else (winmm kept no copy) the caller's newest. Never another program's. */
static struct handle *find_handle(uint64_t user)
{
    void *peb = ios_jit_current_peb();
    uint32_t i = (uint32_t)user - HANDLE_TAG - 1;
    if (!peb) return NULL;
    if (i < MAX_HANDLES && g_handles[i].owner == peb) return &g_handles[i];
    for (i = MAX_HANDLES; i-- > 0;) if (g_handles[i].owner == peb) return &g_handles[i];
    return NULL;
}

/* ------------------------------------------------------------------ messages */

static void set_notify(struct notify64 *n, const struct handle *h, uint16_t msg, uint64_t param_1)
{
    n->send = 1;
    n->msg = msg;
    n->param_1 = param_1;
    n->callback = h->callback;
    n->flags = h->flags;
    n->device = h->hmidi;
    n->instance = h->instance;
}

static uint64_t read_ptr(const uint8_t *p, int index, int wide)   /* the index-th pointer-sized field */
{
    uint64_t v64;
    uint32_t v32;
    if (wide) { memcpy(&v64, p + 8 * index, 8); return v64; }
    memcpy(&v32, p + 4 * index, 4);
    return v32;
}

static uint32_t out_open(const struct params64 *a, int wide, struct notify64 *n)
{
    const uint8_t *desc = guest_ptr(a->param_1, wide);   /* MIDIOPENDESC: hMidi, dwCallback, dwInstance */
    void *user = guest_ptr(a->user, wide), *peb = ios_jit_current_peb();
    struct handle *h;
    uint64_t tag;
    uint32_t i;
    if (!desc || !peb) return MMSYSERR_INVALPARAM;
    for (i = 0; i < MAX_HANDLES && g_handles[i].owner; i++) {}
    if (i == MAX_HANDLES) return MMSYSERR_ALLOCATED;
    if (!atomic_load_explicit(&g_live, memory_order_relaxed) && !synth_open()) return MMSYSERR_ERROR;
    h = &g_handles[i];
    h->owner = peb;
    h->hmidi = read_ptr(desc, 0, wide);
    h->callback = read_ptr(desc, 1, wide);
    h->instance = read_ptr(desc, 2, wide);
    h->flags = ((uint32_t)a->param_2 & CALLBACK_TYPEMASK) >> 16;
    h->running = 0;
    tag = HANDLE_TAG + i + 1;
    if (user) memcpy(user, &tag, wide ? 8 : 4);
    set_notify(n, h, MM_MOM_OPEN, 0);
    return MMSYSERR_NOERROR;
}

static uint32_t out_data(struct handle *h, uint32_t data)
{
    uint8_t status = (uint8_t)data;
    if (!(status & 0x80)) {               /* running status: the bytes start with the first data byte */
        if (!h->running) return MMSYSERR_NOERROR;
        status = h->running;
        data = data << 8 | status;
    } else if (status < 0xF0) h->running = status;
    else if (status < 0xF8) h->running = 0;
    if (status >= 0xF0) {                 /* clock, active sensing and song position mean nothing to a synthesizer */
        if (status == 0xFF) synth_push(EV_RESET);
        return MMSYSERR_NOERROR;
    }
    switch (status & 0xF0) {
    case 0x90: g_count.notes += (data >> 16 & 0x7F) != 0; break;
    case 0xB0: g_count.controllers++; break;
    case 0xC0: g_count.programs++; break;
    default:   g_count.other++; break;
    }
    synth_push(data & 0xFFFFFF);
    return MMSYSERR_NOERROR;
}

static void sysex(const uint8_t *d, uint32_t len)
{
    static const uint8_t gs_reset[] = { 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00 };
    static const uint8_t xg_on[] = { 0x4C, 0x00, 0x00, 0x7E, 0x00 };
    g_count.sysex++;
    if (len < 6 || d[0] != 0xF0) return;
    if ((d[1] == 0x7E && d[3] == 0x09)                                                 /* General MIDI on / off */
        || (len >= 11 && d[1] == 0x41 && !memcmp(d + 3, gs_reset, sizeof gs_reset))    /* Roland GS reset */
        || (len >= 9 && d[1] == 0x43 && !memcmp(d + 3, xg_on, sizeof xg_on)))          /* Yamaha XG on */
        synth_push(EV_GM_ON);
    else if (len >= 8 && d[1] == 0x7F && d[3] == 0x04 && d[4] == 0x01)                 /* master volume */
        atomic_store_explicit(&g_master, d[6] & 0x7F, memory_order_relaxed);
}

/* MIDIHDR: lpData, dwBufferLength, dwBytesRecorded, dwUser, dwFlags, lpNext, reserved, dwOffset */
static uint32_t out_header(const struct params64 *a, int wide, struct notify64 *n)
{
    uint8_t *hdr = guest_ptr(a->param_1, wide);
    const uint8_t *data;
    struct handle *h;
    uint32_t flags, len, *pflags;

    if (!hdr || a->param_2 < (wide ? 48 : 28)) return MMSYSERR_INVALPARAM;
    if (!(data = guest_ptr(read_ptr(hdr, 0, wide), wide))) return MMSYSERR_INVALPARAM;
    memcpy(&len, hdr + (wide ? 8 : 4), 4);
    pflags = (uint32_t *)(hdr + (wide ? 24 : 16));
    flags = *pflags;
    switch (a->msg) {
    case MODM_PREPARE:
        if (!(flags & MHDR_PREPARED)) *pflags = (flags | MHDR_PREPARED) & ~(MHDR_DONE | MHDR_INQUEUE);
        return MMSYSERR_NOERROR;
    case MODM_UNPREPARE:
        if (flags & MHDR_INQUEUE) return MIDIERR_STILLPLAYING;
        *pflags = flags & ~MHDR_PREPARED;
        return MMSYSERR_NOERROR;
    }
    if (!(flags & MHDR_PREPARED)) return MIDIERR_UNPREPARED;
    if (flags & MHDR_INQUEUE) return MIDIERR_STILLPLAYING;
    if (!(h = find_handle(a->user))) return MMSYSERR_INVALHANDLE;
    sysex(data, len);
    h->running = 0;
    *pflags = flags | MHDR_DONE;
    set_notify(n, h, MM_MOM_DONE, a->param_1);
    return MMSYSERR_NOERROR;
}

static uint32_t out_caps(void *dst, uint64_t size)
{
    static const char name[] = "Madeira GM Synthesizer";
    struct out_caps c = { .mid = 0xFF, .pid = 1, .version = 1, .technology = 2 /* MOD_SYNTH */, .voices = VOICES,
                          .notes = VOICES, .channel_mask = 0xFFFF, .support = 3 /* volume, left and right */ };
    unsigned i;
    if (!dst) return MMSYSERR_INVALPARAM;
    for (i = 0; name[i]; i++) c.name[i] = (uint8_t)name[i];
    memcpy(dst, &c, size < sizeof c ? size : sizeof c);
    return MMSYSERR_NOERROR;
}

static uint32_t out_message(const struct params64 *a, int wide, struct notify64 *n)
{
    struct handle *h;
    uint32_t *volume;

    switch (a->msg) {
    case DRVM_INIT: case DRVM_EXIT: case DRVM_ENABLE: case DRVM_DISABLE: return MMSYSERR_NOERROR;
    case MODM_GETNUMDEVS: return 1;   /* winmm asks only after madeira_midi_available said yes */
    }
    if (a->dev_id) return MMSYSERR_BADDEVICEID;
    switch (a->msg) {
    case MODM_GETDEVCAPS: return out_caps(guest_ptr(a->param_1, wide), a->param_2);
    case MODM_OPEN: return out_open(a, wide, n);
    case MODM_PREPARE: case MODM_UNPREPARE: case MODM_LONGDATA: return out_header(a, wide, n);
    case MODM_GETVOLUME:
        if (!(volume = guest_ptr(a->param_1, wide))) return MMSYSERR_INVALPARAM;
        *volume = atomic_load_explicit(&g_volume, memory_order_relaxed);
        return MMSYSERR_NOERROR;
    case MODM_SETVOLUME:
        atomic_store_explicit(&g_volume, (uint32_t)a->param_1, memory_order_relaxed);
        g_volume_owner = ios_jit_current_peb();
        return MMSYSERR_NOERROR;
    case MODM_CLOSE: case MODM_DATA: case MODM_RESET: break;
    default: return MMSYSERR_NOTSUPPORTED;
    }
    if (!(h = find_handle(a->user))) return MMSYSERR_INVALHANDLE;
    if (a->msg == MODM_DATA) return out_data(h, (uint32_t)a->param_1);
    synth_push(EV_RESET);
    h->running = 0;
    if (a->msg == MODM_CLOSE) {
        set_notify(n, h, MM_MOM_CLOSE, 0);
        h->owner = NULL;
        synth_close_if_unused();
    }
    return MMSYSERR_NOERROR;
}

static struct params64 widen(const void *args, int wide, int has_notify)
{
    struct params64 a = { 0 };
    if (wide) memcpy(&a, args, has_notify ? sizeof a : sizeof a - 8);
    else {
        struct params32 p = { 0 };
        memcpy(&p, args, has_notify ? sizeof p : sizeof p - 4);
        a = (struct params64){ p.dev_id, p.msg, p.user, p.param_1, p.param_2, p.err, p.notify };
    }
    return a;
}

static void answer(const struct params64 *a, int wide, uint32_t err, const struct notify64 *n)
{
    uint32_t *perr = guest_ptr(a->err, wide);
    void *dst = guest_ptr(a->notify, wide);
    if (perr) *perr = err;
    if (!dst) return;
    if (!n->send) { memset(dst, 0, 4); return; }
    if (wide) memcpy(dst, n, sizeof *n);
    else {
        struct notify32 n32 = { n->send, n->dev_id, n->msg, (uint32_t)n->param_1, (uint32_t)n->param_2, (uint32_t)n->callback,
                                n->flags, (uint32_t)n->device, (uint32_t)n->instance };
        memcpy(dst, &n32, sizeof n32);
    }
}

void madeira_midi_out_message(void *args, int wide)
{
    struct params64 a = widen(args, wide, 1);
    struct notify64 n = { 0 };
    sigset_t old;
    uint32_t err;
    lock_midi(&old);
    err = out_message(&a, wide, &n);
    unlock_midi(&old);
    answer(&a, wide, err, &n);
}

/* No MIDI input and no auxiliary device. winmm reads the answer to "how many" as a count, so it must be 0. */
void madeira_midi_none_message(void *args, int wide, int has_notify)
{
    struct params64 a = widen(args, wide, has_notify);
    struct notify64 n = { 0 };
    int count = a.msg == (has_notify ? MIDM_GETNUMDEVS : AUXDM_GETNUMDEVS);
    answer(&a, wide, count || (a.msg >= DRVM_INIT && a.msg <= DRVM_ENABLE) ? 0 : MMSYSERR_NOTSUPPORTED, &n);
}
