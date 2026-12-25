// The guest's sound, played by the app (host_audio.h). GPL-3.0-or-later WITH
// the Madeira Converter Exception, version 1; see LICENSE-EXCEPTION.md.
//
// Each open device is a source of an AVAudioEngine, at its own rate; the
// engine's mixer converts and mixes. Between them a ring of ~340 ms: the
// guest's device takes sound at the rate it's due (its clock is the guest's),
// so the ring holds what little the two clocks differ by.
#import <AVFoundation/AVFoundation.h>
#import <os/lock.h>
#include <stdatomic.h>
#include "host_audio.h"

enum { AFMT_U8 = 0x8, AFMT_S16_LE = 0x10, AFMT_S32_LE = 0x1000, AFMT_FLOAT = 0x4000, AFMT_S24_LE = 0x8000 };
#define RING 16384 // (frames: a power of two)

typedef struct {
    float buf[RING][2];
    _Atomic uint32_t in, out; // (frames written and played, ever)
    _Atomic int primed;       // (playing: not before a little is there)
} Ring;

@interface MadeiraAudioStream : NSObject
@property(nonatomic) int rate;
@property(nonatomic) Ring *ring;
@property(nonatomic, strong) AVAudioSourceNode *node;
@end
@implementation MadeiraAudioStream
- (void)dealloc { free(_ring); }
@end

static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT; // (streams and the engine)
static NSMutableDictionary<NSNumber *, MadeiraAudioStream *> *streams;
static AVAudioEngine *engine;
static dispatch_queue_t queue; // (the engine starts and changes here, never on the guest kernel's thread)
static _Atomic int muted, keep_alive, halted;
static _Atomic uint64_t rendered;

static OSStatus play(Ring *r, AVAudioFrameCount n, AudioBufferList *out) {
    atomic_fetch_add_explicit(&rendered, n, memory_order_relaxed);
    float *l = out->mBuffers[0].mData, *rr = out->mNumberBuffers > 1 ? out->mBuffers[1].mData : l;
    uint32_t at = atomic_load_explicit(&r->out, memory_order_relaxed), have = atomic_load_explicit(&r->in, memory_order_acquire) - at;
    int primed = atomic_load_explicit(&r->primed, memory_order_relaxed);
    if (!primed && have >= 2 * n) atomic_store_explicit(&r->primed, primed = 1, memory_order_relaxed);
    uint32_t take = primed ? (have < n ? have : n) : 0;
    int quiet = atomic_load_explicit(&muted, memory_order_relaxed);
    for (uint32_t i = 0; i < take; i++) {
        const float *f = r->buf[(at + i) & (RING - 1)];
        l[i] = quiet ? 0 : f[0];
        rr[i] = quiet ? 0 : f[1];
    }
    for (uint32_t i = take; i < n; i++) l[i] = rr[i] = 0;
    if (primed && take < n) atomic_store_explicit(&r->primed, 0, memory_order_relaxed); // (ran dry: gather a little first)
    atomic_store_explicit(&r->out, at + take, memory_order_release);
    return noErr;
}

static BOOL start_engine(void) { // (on queue)
    if (atomic_load(&halted) || !engine) return NO;
    if (engine.running) return YES;
    AVAudioSession *s = AVAudioSession.sharedInstance;
    if (![s.category isEqualToString:AVAudioSessionCategoryPlayback]) [s setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    [s setActive:YES error:nil];
    NSError *e = nil;
    if (![engine startAndReturnError:&e]) NSLog(@"[audio] the output didn't start: %@", e);
    return engine.running;
}
static void ensure_engine(void) { // (on queue)
    if (engine) return;
    engine = [AVAudioEngine new];
    (void)engine.mainMixerNode; // (makes the mixer and its output)
    [NSNotificationCenter.defaultCenter addObserverForName:AVAudioEngineConfigurationChangeNotification object:engine queue:nil usingBlock:^(NSNotification *n) {
        dispatch_async(queue, ^{ start_engine(); }); // (headphones in or out: the engine has stopped)
    }];
}
static void init_once(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("madeira.audio", DISPATCH_QUEUE_SERIAL);
        streams = [NSMutableDictionary new];
    });
}

