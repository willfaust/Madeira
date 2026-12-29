// ml2106: a game's controller output applied to the physical pad.
// GPL-3.0-or-later WITH the Madeira Converter Exception, version 1; see
// LICENSE-EXCEPTION.md. docs/CONTROLLERS.md has the user-facing picture.
//
// Two sources, both in WiniosGamepad.c, both written outside the app:
//  - the virtual DualSense's output reports (env.MADEIRA_PAD_MODE = hid /
//    dualsense), parsed by the wineserver (build/hidpad/hidpad_reports.h
//    hidpad_dualsense_output) into struct winios_hidpad_output: the rumble
//    pair, both adaptive trigger effects, lightbar colour, player LEDs, mic LED;
//  - XInputSetState's two motor speeds per XInput slot (win32u op 2,
//    NtUserGamepadOp_SetVibration, build/win32u-unix/driver_ios.c; needs the
//    paired Wine xinput change).
// The writers call winios_pad_output_set_notify's hook when something changed;
// the hook schedules one main-thread pass (never more than one in flight),
// which reads the newest state and applies what differs from what it applied
// last. No timer, no polling: nothing runs while the game sends nothing.
//
// iOS gives an app GameController's view of the pad only, so this is the
// closest mapping, not the DualSense protocol:
//  - rumble -> CoreHaptics: one continuous haptic event per handle (left =
//    the large, low-frequency motor; right = the small, high-frequency one)
//    from GCController.haptics, its intensity following the motor byte;
//  - trigger effects -> GCDualSenseAdaptiveTrigger modes
//    (Winios/WiniosPadEffects.h decides which);
//  - lightbar -> GCController.light.color; player LEDs -> playerIndex.
// Not reachable from an app: audio-based haptics, speaker, headset, mic and
// its LED, LED brightness and fades.
#import "PadOutput.h"
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#import <objc/message.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "Winios/WiniosGamepad.h"
#include "Winios/WiniosPadEffects.h"
#include "Winios/WiniosPadRumble.h"

#define PAD_SLOTS WINIOS_GAMEPAD_MAX
#define PAD_LOG_LIMIT 8
#define RUMBLE_GIVE_UP 8        // failed haptics set-ups in a row before a pad goes without rumble

/* GCDualSenseAdaptiveTriggerPositionalResistiveStrengths and
 * GCDualSenseAdaptiveTriggerPositionalAmplitudes (iOS 15.4+) are both
 * `struct { float values[10]; }`. The positional modes are sent through
 * objc_msgSend with this identical struct, behind respondsToSelector:, so
 * this file does not depend on how an SDK spells their Swift/ObjC names. */
typedef struct { float values[WINIOS_TRIGGER_ZONES]; } MadeiraTriggerPositions;

static int g_xinput, g_hid, g_active = 1;
static unsigned int g_logged_rumble, g_logged_trigger, g_logged_light, g_logged_index, g_logged_mic;
static unsigned int g_passes, g_next_tally = 100;

static void pad_output_apply(void);

