#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""hunt-pad-output: PadOutput.m's rumble player and its player slots, run on a virtual clock.

The real methods and functions are cut from the source and compiled as Objective-C (clang, GCC's libobjc) with stand-ins
for GameController, CoreHaptics and dispatch. A host without them (a Mac) runs nothing and says so."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

src = (Path(__file__).resolve().parents[2] / 'app/Madeira/PadOutput.m').read_text()


def cut(start, optional=False):
    if optional and start not in src:
        return ''
    i = src.index(start)
    return src[i:src.index('\n}\n', i) + 3]


i = src.index('@implementation MadeiraRumble {')
# GCC's runtime wants the instance variables in the @interface.
fields = src[src.index('{', i):src.index('\n}\n', i) + 3]
rumble = '@implementation MadeiraRumble\n' + '\n'.join(cut(m, optional=m.endswith('i\n{') and 'renew' in m) for m in [
    '- (instancetype)initWithController:(GCController *)controller slot:(int)slot\n{', '- (void)dropEngine:(int)i\n{', '- (BOOL)sendLevel:', '- (void)renewLater:(int)i\n{',
    '- (void)push\n{', '- (void)setLow:(float)low high:(float)high\n{', '- (void)stop\n{', '- (void)teardown\n{'])
i = src.index('static GCController *g_slot[PAD_SLOTS];')
state = src[i:src.index('static atomic_flag', i)]
code = r'''
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <objc/objc.h>
#include <objc/runtime.h>
#undef __weak
#define __weak
#define nil ((id)0)
#define NS_NOESCAPE
#define PAD_SLOTS 4
typedef double CFAbsoluteTime, NSTimeInterval;
typedef unsigned long NSUInteger;

/* Blocks: only what the code here needs (a copy that lives for ever). */
struct block { void *isa; int flags, reserved; void (*invoke)(void *); struct { unsigned long reserved, size; } *descriptor; };
void *_NSConcreteStackBlock[32], *_NSConcreteGlobalBlock[32];
void _Block_object_assign(void *to, const void *from, const int flags) { *(const void **)to = from; }
void _Block_object_dispose(const void *what, const int flags) {}

/* The clock and the main queue. */
static double now_ = 1000;
static double CFAbsoluteTimeGetCurrent(void) { return now_; }
typedef void (^dispatch_block_t)(void);
#define NSEC_PER_SEC 1000000000ull
#define DISPATCH_TIME_NOW 0
static int64_t dispatch_time(int base, int64_t delta) { return (int64_t)(now_ * 1e9) + delta; }
static int dispatch_get_main_queue(void) { return 0; }
static struct { double at; struct block *b; } later[256];
static int laters;
static void dispatch_after(int64_t at, int queue, dispatch_block_t block)
{
    struct block *b = (struct block *)block, *copy = malloc(b->descriptor->size);
    memcpy(copy, b, b->descriptor->size);
    later[laters].at = at / 1e9; later[laters++].b = copy;
}
static void on_main(dispatch_block_t block) { block(); }
static unsigned int g_phone_failures;   // phone-rumble: the iPhone's own motor is not looked at here
static void phone_drop(void) {}
static void phone_push(float low, float high) {}

__attribute__((objc_root_class)) @interface NSObject { Class isa; }
+ (id)alloc;
- (id)init;
@end
@implementation NSObject
+ (id)alloc { return class_createInstance(self, 0); }
- (id)init { return self; }
@end
@interface NSError : NSObject
@end
@implementation NSError
@end
@interface NSArray : NSObject { id _o; }
+ (id)arrayWithObjects:(const id *)o count:(NSUInteger)n;
- (id)first;
@end
@implementation NSArray
+ (id)arrayWithObjects:(const id *)o count:(NSUInteger)n { NSArray *a = [NSArray alloc]; a->_o = o[0]; return a; }
- (id)first { return _o; }
@end

enum { CHHapticDynamicParameterIDHapticIntensityControl, CHHapticTimeImmediate = 0 };
@interface CHHapticDynamicParameter : NSObject { @public float value; }
- (id)initWithParameterID:(int)p value:(float)v relativeTime:(double)t;
@end
@implementation CHHapticDynamicParameter
- (id)initWithParameterID:(int)p value:(float)v relativeTime:(double)t { value = v; return self; }
@end
/* A plain player: its one event lasts 30 s from its start (playerFor:'s pattern), then the motor is still. */
@protocol CHHapticPatternPlayer
- (BOOL)startAtTime:(double)t error:(NSError **)e;
- (BOOL)stopAtTime:(double)t error:(NSError **)e;
- (BOOL)sendParameters:(NSArray *)p atTime:(double)t error:(NSError **)e;
@end
static int starts;
@interface Player : NSObject <CHHapticPatternPlayer> { @public double ends; float level; }
@end
@implementation Player
- (BOOL)startAtTime:(double)t error:(NSError **)e { ends = now_ + 30.0; starts++; return YES; }
- (BOOL)stopAtTime:(double)t error:(NSError **)e { ends = 0; return YES; }
- (BOOL)sendParameters:(NSArray *)p atTime:(double)t error:(NSError **)e { level = ((CHHapticDynamicParameter *)[p first])->value; return YES; }
@end
static float motor(Player *p) { return p && now_ < p->ends ? p->level : 0; }
@interface CHHapticEngine : NSObject
- (void)stopWithCompletionHandler:(void (^)(NSError *))h;
@end
@implementation CHHapticEngine
- (void)stopWithCompletionHandler:(void (^)(NSError *))h {}
@end

@interface GCDualSenseAdaptiveTrigger : NSObject { @public int stiff; }
- (void)setModeOff;
@end
@implementation GCDualSenseAdaptiveTrigger
- (void)setModeOff { stiff = 0; }
@end
@interface GCDualSenseGamepad : NSObject { @public GCDualSenseAdaptiveTrigger *_l, *_r; }
@property (readonly) GCDualSenseAdaptiveTrigger *leftTrigger, *rightTrigger;
@end
@implementation GCDualSenseGamepad
- (GCDualSenseAdaptiveTrigger *)leftTrigger { return _l; }
- (GCDualSenseAdaptiveTrigger *)rightTrigger { return _r; }
@end
@interface GCController : NSObject { @public GCDualSenseGamepad *pad; }
@end
@implementation GCController
@end
static GCDualSenseGamepad *dualsense_of(GCController *c) { return c ? c->pad : nil; }

static int g_active = 1;
static BOOL MadeiraHapticTry(void (^call)(void)) { call(); return YES; }
@interface MadeiraRumble : NSObject ''' + fields + r'''
- (instancetype)initWithController:(GCController *)controller slot:(int)slot;
- (void)setLow:(float)low high:(float)high;
- (void)stop;
- (void)teardown;
- (BOOL)lookUpChannels;
- (id<CHHapticPatternPlayer>)playerFor:(int)i;
- (void)fail:(const char *)what error:(NSError *)error;
- (Player *)motor:(int)i;
@end
''' + cut('static BOOL hunt_pad_output_on(void)\n{', optional=True) + rumble + r'''
/* Stand-ins: a pad with a motor in each handle whose engine always works. */
- (BOOL)lookUpChannels { _channels = 2; return YES; }
- (id<CHHapticPatternPlayer>)playerFor:(int)i { if (!_player[i]) { _player[i] = [[Player alloc] init]; _engine[i] = [[CHHapticEngine alloc] init]; } return _player[i]; }
- (void)fail:(const char *)what error:(NSError *)error {}
- (Player *)motor:(int)i { return (Player *)_player[i]; }
@end
struct winios_hidpad_output { int unused; };
''' + state + r'''
static float game_low, game_high;       /* what the game asked of player 1 */
static void pad_output_apply(void) { [g_rumble[0] setLow:game_low high:game_high]; }
static void winios_gamepad_set_vibration(int i, uint16_t l, uint16_t r) { if (!i) game_low = game_high = 0; }
''' + cut('static void triggers_off(GCController *controller)\n{') + cut('void madeira_pad_output_set_slot(int slot') \
    + cut('void madeira_pad_output_set_active(int active)').replace('g_hid && ', '') + cut('void madeira_pad_output_session_end(void)') + r'''
static int failures;
static void check(int ok, const char *what) { printf("%s %s\n", ok ? "PASS" : "FAIL", what); if (!ok) failures++; }
/* Lets the time pass; a renewal due runs. `left`/`right`: seconds (of 0.5 s steps) each motor was still. */
static double still[2];
static void pass(double seconds)
{
    double end = now_ + seconds;
    int i;
    still[0] = still[1] = 0;
    while (now_ < end) {
        now_ += 0.5;
        for (i = 0; i < laters; i++)
            if (later[i].b && later[i].at <= now_) { struct block *b = later[i].b; later[i].b = 0; b->invoke(b); }
        for (i = 0; i < 2; i++) if (motor([g_rumble[0] motor:i]) <= 0) still[i] += 0.5;
    }
}
static int waiting(void) { int i, n = 0; for (i = 0; i < laters; i++) n += later[i].b != 0; return n; }
static GCController *dualsense(void)
{
    GCController *c = [[GCController alloc] init];
    c->pad = [[GCDualSenseGamepad alloc] init];
    c->pad->_l = [[GCDualSenseAdaptiveTrigger alloc] init]; c->pad->_r = [[GCDualSenseAdaptiveTrigger alloc] init];
    return c;
}
static void stiffen(GCController *c) { c->pad->_l->stiff = c->pad->_r->stiff = 1; g_triggers_set = 1; }
static int stiff(GCController *c) { return c->pad->_l->stiff || c->pad->_r->stiff; }

int main(void)
{
    GCController *a = dualsense(), *b = dualsense();
    int n;

    /* D4: the game sets a level once and leaves it. */
    madeira_pad_output_set_slot(0, a);
    game_low = 0.5f; game_high = 0.25f; pad_output_apply();
    check(motor([g_rumble[0] motor:0]) == 0.5f && motor([g_rumble[0] motor:1]) == 0.25f, "rumble: both motors run at once");
    pass(20); check(still[0] == 0 && still[1] == 0, "rumble: 20 s");
    pass(100); check(still[0] == 0 && still[1] == 0, "D4 rumble: a level that stays the same goes on for two minutes");
    check(motor([g_rumble[0] motor:0]) == 0.5f && motor([g_rumble[0] motor:1]) == 0.25f, "D4 rumble: at the same levels");
    game_high = 0; pad_output_apply(); check(motor([g_rumble[0] motor:1]) == 0, "rumble: a motor set to 0 is still at once");
    n = starts; game_low = 0; pad_output_apply(); pass(60);
    check(still[0] == 60 && still[1] == 60 && starts == n && !waiting(), "rumble: and stays still, with nothing left waiting");
    game_low = 1; pad_output_apply(); game_low = 0; pad_output_apply(); game_low = 1; pad_output_apply(); n = starts;
    pass(26.5); check(starts <= n + 1 && waiting() <= 1, "rumble: short pulses leave one renewal, not one each");
    madeira_pad_output_set_active(0); n = starts; pass(60);
    check(still[0] == 60 && starts == n, "rumble: Madeira in the background, no motor runs");
    madeira_pad_output_set_active(1); pass(5); check(still[0] == 0, "rumble: back again, it goes on");
    madeira_pad_output_session_end(); n = starts; pass(60);
    check(still[0] == 60 && starts == n, "rumble: the session's end stops it for good");

    /* D5: Settings, Controllers: player 1 and player 2 change places (GamepadInput.swapSlots). */
    madeira_pad_output_set_slot(1, b); stiffen(a);
    madeira_pad_output_set_slot(0, b); madeira_pad_output_set_slot(1, a);
    check(!stiff(a), "D5 triggers: the pad that was player 1 loses the game's trigger effects");
    stiffen(b); madeira_pad_output_set_slot(1, nil);
    check(stiff(b), "triggers: a change of player 2 leaves player 1's alone");
    madeira_pad_output_set_slot(0, nil); check(!g_triggers_set, "triggers: player 1 gone");
    setenv("MADEIRA_HUNT_PAD_OUTPUT", "0", 1);
    madeira_pad_output_set_slot(0, a); stiffen(a); game_low = 0.5f; pad_output_apply(); pass(60);
    check(still[0] > 20, "switched off: a steady level ends after 30 s, as before");
    madeira_pad_output_set_slot(0, b); check(stiff(a), "switched off: triggers as before");
    return failures != 0;
}
'''
clang = os.environ.get('OBJC_CLANG') or shutil.which('clang', path='/usr/bin') or shutil.which('clang')
gcc = shutil.which('gcc')
inc = subprocess.run([gcc, '-print-file-name=include'], capture_output=True, text=True).stdout.strip() if gcc else ''
lib = subprocess.run([gcc, '-print-file-name=libobjc.so'], capture_output=True, text=True).stdout.strip() if gcc else ''
if sys.platform == 'darwin' or not clang or not os.path.isfile(lib) or not os.path.isfile(inc + '/objc/objc.h'):
    print('SKIP: needs clang and GCC\'s libobjc (Linux); nothing was run')
    sys.exit(0)
with tempfile.TemporaryDirectory(prefix='madeira-pad-') as tmp:
    m, exe = Path(tmp) / 'check.m', Path(tmp) / 'check'
    m.write_text(code)
    subprocess.run([clang, '-w', '-fobjc-runtime=gcc', '-fblocks', '-fobjc-exceptions', '-fconstant-string-class=NSObject', '-idirafter', inc,
                    str(m), lib, '-lm', '-o', str(exe)], check=True)
    sys.exit(subprocess.run([str(exe)], timeout=30).returncode)