static MadeiraAudioStream *stream_for(int id, int rate) {
    os_unfair_lock_lock(&lock);
    MadeiraAudioStream *s = streams[@(id)];
    if (s && s.rate == rate) { os_unfair_lock_unlock(&lock); return s; }
    MadeiraAudioStream *old = s;
    s = [MadeiraAudioStream new];
    s.rate = rate;
    s.ring = calloc(1, sizeof(Ring));
    streams[@(id)] = s;
    os_unfair_lock_unlock(&lock);
    fprintf(stderr, "[audio] device %d opened: %d Hz\n", id, rate);
    __weak MadeiraAudioStream *weak = s;
    dispatch_async(queue, ^{
        ensure_engine();
        if (old.node) [engine detachNode:old.node];
        MadeiraAudioStream *t = weak;
        if (!t) return;
        AVAudioFormat *f = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
        // (the block keeps the stream, and with it the ring, as long as the node)
        t.node = [[AVAudioSourceNode alloc] initWithFormat:f renderBlock:^OSStatus(BOOL *silence, const AudioTimeStamp *time, AVAudioFrameCount n, AudioBufferList *out) {
            return play(t.ring, n, out);
        }];
        [engine attachNode:t.node];
        [engine connect:t.node to:engine.mainMixerNode format:f];
        start_engine();
    });
    return s;
}
static void close_stream(NSNumber *key) {
    os_unfair_lock_lock(&lock);
    MadeiraAudioStream *s = streams[key];
    [streams removeObjectForKey:key];
    BOOL none = !streams.count;
    os_unfair_lock_unlock(&lock);
    if (!s) return;
    dispatch_async(queue, ^{
        if (s.node) { [engine detachNode:s.node]; s.node = nil; }
        fprintf(stderr, "[audio] device %d closed: %u frames written, %u played\n", key.intValue, atomic_load(&s.ring->in), atomic_load(&s.ring->out));
        if (none && !atomic_load(&keep_alive)) [engine pause];
    });
}

static float sample(const uint8_t *p, int fmt) {
    switch (fmt) {
    case AFMT_U8: return (p[0] - 128) / 128.0f;
    case AFMT_S16_LE: { int16_t v; memcpy(&v, p, 2); return v / 32768.0f; }
    case AFMT_S24_LE: { int32_t v; memcpy(&v, p, 4); return (v << 8) / 2147483648.0f; }
    case AFMT_S32_LE: { int32_t v; memcpy(&v, p, 4); return v / 2147483648.0f; }
    case AFMT_FLOAT: { float v; memcpy(&v, p, 4); return v == v ? v : 0; }
    default: return 0;
    }
}

void madeira_audio_write(int id, int fmt, int channels, int rate, const uint8_t *bytes, uint32_t n) {
    init_once();
    if (!n) { close_stream(@(id)); return; }
    int width = fmt == AFMT_U8 ? 1 : fmt == AFMT_S16_LE ? 2 : 4;
    if (channels < 1 || channels > 8 || rate < 8000 || rate > 192000) return;
    Ring *r = stream_for(id, rate).ring;
    uint32_t frames = n / (uint32_t)(width * channels), at = atomic_load_explicit(&r->in, memory_order_relaxed);
    uint32_t room = RING - (at - atomic_load_explicit(&r->out, memory_order_acquire));
    if (frames > room) { bytes += (size_t)(frames - room) * width * channels; frames = room; } // (more than is due: the older goes)
    for (uint32_t i = 0; i < frames; i++, bytes += width * channels) {
        float c[8] = {0};
        for (int k = 0; k < channels; k++) c[k] = sample(bytes + k * width, fmt);
        float l = c[0], rr = channels > 1 ? c[1] : c[0];
        // (more than two: front, centre and rear or side into left and right; the subwoofer's out)
        if (channels >= 4) {
            int centre = channels >= 6 ? 2 : -1, back = channels >= 6 ? 4 : 2;
            for (int k = back; k + 1 < channels; k += 2) { l += 0.7071f * c[k]; rr += 0.7071f * c[k + 1]; }
            if (centre >= 0) { l += 0.7071f * c[centre]; rr += 0.7071f * c[centre]; }
            l *= 0.6f;
            rr *= 0.6f;
        }
        float *f = r->buf[(at + i) & (RING - 1)];
        f[0] = l;
        f[1] = rr;
    }
    atomic_store_explicit(&r->in, at + frames, memory_order_release);
}

void madeira_audio_reset(void) {
    init_once();
    os_unfair_lock_lock(&lock);
    NSArray *all = streams.allKeys;
    os_unfair_lock_unlock(&lock);
    for (NSNumber *k in all) close_stream(k);
}

int madeira_audio_background(int keepalive, int mute, int halt) {
    init_once();
    atomic_store(&keep_alive, keepalive);
    atomic_store(&muted, mute);
    atomic_store(&halted, halt);
    __block int runs = 0;
    dispatch_sync(queue, ^{
        if (halt) { [engine stop]; return; }
        os_unfair_lock_lock(&lock);
        BOOL any = streams.count > 0;
        os_unfair_lock_unlock(&lock);
        if (keepalive) ensure_engine();
        if (any || keepalive) runs = start_engine();
    });
    return runs;
}
void madeira_audio_resume_after_interruption(void) {
    init_once();
    dispatch_async(queue, ^{
        os_unfair_lock_lock(&lock);
        BOOL any = streams.count > 0;
        os_unfair_lock_unlock(&lock);
        if (any || atomic_load(&keep_alive)) start_engine();
    });
}
int madeira_audio_check(void) {
    static uint64_t seen;
    init_once();
    __block int restarted = 0;
    dispatch_sync(queue, ^{
        uint64_t now = atomic_load(&rendered);
        os_unfair_lock_lock(&lock);
        BOOL any = streams.count > 0;
        os_unfair_lock_unlock(&lock);
        if (any && !atomic_load(&halted) && now == seen) { [engine stop]; restarted = start_engine(); }
        seen = now;
    });
    return restarted;
}