static void on_main(dispatch_block_t block)
{
    if ([NSThread isMainThread]) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

/* hunt-pad-output: a level that stays the same is started again before its 30 s end, and a pad that stops being player 1
 * loses player 1's trigger effects. Off: env.MADEIRA_HUNT_PAD_OUTPUT = 0. */
static BOOL hunt_pad_output_on(void)
{
    const char *e = getenv("MADEIRA_HUNT_PAD_OUTPUT");
    return !e || strcmp(e, "0") != 0;
}

// ---------------------------------------------------------------- rumble

@interface MadeiraRumble : NSObject
- (instancetype)initWithController:(GCController *)controller slot:(int)slot;
- (void)setLow:(float)low high:(float)high;
- (void)stop;
- (void)teardown;
@end

/* haptic-guard (env.MADEIRA_HAPTIC_GUARD = 1; default off): a call on the player or engine of a haptic engine iOS has already stopped
 * (idle, an audio change, the pad asleep) can raise an NSException instead of returning an error, and uncaught it ends the app. The
 * engine's stoppedHandler only queues engineLost: on the main queue, so a push queued before it reaches the dead player first. Every
 * CoreHaptics call of MadeiraRumble goes through this; NO means it raised, and the caller drops that handle's engine so the next rumble
 * builds a fresh one. Off, the call is made as before.
 * From BCD 0.1.1024 by thebcd69 (GPL-3.0-only, LICENSE-BCD.md); modified for Madeira 2026-12-23 (switch, log text). */
static BOOL haptic_guard_on(void)
{
    const char *e = getenv("MADEIRA_HAPTIC_GUARD");   // read per call: the first rumble comes long after the game's lines are exported
    return e && e[0] == '1' && !e[1];
}

static BOOL MadeiraHapticTry(void (NS_NOESCAPE ^call)(void))
{
    if (!haptic_guard_on()) { call(); return YES; }
    @try {
        call();
        return YES;
    } @catch (NSException *e) {
        static int said;
        if (said++ < 8)
            fprintf(stderr, "[haptic-guard] a rumble call raised %s (%s); the motor's engine is dropped and made again rev=haptic-guard-1\n",
                    e.name.UTF8String ? e.name.UTF8String : "?", e.reason.UTF8String ? e.reason.UTF8String : "?");
        return NO;
    }
}

@implementation MadeiraRumble {
    __weak GCController *_controller;
    int _slot;
    int _channels;              // 0 not looked yet, 2 left+right handles, 1 one engine, -1 no haptics
    CHHapticEngine *_engine[2];
    id<CHHapticPatternPlayer> _player[2];   // plain players: push restarts them before their event ends
    CFAbsoluteTime _startedAt[2];
    BOOL _playing[2];
    float _want[2];             // per engine: 0 left/low (or the only one), 1 right/high
    float _sent[2];
    unsigned int _failures;     // failed engine/player set-ups in a row; 0 again once one works
    unsigned int _logged, _losses, _strikes;
    CFAbsoluteTime _retryAt;    // no new set-up before this (back-off after a failure)
}

- (instancetype)initWithController:(GCController *)controller slot:(int)slot
{
    if ((self = [super init])) {
        _controller = controller;
        _slot = slot;
        _sent[0] = _sent[1] = -1;
    }
    return self;
}

- (BOOL)lookUpChannels
{
    if (_channels) return _channels > 0;
    GCDeviceHaptics *haptics = _controller.haptics;
    NSSet<GCHapticsLocality> *where = haptics.supportedLocalities;
    if (!haptics) _channels = -1;
    else if ([where containsObject:GCHapticsLocalityLeftHandle] && [where containsObject:GCHapticsLocalityRightHandle])
        _channels = 2;
    else _channels = 1;
    fprintf(stderr, "[hidpad-out] ml2107 slot %d haptics: %s (localities %s)\n", _slot,
            _channels == 2 ? "left + right handle engines" :
            _channels == 1 ? "one engine (default locality)" : "none, this pad gets no rumble",
            where.count ? [where.allObjects componentsJoinedByString:@","].UTF8String : "none");
    return _channels > 0;
}

/* A failed engine or player set-up. The pad's haptics service
 * (gamecontrollerd) can refuse one attempt and take a later one, so this
 * backs off (2, 4, 8, then 15 s) instead of giving up at once. Two failures
 * in a row before either handle ever played switch the pad to one engine
 * (default locality); RUMBLE_GIVE_UP in a row leave it without rumble for
 * the session. */
- (void)fail:(const char *)what error:(NSError *)error
{
    NSError *under = error.userInfo[NSUnderlyingErrorKey];
    char detail[192] = "";
    double wait;

    _failures++;
    wait = _failures >= 4 ? 15.0 : (double)(1u << _failures);
    _retryAt = CFAbsoluteTimeGetCurrent() + wait;
    if (under)
        snprintf(detail, sizeof(detail), ", underlying %s %ld", under.domain.UTF8String, (long)under.code);
    if (_logged++ < 8)
        fprintf(stderr, "[hidpad-out] ml2107 slot %d haptics %s failed (%u in a row): %s [%s %ld%s]%s\n",
                _slot, what, _failures, error ? error.localizedDescription.UTF8String : "no detail",
                error ? error.domain.UTF8String : "-", error ? (long)error.code : 0L, detail,
                _failures < RUMBLE_GIVE_UP ? "; trying again later" : "");
    if (_channels == 2 && _failures == 2 && !_player[0] && !_player[1]) {
        _channels = 1;
        _want[0] = fmaxf(_want[0], _want[1]);
        _want[1] = 0;
        fprintf(stderr, "[hidpad-out] ml2107 slot %d haptics: the per-handle engines keep failing; "
                "one engine (default locality) from now on\n", _slot);
    }
    if (_failures == RUMBLE_GIVE_UP)
        fprintf(stderr, "[hidpad-out] ml2107 slot %d haptics: %u failures in a row, no rumble on this pad "
                "for this session\n", _slot, _failures);
}

- (void)engineLost:(int)i engine:(CHHapticEngine *)engine reason:(long)reason
{
    if (!engine || _engine[i] != engine) return;
    if (_losses++ < 4)
        fprintf(stderr, "[hidpad-out] ml2107 slot %d haptic engine %d %s (%ld); restarting on demand\n",
                _slot, i, reason < 0 ? "reset" : "stopped", reason);
    _engine[i] = nil;
    _player[i] = nil;
    _playing[i] = NO;
    _sent[i] = -1;
    /* A pad that keeps dropping its engine: leave it alone. iOS stops the engines
     * when the app goes to the background or audio is interrupted; those do not count. */
    if (reason != CHHapticEngineStoppedReasonApplicationSuspended
        && reason != CHHapticEngineStoppedReasonAudioSessionInterrupt && ++_strikes > 20)
        _failures = RUMBLE_GIVE_UP;
    if (g_active) [self push];
}

/* haptic-guard: a CoreHaptics call on handle i raised (MadeiraHapticTry); forget its engine and player as engineLost:
 * does, without the restart (the caller goes on) and without counting a strike. */
- (void)dropEngine:(int)i
{
    CHHapticEngine *engine = _engine[i];
    _engine[i] = nil;   // before stopping: its stoppedHandler then finds nothing to restart
    _player[i] = nil;
    _playing[i] = NO;
    _sent[i] = -1;
    if (engine) MadeiraHapticTry(^{ [engine stopWithCompletionHandler:nil]; });
}

- (id<CHHapticPatternPlayer>)playerFor:(int)i
{
    if (_player[i]) return _player[i];
    if (_failures >= RUMBLE_GIVE_UP || CFAbsoluteTimeGetCurrent() < _retryAt) return nil;
    GCDeviceHaptics *haptics = _controller.haptics;
    if (!haptics) return nil;
    GCHapticsLocality where = _channels == 2 ? (i == 0 ? GCHapticsLocalityLeftHandle : GCHapticsLocalityRightHandle)
                                             : GCHapticsLocalityDefault;
    CHHapticEngine *engine = [haptics createEngineWithLocality:where];
    if (!engine) {
        [self fail:"createEngineWithLocality" error:nil];
        return nil;
    }
    engine.playsHapticsOnly = YES;
    __weak MadeiraRumble *weakSelf = self;
    __weak CHHapticEngine *weakEngine = engine;
    engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf engineLost:i engine:weakEngine reason:(long)reason];
        });
    };
    engine.resetHandler = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf engineLost:i engine:weakEngine reason:-1];
        });
    };
    __block NSError *error = nil;
    __block BOOL engineStarted = NO;
    if (!MadeiraHapticTry(^{ NSError *e = nil; engineStarted = [engine startAndReturnError:&e]; error = e; }) || !engineStarted) {
        [self fail:"engine start" error:error];
        return nil;
    }
    // One long continuous event at full strength; the intensity control
    // (0..1, a multiplier) follows the motor. Low sharpness for the large
    // motor, higher for the small one.
    float sharpness = _channels == 2 ? (i == 0 ? 0.2f : 0.6f) : 0.4f;
    NSArray<CHHapticEventParameter *> *parameters = @[
        [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f],
        [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:sharpness],
    ];
    CHHapticEvent *event = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                         parameters:parameters
                                                       relativeTime:0
                                                           duration:30.0];
    NSError *patternError = nil;
    CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[event] parameters:@[] error:&patternError];
    error = patternError;
    // A PLAIN player only, on this fresh engine. Game controllers refuse the
    // advanced one with "Couldn't communicate with a helper application"
    // (Apple developer forums thread 773615: the engine's connection to
    // com.apple.GameController.gamecontrollerd.haptics breaks, a plain
    // CHHapticPatternPlayer works). Asking for the advanced player first broke
    // the engine for the plain one too: on a DualSense in God of War the plain
    // player then failed with the same error on both handles and the pad never
    // rumbled. The plain player takes the same intensity control; push
    // restarts it before the 30 s event ends.
    __block id<CHHapticPatternPlayer> player = nil;
    if (pattern) MadeiraHapticTry(^{ NSError *e = nil; player = [engine createPlayerWithPattern:pattern error:&e]; error = e; });
    if (!player) {
        MadeiraHapticTry(^{ [engine stopWithCompletionHandler:nil]; });
        [self fail:"pattern player" error:error];
        return nil;
    }
    if (_logged++ < 8)
        fprintf(stderr, "[hidpad-out] ml2107 slot %d haptics ready on %s%s\n", _slot, where.UTF8String,
                _failures ? " after failed attempts" : "");
    _failures = 0;
    _engine[i] = engine;
    _player[i] = player;
    _playing[i] = NO;
    _sent[i] = -1;
    return player;
}

