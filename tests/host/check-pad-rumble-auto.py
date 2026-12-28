#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""pad-rumble-auto: where player 1's rumble plays, the controller or the iPhone.

PadOutput.m's own pad_output_apply and routing are cut from the source and compiled as Objective-C (clang, GCC's libobjc)
with stand-ins for the controller, its motors and the iPhone's motor. A host without them runs nothing and says so."""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

app = Path(__file__).resolve().parents[2] / 'app/Madeira'
src = (app / 'PadOutput.m').read_text()


def cut(start):
    if start not in src:
        return ''       # the source without the fix: the checks below then fail
    i = src.index(start)
    return src[i:src.index('\n}\n', i) + 3]


header = app / 'Winios/WiniosPadRumble.h'
apply = cut('static void pad_output_apply(void)\n{').replace('    if (++g_passes == g_next_tally) {', '    if (0) {')
code = ('#include "%s"\n' % header if header.exists() else 'static int winios_pad_name_without_rumble(const char *n) { return 0; }\n') + r'''
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <objc/objc.h>
#include <objc/runtime.h>
#define nil ((id)0)
#define PAD_SLOTS 4
#define PAD_LOG_LIMIT 8
__attribute__((objc_root_class)) @interface NSObject { Class isa; }
+ (id)alloc;
@end
@implementation NSObject
+ (id)alloc { return class_createInstance(self, 0); }
@end
@interface Text : NSObject { @public const char *s; }
@property (readonly) const char *UTF8String;
@end
@implementation Text
- (const char *)UTF8String { return s; }
@end
@interface GCController : NSObject { @public Text *name; id motors; }
@property (readonly) Text *vendorName, *productCategory;
@property (readonly) id haptics;
@end
@implementation GCController
- (Text *)vendorName { return name; }
- (Text *)productCategory { return name; }
- (id)haptics { return motors; }
@end
@interface MadeiraRumble : NSObject { @public float level; }
- (void)setLow:(float)low high:(float)high;
- (void)stop;
@end
@implementation MadeiraRumble
- (void)setLow:(float)low high:(float)high { level = fmaxf(low, high); }
- (void)stop { level = 0; }
@end
struct winios_hidpad_output { int power_valid, power_reduction, rumble_valid, rumble_left, rumble_right; };
struct winios_gamepad_vibration { int left, right; };
static int g_xinput = 1, g_hid, g_active = 1, g_pad_to_phone = -1;
static unsigned int g_passes, g_next_tally, g_logged_rumble, g_logged_trigger, g_logged_light, g_logged_index;
static GCController *g_slot[PAD_SLOTS];
static MadeiraRumble *g_rumble[PAD_SLOTS];
static int iphone = 1, game[PAD_SLOTS];
static float phone;
static BOOL phone_rumble_on(void) { return iphone; }
static void phone_push(float low, float high) { phone = iphone ? fmaxf(low, high) : 0; }
static int winios_gamepad_get_vibration(int i, struct winios_gamepad_vibration *m) { m->left = m->right = game[i]; return 1; }
static float winios_xinput_level(int v) { return v / 100.0f; }
static float winios_rumble_level(int v, unsigned int r) { return v / 100.0f; }
static void winios_hidpad_get_output(int i, struct winios_hidpad_output *o) {}
static void apply_hid(GCController *c, const struct winios_hidpad_output *o) {}
static int felt = -1;     /* the player's answer (pad-rumble-ask), read from the settings in the app */
static int pad_rumble_felt(GCController *c) { return felt; }
''' + cut('static BOOL pad_rumble_to_phone(') + cut('static BOOL pad_rumble_routed(') + apply + r'''
static int failures;
static void check(int ok, const char *what) { printf("%s %s\n", ok ? "PASS" : "FAIL", what); if (!ok) failures++; }
/* A game shakes player 1's controller `name`: 'p' the pad shook, 'i' the iPhone, '-' neither, 'b' both. */
static char shakes(const char *name, int motors)
{
    GCController *c = [GCController alloc];
    float pad, hand;
    c->name = [Text alloc]; c->name->s = name; c->motors = motors ? c : nil;
    g_slot[0] = c; g_rumble[0] = [MadeiraRumble alloc]; g_pad_to_phone = -1;
    game[0] = 0; pad_output_apply();
    game[0] = 80; pad_output_apply(); pad = g_rumble[0]->level; hand = phone;
    game[0] = 0; pad_output_apply();
    if (g_rumble[0]->level || phone) return '!';     /* something still shakes */
    return pad > 0 ? (hand > 0 ? 'b' : 'p') : (hand > 0 ? 'i' : '-');
}
int main(void)
{
    static const char *const with[] = { "Xbox Wireless Controller", "Controller", "DUALSHOCK 4 Wireless Controller", "DualSense Wireless Controller",
        "Pro Controller", "GameSir-G8+", "Razer Kishi V3 Pro", "Razer Kishi V2 Pro", "" };
    static const char *const without[] = { "Backbone One", "Backbone Pro", "Razer Kishi", "Razer Kishi V2", "Razer Kishi Ultra", "Razer Kishi V3 Pro XL",
        "Nimbus+", "GameSir X5 Lite", "MCON" };
    char what[160];
    unsigned int i;
    for (i = 0; i < sizeof(with) / sizeof(*with); i++) { snprintf(what, sizeof(what), "\"%s\": the controller", with[i]); check(shakes(with[i], 1) == 'p', what); }
    for (i = 0; i < sizeof(without) / sizeof(*without); i++) { snprintf(what, sizeof(what), "\"%s\": the iPhone", without[i]); check(shakes(without[i], 1) == 'i', what); }
    check(shakes("Anything", 0) == 'i', "iOS reports no haptics: the iPhone");
    check(shakes(NULL, 1) == 'p', "a controller without a name: the controller");
    iphone = 0; check(shakes("Backbone One", 1) == 'p', "an iPad has no motor: the controller, as before"); iphone = 1;
    felt = 0; check(shakes("DUALSHOCK 4 Wireless Controller", 1) == 'i', "the player felt nothing: the iPhone");
    felt = 1; check(shakes("Backbone One", 1) == 'p', "the player felt it: the controller, whatever the list says");
    felt = 0; setenv("MADEIRA_FORCE_PHONE_RUMBLE", "0", 1);
    check(shakes("Controller", 1) == 'p', "the choice in Settings wins over the answer"); felt = -1;
    setenv("MADEIRA_FORCE_PHONE_RUMBLE", "1", 1);
    check(shakes("DUALSHOCK 4 Wireless Controller", 1) == 'i', "iPhone chosen: the iPhone (a pad that passes for a DualShock 4)");
    g_slot[1] = g_slot[0]; g_rumble[1] = [MadeiraRumble alloc]; game[1] = 50; pad_output_apply();
    check(g_rumble[1]->level == 0.5f, "iPhone chosen: player 2 keeps their controller's own rumble");
    setenv("MADEIRA_FORCE_PHONE_RUMBLE", "0", 1);
    check(shakes("Backbone One", 1) == 'p', "Controller chosen: the controller");
    unsetenv("MADEIRA_FORCE_PHONE_RUMBLE");
    setenv("MADEIRA_PAD_RUMBLE_AUTO", "0", 1);
    check(shakes("Backbone One", 1) == 'p', "switched off: the controller, as before");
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
with tempfile.TemporaryDirectory(prefix='madeira-rumble-') as tmp:
    m, exe = Path(tmp) / 'check.m', Path(tmp) / 'check'
    m.write_text(code)
    subprocess.run([clang, '-w', '-fobjc-runtime=gcc', '-fconstant-string-class=NSObject', '-idirafter', inc,
                    str(m), lib, '-lm', '-o', str(exe)], check=True)
    sys.exit(subprocess.run([str(exe)], timeout=30).returncode)