/* NO: the call raised (MadeiraHapticTry); the caller drops the handle's engine. */
- (BOOL)sendLevel:(float)level to:(id<CHHapticPatternPlayer>)player
{
    CHHapticDynamicParameter *intensity =
        [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                                                        value:level
                                                 relativeTime:0];
    return MadeiraHapticTry(^{ [player sendParameters:@[intensity] atTime:CHHapticTimeImmediate error:nil]; });
}

/* (hunt-pad-output) push runs only when the game changes a level, so a steady one needs this to be started again. */
- (void)renewLater:(int)i
{
    if (!hunt_pad_output_on()) return;
    CFAbsoluteTime started = _startedAt[i];
    __weak MadeiraRumble *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 26 * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        MadeiraRumble *rumble = weakSelf;
        if (rumble && rumble->_playing[i] && rumble->_startedAt[i] == started) [rumble push];
    });
}

- (void)push
{
    for (int i = 0; i < 2; i++) {
        float level = g_active ? _want[i] : 0;
        if (level < 0.5f / 255.0f) {
            id<CHHapticPatternPlayer> playing = _playing[i] ? _player[i] : nil;
            if (playing && !MadeiraHapticTry(^{ [playing stopAtTime:CHHapticTimeImmediate error:nil]; })) [self dropEngine:i];
            _playing[i] = NO;
            _sent[i] = 0;
            continue;
        }
        id<CHHapticPatternPlayer> player = [self playerFor:i];
        if (!player) continue;
        // A plain player does not loop: start it again well before its 30 s event ends.
        if (_playing[i] && CFAbsoluteTimeGetCurrent() - _startedAt[i] > 25.0) {
            if (!MadeiraHapticTry(^{ [player stopAtTime:CHHapticTimeImmediate error:nil]; })) {
                [self dropEngine:i];
                continue;
            }
            _playing[i] = NO;
        }
        if (!_playing[i]) {
            __block NSError *error = nil;
            __block BOOL started = NO;
            if (![self sendLevel:level to:player]) {
                [self dropEngine:i];
                continue;
            }
            if (!MadeiraHapticTry(^{ NSError *e = nil; started = [player startAtTime:CHHapticTimeImmediate error:&e]; error = e; }) || !started) {
                // Drop this handle's engine: the next try (after the back-off)
                // builds a fresh one instead of starting a dead player again.
                CHHapticEngine *engine = _engine[i];
                _engine[i] = nil;   // before stopping: its stoppedHandler then finds nothing to restart
                _player[i] = nil;
                MadeiraHapticTry(^{ [engine stopWithCompletionHandler:nil]; });
                [self fail:"player start" error:error];
                continue;
            }
            _playing[i] = YES;
            _startedAt[i] = CFAbsoluteTimeGetCurrent();
            [self renewLater:i];   // (hunt-pad-output)
            if (![self sendLevel:level to:player]) {
                [self dropEngine:i];
                continue;
            }
        } else if (level != _sent[i]) {
            if (![self sendLevel:level to:player]) {
                [self dropEngine:i];
                continue;
            }
        }
        _sent[i] = level;
    }
}

- (void)setLow:(float)low high:(float)high
{
    if (![self lookUpChannels]) return;
    if (_channels == 2) {
        _want[0] = low;
        _want[1] = high;
    } else {
        _want[0] = fmaxf(low, high);
        _want[1] = 0;
    }
    [self push];
}

- (void)stop
{
    for (int i = 0; i < 2; i++) {
        id<CHHapticPatternPlayer> playing = _playing[i] ? _player[i] : nil;
        if (playing && !MadeiraHapticTry(^{ [playing stopAtTime:CHHapticTimeImmediate error:nil]; })) [self dropEngine:i];
        _playing[i] = NO;
        _sent[i] = -1;
    }
}

- (void)teardown
{
    [self stop];
    for (int i = 0; i < 2; i++) {
        CHHapticEngine *engine = _engine[i];
        _engine[i] = nil;           // before stopping: its stoppedHandler then finds nothing to restart
        _player[i] = nil;
        if (engine) MadeiraHapticTry(^{ [engine stopWithCompletionHandler:nil]; });
    }
}
@end

// ------------------------------------------------------------- the state

static GCController *g_slot[PAD_SLOTS];
static MadeiraRumble *g_rumble[PAD_SLOTS];
static int g_pad_to_phone = -1;                 // pad-rumble-auto: player 1's rumble plays on the phone (-1: not decided yet)
static struct winios_hidpad_output g_applied;   // the HID output last applied to slot 0
static int g_applied_valid;                     // 0: apply everything again next pass
static int g_triggers_set;                      // a trigger mode other than off is on the pad
static atomic_flag g_scheduled = ATOMIC_FLAG_INIT;

/* The writers' hook (WiniosGamepad.c): any thread, often the wineserver's. */
static void pad_output_notify(void)
{
    if (atomic_flag_test_and_set(&g_scheduled)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_flag_clear(&g_scheduled);
        pad_output_apply();
    });
}

static const char *trigger_kind_name(int kind)
{
    switch (kind) {
    case WINIOS_TRIGGER_OFF: return "off";
    case WINIOS_TRIGGER_FEEDBACK: return "feedback";
    case WINIOS_TRIGGER_WEAPON: return "weapon";
    case WINIOS_TRIGGER_VIBRATION: return "vibration";
    case WINIOS_TRIGGER_FEEDBACK_ZONES: return "feedback-zones";
    case WINIOS_TRIGGER_VIBRATION_ZONES: return "vibration-zones";
    }
    return "keep";
}

static void apply_trigger(GCDualSenseAdaptiveTrigger *trigger, const struct winios_trigger_plan *p, const char *name)
{
    MadeiraTriggerPositions zones;
    const char *how = "";

    memcpy(zones.values, p->zones, sizeof(zones.values));
    switch (p->kind) {
    case WINIOS_TRIGGER_KEEP:
        return;
    case WINIOS_TRIGGER_OFF:
        [trigger setModeOff];
        break;
    case WINIOS_TRIGGER_FEEDBACK:
        [trigger setModeFeedbackWithStartPosition:p->start resistiveStrength:p->strength];
        break;
    case WINIOS_TRIGGER_WEAPON:
        [trigger setModeWeaponWithStartPosition:p->start endPosition:p->end resistiveStrength:p->strength];
        break;
    case WINIOS_TRIGGER_VIBRATION:
        [trigger setModeVibrationWithStartPosition:p->start amplitude:p->amplitude frequency:p->frequency];
        break;
    case WINIOS_TRIGGER_FEEDBACK_ZONES: {
        SEL sel = NSSelectorFromString(@"setModeFeedbackWithResistiveStrengths:");
        if ([trigger respondsToSelector:sel]) {
            ((void (*)(id, SEL, MadeiraTriggerPositions))objc_msgSend)(trigger, sel, zones);
        } else {
            [trigger setModeFeedbackWithStartPosition:p->start resistiveStrength:p->strength];
            how = " (positional mode unavailable: single strength)";
        }
        break;
    }
    case WINIOS_TRIGGER_VIBRATION_ZONES: {
        SEL sel = NSSelectorFromString(@"setModeVibrationWithAmplitudes:frequency:");
        if ([trigger respondsToSelector:sel]) {
            ((void (*)(id, SEL, MadeiraTriggerPositions, float))objc_msgSend)(trigger, sel, zones, p->frequency);
        } else {
            [trigger setModeVibrationWithStartPosition:p->start amplitude:p->amplitude frequency:p->frequency];
            how = " (positional mode unavailable: single amplitude)";
        }
        break;
    }
    }
    g_triggers_set |= p->kind != WINIOS_TRIGGER_OFF;
    if (g_logged_trigger++ < 2 * PAD_LOG_LIMIT)
        fprintf(stderr, "[hidpad-out] ml2107 %s: sony %s (%#x) -> %s start %.2f end %.2f strength %.2f "
                "amplitude %.2f frequency %.2f%s\n", name, winios_trigger_mode_name(p->mode), p->mode,
                trigger_kind_name(p->kind), p->start, p->end, p->strength, p->amplitude, p->frequency, how);
}

static GCDualSenseGamepad *dualsense_of(GCController *controller)
{
    GCExtendedGamepad *pad = controller.extendedGamepad;
    return [pad isKindOfClass:[GCDualSenseGamepad class]] ? (GCDualSenseGamepad *)pad : nil;
}

static void triggers_off(GCController *controller)
{
    GCDualSenseGamepad *ds = dualsense_of(controller);
    if (!ds || !g_triggers_set) return;
    [ds.leftTrigger setModeOff];
    [ds.rightTrigger setModeOff];
    g_triggers_set = 0;
}

/* The virtual DualSense's lightbar, LEDs and trigger effects on player 1's pad. */
static void apply_hid(GCController *controller, const struct winios_hidpad_output *out)
{
    GCDualSenseGamepad *ds = dualsense_of(controller);
    const struct winios_hidpad_output *was = g_applied_valid ? &g_applied : NULL;
    unsigned int reduction = out->power_valid ? out->power_reduction & 7 : 0;
    unsigned int was_reduction = was && was->power_valid ? was->power_reduction & 7 : 0;
    int t;

    for (t = 0; t < 2 && ds; t++) {
        struct winios_trigger_plan plan;
        if (!out->trigger_valid[t]) continue;
        if (was && was->trigger_valid[t] && !memcmp(was->trigger[t], out->trigger[t], 11) && was_reduction == reduction)
            continue;
        winios_trigger_plan_from_effect(out->trigger[t], reduction, &plan);
        apply_trigger(t ? ds.rightTrigger : ds.leftTrigger, &plan, t ? "R2" : "L2");
    }
    if (out->lightbar_valid && controller.light &&
        (!was || !was->lightbar_valid || was->red != out->red || was->green != out->green || was->blue != out->blue)) {
        controller.light.color = [[GCColor alloc] initWithRed:out->red / 255.0f
                                                        green:out->green / 255.0f
                                                         blue:out->blue / 255.0f];
        if (g_logged_light++ < PAD_LOG_LIMIT)
            fprintf(stderr, "[hidpad-out] ml2107 lightbar %02x%02x%02x\n", out->red, out->green, out->blue);
    }
    if (out->player_leds_valid && (!was || !was->player_leds_valid || was->player_leds != out->player_leds)) {
        int index = winios_player_index_from_leds(out->player_leds);
        controller.playerIndex = index < 0 ? GCControllerPlayerIndexUnset : (GCControllerPlayerIndex)index;
        if (g_logged_index++ < PAD_LOG_LIMIT)
            fprintf(stderr, "[hidpad-out] ml2107 player LEDs %02x -> playerIndex %d\n", out->player_leds, index + 1);
    }
    if (out->mute_led_valid && (!was || !was->mute_led_valid || was->mute_led != out->mute_led) &&
        g_logged_mic++ < 2)
        fprintf(stderr, "[hidpad-out] ml2107 mic LED %u asked for: GameController has no API for it\n", out->mute_led);
    g_applied = *out;
    g_applied_valid = 1;
}

// -------------------------------------------------- phone-rumble

/* phone-rumble: with no controller connected, player 1's rumble plays on the iPhone itself, so touch controls shake too.
 * An iPad has no such motor and stays still. One haptic engine, made at the first rumble and dropped when iOS stops it.
 * Off: env.MADEIRA_PHONE_RUMBLE = 0. The idea is from BCD (thebcd69/bcd-games); written for Madeira 2026-12-24. */
static CHHapticEngine *g_phone_engine;
static id<CHHapticPatternPlayer> g_phone_player;
static BOOL g_phone_playing;
static float g_phone_sent = -1;
static unsigned int g_phone_failures, g_phone_logged;
static unsigned long g_phone_round;     // a newer start or stop makes an older renewal do nothing

static BOOL phone_rumble_on(void)
{
    static int has_motor = -1;
    const char *e = getenv("MADEIRA_PHONE_RUMBLE");   // read per change: the game's own lines are exported at its start
    if (e && !strcmp(e, "0")) return NO;
    if (has_motor < 0) has_motor = CHHapticEngine.capabilitiesForHardware.supportsHaptics;
    return has_motor && g_phone_failures < RUMBLE_GIVE_UP;
}

/* CoreHaptics can raise on an engine iOS has just stopped; this path is new, so it is always caught. */
static BOOL phone_try(void (NS_NOESCAPE ^call)(void))
{
    @try { call(); return YES; } @catch (NSException *e) { return NO; }
}

static void phone_drop(void)
{
    CHHapticEngine *engine = g_phone_engine;
    g_phone_engine = nil;
    g_phone_player = nil;
    g_phone_playing = NO;
    g_phone_sent = -1;
    g_phone_round++;
    if (engine) phone_try(^{ [engine stopWithCompletionHandler:nil]; });
}

static void phone_failed(const char *what)
{
    g_phone_failures++;
    if (g_phone_logged++ < PAD_LOG_LIMIT)
        fprintf(stderr, "[phone-rumble] %s failed (%u)\n", what, g_phone_failures);
    phone_drop();
}

static void phone_stop(void)
{
    if (g_phone_playing) phone_try(^{ [g_phone_player stopAtTime:CHHapticTimeImmediate error:nil]; });
    g_phone_playing = NO;
    g_phone_sent = -1;
    g_phone_round++;
}

static BOOL phone_make(void)
{
    __block CHHapticEngine *engine = nil;
    __block id<CHHapticPatternPlayer> player = nil;
    __weak CHHapticEngine *weak;
    CHHapticEvent *event;
    CHHapticPattern *pattern;

    if (g_phone_player) return YES;
    phone_try(^{ engine = [[CHHapticEngine alloc] initAndReturnError:nil]; });
    if (!engine) { phone_failed("engine"); return NO; }
    engine.playsHapticsOnly = YES;
    weak = engine;
    engine.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (weak && g_phone_engine == weak) phone_drop(); });
    };
    engine.resetHandler = ^{
        dispatch_async(dispatch_get_main_queue(), ^{ if (weak && g_phone_engine == weak) phone_drop(); });
    };
    event = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                          parameters:@[
        [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f],
        [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.4f],
    ]
                                        relativeTime:0
                                            duration:30.0];
    pattern = [[CHHapticPattern alloc] initWithEvents:@[event] parameters:@[] error:nil];
    phone_try(^{ if ([engine startAndReturnError:nil] && pattern) player = [engine createPlayerWithPattern:pattern error:nil]; });
    g_phone_engine = engine;
    if (!player) { phone_failed("player"); return NO; }
    g_phone_player = player;
    if (g_phone_logged++ < PAD_LOG_LIMIT) fprintf(stderr, "[phone-rumble] the phone itself rumbles\n");
    return YES;
}

static BOOL phone_level(float level)
{
    CHHapticDynamicParameter *p =
        [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                                                        value:level
                                                 relativeTime:0];
    return phone_try(^{ [g_phone_player sendParameters:@[p] atTime:CHHapticTimeImmediate error:nil]; });
}

static void phone_push(float low, float high)
{
    float level = fmaxf(low, high);
    __block BOOL ok = NO;
    unsigned long round;

    if (level <= 0 || !phone_rumble_on()) { phone_stop(); return; }
    if (g_phone_playing && level == g_phone_sent) return;
    if (!phone_make()) return;
    if (!g_phone_playing) {
        if (!phone_try(^{ ok = [g_phone_player startAtTime:CHHapticTimeImmediate error:nil]; }) || !ok) {
            phone_failed("start");
            return;
        }
        g_phone_playing = YES;
        g_phone_failures = 0;
        round = ++g_phone_round;
        // The event lasts 30 s: a rumble that holds is started again before that.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            float held = g_phone_sent;
            if (round != g_phone_round || !g_phone_playing || !g_active) return;
            phone_stop();
            phone_push(held, held);
        });
    }
    if (!phone_level(level)) { phone_failed("level"); return; }
    g_phone_sent = level;
}

// ----------------------------------------------- pad-rumble-auto

/* pad-rumble-auto: with a controller connected, player 1's rumble goes to the iPhone when the controller cannot rumble:
 * iOS reports no haptics for it, or it is a model known to have none (Winios/WiniosPadRumble.h).
 * env.MADEIRA_FORCE_PHONE_RUMBLE = 1 always uses the iPhone, 0 always the controller (Settings, Pointer and touch).
 * On an iPad, which has no motor, the controller keeps it. Off: env.MADEIRA_PAD_RUMBLE_AUTO = 0.
 * The choice to use the iPhone and its config line are from sinesterrr's fork (github.com/sinesterrr/Madeira);
 * written for Madeira 2026-12-27. */
/* pad-rumble-ask: the player's own answer for this controller (PadRumbleAsk in ControllersSettings.swift):
 * 1 it shook, 0 it did not, -1 not asked. */
static int pad_rumble_felt(GCController *controller)
{
    NSDictionary *felt = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"madeira.padRumbleFelt"];
    NSNumber *answer = felt[[NSString stringWithFormat:@"%@|%@", controller.vendorName ?: @"", controller.productCategory ?: @""]];
    return [answer isKindOfClass:[NSNumber class]] ? answer.boolValue : -1;
}

static BOOL pad_rumble_to_phone(GCController *controller, const char **why)
{
    const char *forced = getenv("MADEIRA_FORCE_PHONE_RUMBLE"), *automatic = getenv("MADEIRA_PAD_RUMBLE_AUTO");
    *why = "this device has no motor";
    if (!phone_rumble_on()) return NO;
    *why = "chosen in Settings or the config";
    if (forced && !strcmp(forced, "1")) return YES;
    if (forced && !strcmp(forced, "0")) return NO;
    *why = "automatic is off";
    if (automatic && !strcmp(automatic, "0")) return NO;
    *why = "iOS reports no haptics for it";
    if (!controller.haptics) return YES;
    *why = "the player's answer";
    int felt = pad_rumble_felt(controller);
    if (felt >= 0) return !felt;
    *why = "this model does not rumble on iOS";
    if (winios_pad_name_without_rumble(controller.vendorName.UTF8String)) return YES;
    *why = "iOS reports haptics for it";
    return NO;
}

/* Decided at the first rumble, when the game's own config lines are in the environment. */
static BOOL pad_rumble_routed(float level)
{
    const char *why;
    if (g_pad_to_phone < 0) {
        if (level <= 0) return NO;
        g_pad_to_phone = pad_rumble_to_phone(g_slot[0], &why);
        fprintf(stderr, "[pad-rumble] player 1 \"%s\" (%s): rumble on the %s, %s\n",
                g_slot[0].vendorName.UTF8String ?: "no name", g_slot[0].productCategory.UTF8String ?: "no kind",
                g_pad_to_phone ? "iPhone" : "controller", why);
        if (g_pad_to_phone) [g_rumble[0] stop];
    }
    return g_pad_to_phone;
}

static void pad_output_apply(void)
{
    struct winios_hidpad_output out;
    unsigned int reduction;
    int i;

    if (!g_active || (!g_xinput && !g_hid)) return;
    memset(&out, 0, sizeof(out));
    if (g_hid) winios_hidpad_get_output(0, &out);
    reduction = out.power_valid ? (out.power_reduction >> 4) & 7 : 0;

    for (i = 0; i < PAD_SLOTS; i++) {
        struct winios_gamepad_vibration motors;
        float low = 0, high = 0;
        if (!g_rumble[i] && (i || g_slot[0])) continue;   // phone-rumble: slot 0 without a pad is the phone
        if (g_xinput && winios_gamepad_get_vibration(i, &motors)) {
            low = winios_xinput_level(motors.left);
            high = winios_xinput_level(motors.right);
        }
        if (g_hid && i == 0 && out.rumble_valid) {
            low = fmaxf(low, winios_rumble_level(out.rumble_left, reduction));
            high = fmaxf(high, winios_rumble_level(out.rumble_right, reduction));
        }
        if ((low > 0 || high > 0) && g_logged_rumble++ < PAD_LOG_LIMIT)
            fprintf(stderr, "[hidpad-out] ml2107 slot %d rumble low %.2f high %.2f\n", i, low, high);
        if (g_rumble[i] && (i || !pad_rumble_routed(fmaxf(low, high)))) [g_rumble[i] setLow:low high:high];
        else phone_push(low, high);
    }
    if (g_hid && g_slot[0]) apply_hid(g_slot[0], &out);

    if (++g_passes == g_next_tally) {
        fprintf(stderr, "[hidpad-out] ml2107 %u passes applied (rumble lines %u, trigger modes %u, lightbar %u, "
                "player LEDs %u)\n", g_passes, g_logged_rumble, g_logged_trigger, g_logged_light, g_logged_index);
        g_next_tally = g_next_tally < 100000000u ? g_next_tally * 10 : ~0u;
    }
}

// --------------------------------------------------------- entry points

void madeira_pad_output_configure(int xinput, int hid)
{
    on_main(^{
        int i;
        g_xinput = !!xinput;
        g_hid = !!hid;
        g_applied_valid = 0;
        winios_gamepad_set_rumble_caps(g_xinput);
        winios_pad_output_set_notify(g_xinput || g_hid ? pad_output_notify : NULL);
        fprintf(stderr, "[hidpad-out] ml2106 session output: xinput-rumble=%d hid=%d\n", g_xinput, g_hid);
        g_phone_failures = 0;
        g_pad_to_phone = -1;        // this session's config decides again
        if (!g_xinput && !g_hid) {
            for (i = 0; i < PAD_SLOTS; i++) [g_rumble[i] stop];
            phone_drop();
        }
        pad_output_apply();
    });
}

void madeira_pad_output_set_slot(int slot, GCController *controller)
{
    on_main(^{
        if (slot < 0 || slot >= PAD_SLOTS || g_slot[slot] == controller) return;
        [g_rumble[slot] teardown];
        g_rumble[slot] = nil;
        if (slot == 0 && g_slot[0] && hunt_pad_output_on()) triggers_off(g_slot[0]);   // (hunt-pad-output) it may stay on as another player
        g_slot[slot] = controller;
        if (controller && slot == 0) phone_drop();   // phone-rumble: the pad takes over
        if (slot == 0) g_pad_to_phone = -1;          // pad-rumble-auto: another controller, another answer
        if (controller) g_rumble[slot] = [[MadeiraRumble alloc] initWithController:controller slot:slot];
        if (slot == 0) {
            g_applied_valid = 0;    // a new player 1 gets the whole state
            g_triggers_set = 0;
        }
        pad_output_apply();
    });
}

void madeira_pad_output_try(void)
{
    on_main(^{
        GCController *controller = g_slot[0];
        if (!g_active || !g_rumble[0]) return;
        [g_rumble[0] setLow:1 high:1];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
            if (g_slot[0] == controller) [g_rumble[0] setLow:0 high:0];
        });
    });
}

void madeira_pad_output_set_active(int active)
{
    on_main(^{
        int i;
        if (g_active == !!active) return;
        g_active = !!active;
        if (g_active) {
            g_applied_valid = 0;
            pad_output_apply();
            return;
        }
        for (i = 0; i < PAD_SLOTS; i++) [g_rumble[i] stop];
        phone_drop();
        if (g_hid && g_slot[0]) triggers_off(g_slot[0]);
    });
}

/* The game session is over (a normal exit, or a crash that came back to the
 * library): nothing is left to send rumble, so every motor stops, the trigger
 * effects go off, and the stored XInput motor speeds go to 0 so the next session
 * does not start with the dead game's last value. Without this a crashed game
 * leaves its last XInputSetState/DualSense report playing (the 30 s plain
 * players are restarted every 25 s while the level stays up). Off: env.MADEIRA_PAD_OUTPUT_END = 0. */
void madeira_pad_output_session_end(void)
{
    on_main(^{
        int i;
        for (i = 0; i < PAD_SLOTS; i++) {
            winios_gamepad_set_vibration(i, 0, 0);
            [g_rumble[i] stop];
        }
        phone_drop();
        if (g_slot[0] && g_triggers_set) triggers_off(g_slot[0]);
        g_triggers_set = 0;
        fprintf(stderr, "[hidpad-out] ml2108 session end: rumble and trigger effects stopped\n");
    });
}
