// The guest's windows, cursor and input (host_ui.h). GPL-3.0-or-later WITH the
// Madeira Converter Exception, version 1; see LICENSE-EXCEPTION.md.
//
// Winios.m composes the windows and queues input; it was written against a
// Wine driver in this process, which it calls through the winios_drv_*
// functions. Those are here: what they ask goes to the guest as events.
#import <Foundation/Foundation.h>
#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include "host_ui.h"
#include "../audio/host_audio.h"
#include "WiniosCursor.h"
#include "WiniosGamepad.h"

typedef void *HWND;
extern void winios_window_frame(HWND hwnd, int x, int y, int w, int h, int visible, int cx, int cy, int cw, int ch);
extern void winios_window_visibility(HWND hwnd, int visible);
extern void winios_window_geometry(HWND hwnd, int x, int y, int w, int h, int cx, int cy, int cw, int ch);
extern int winios_surface_present(HWND hwnd, int dx, int dy, int dw, int dh, int sw, int sh, int stride, const void *bits, unsigned int alpha_mask);
extern void winios_cursor_set(unsigned int id, int w, int h, int hot_x, int hot_y, const void *bgra);
extern void winios_cursor_show(int show);
extern void winios_pDestroyWindow(HWND hwnd);
extern BOOL winios_pProcessEvents(uint32_t mask);
extern void winios_display_mode_changed(int w, int h);

enum { UI_PRESENT = 1, UI_FRAME, UI_DESTROY, UI_VISIBLE, UI_GEOMETRY, UI_CURSOR, UI_CURSOR_POS, UI_PROCESS, UI_SCREEN, UI_RUMBLE, UI_AUDIO };

// --- windows ---

// A window's picture, whole: the guest sends what changed, and the compositor takes all of it.
typedef struct { int w, h; uint8_t *bits; int x0, y0, x1, y1; } Surface;
static NSMutableDictionary<NSNumber *, NSValue *> *surfaces;
static NSMutableDictionary<NSNumber *, NSString *> *programs; // Windows pid -> its executable, lower case
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static __thread struct { HWND hwnd; unsigned pid, style; int top; } framing; // (the window winios_window_frame is being told of)

static BOOL desktop_session(void) {
    const char *d = getenv("MADEIRA_DESKTOP");
    return d && *d == '1';
}
static BOOL direct_cursor(void) {
    return (!desktop_session() || winios_mouse_routing_enabled()) && winios_direct_cursor_wanted();
}

static void drop_surface(NSNumber *key) {
    Surface *s = surfaces[key].pointerValue;
    if (!s) return;
    free(s->bits);
    free(s);
    [surfaces removeObjectForKey:key];
}

static void present(HWND hwnd, const int32_t *f, const uint8_t *px, uint32_t n) {
    int x = f[1], y = f[2], w = f[3], h = f[4], sw = f[5], sh = f[6], last = f[7];
    if (w <= 0 || h <= 0 || x < 0 || y < 0 || sw <= 0 || sh <= 0 || sw > 16384 || sh > 16384 || x + w > sw || y + h > sh || (uint64_t)w * h * 4 > n) return;
    NSNumber *key = @((uintptr_t)hwnd);
    pthread_mutex_lock(&lock);
    if (!surfaces) surfaces = [NSMutableDictionary new];
    Surface *s = surfaces[key].pointerValue;
    if (!s || s->w != sw || s->h != sh) {
        drop_surface(key);
        s = calloc(1, sizeof *s);
        s->bits = calloc((size_t)sw * sh, 4);
        s->w = sw;
        s->h = sh;
        s->x0 = sw;
        s->y0 = sh;
        surfaces[key] = [NSValue valueWithPointer:s];
    }
    for (int r = 0; s->bits && r < h; r++) memcpy(s->bits + ((size_t)(y + r) * sw + x) * 4, px + (size_t)r * w * 4, (size_t)w * 4);
    if (x < s->x0) s->x0 = x;
    if (y < s->y0) s->y0 = y;
    if (x + w > s->x1) s->x1 = x + w;
    if (y + h > s->y1) s->y1 = y + h;
    if (last && s->bits) {
        winios_surface_present(hwnd, s->x0, s->y0, s->x1 - s->x0, s->y1 - s->y0, sw, sh, sw * 4, s->bits, 0);
        s->x0 = sw; s->y0 = sh; s->x1 = s->y1 = 0;
    }
    pthread_mutex_unlock(&lock);
}

static void process(unsigned pid, const uint8_t *path, uint32_t n) {
    NSString *s = [[NSString alloc] initWithBytes:path length:n encoding:NSUTF8StringEncoding];
    if (!s) return;
    if ([s hasPrefix:@"\\??\\"]) s = [s substringFromIndex:4];
    pthread_mutex_lock(&lock);
    if (!programs) programs = [NSMutableDictionary new];
    programs[@(pid)] = s.lowercaseString;
    pthread_mutex_unlock(&lock);
}

int32_t madeira_ui_call(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap) {
    if (len < 32) return -EINVAL;
    uint32_t op;
    memcpy(&op, req, 4);
    // (up to 17 fields, then bytes)
    int32_t f[17] = {0};
    uint32_t n = len - 32;
    memcpy(f, req + 32, n < sizeof f ? n : sizeof f);
    HWND hwnd = (HWND)(uintptr_t)(uint32_t)f[0];
    @autoreleasepool {
        switch (op) {
        case UI_PRESENT:
            if (n >= 32) present(hwnd, f, req + 64, n - 32);
            break;
        case UI_FRAME:
            // hwnd; visible rect; client rect; visible; swp flags; insert after; pid; style; root; depth
            framing.hwnd = hwnd;
            framing.pid = (unsigned)f[12];
            framing.style = (unsigned)f[13];
            framing.top = f[15] == 0;
            winios_window_frame(hwnd, f[1], f[2], f[3], f[4], f[9], f[5], f[6], f[7], f[8]);
            framing.hwnd = NULL;
            break;
        case UI_GEOMETRY: winios_window_geometry(hwnd, f[1], f[2], f[3], f[4], f[5], f[6], f[7], f[8]); break;
        case UI_VISIBLE: winios_window_visibility(hwnd, f[1]); break;
        case UI_DESTROY:
            winios_pDestroyWindow(hwnd);
            pthread_mutex_lock(&lock);
            drop_surface(@((uintptr_t)hwnd));
            pthread_mutex_unlock(&lock);
            break;
        case UI_CURSOR: { // id, w, h, hot x, hot y, shown; BGRA
            BOOL direct = direct_cursor() && !desktop_session();
            if (!direct && !desktop_session()) break; // (the finger is the pointer: nothing draws one)
            (direct ? winios_direct_cursor_show : winios_cursor_show)(f[5]);
            if (f[5] && f[1] > 0 && f[2] > 0 && n >= 24 + (uint64_t)f[1] * f[2] * 4)
                (direct ? winios_direct_cursor_set : winios_cursor_set)((unsigned)f[0], f[1], f[2], f[3], f[4], req + 56);
            break;
        }
        case UI_CURSOR_POS: if (direct_cursor()) winios_direct_cursor_pos(f[0], f[1]); break;
        case UI_PROCESS: if (n >= 8 && f[1] >= 0 && (uint32_t)f[1] <= n - 8) process((unsigned)f[0], req + 40, (uint32_t)f[1]); break;
        case UI_SCREEN: if (f[0] > 0 && f[1] > 0) winios_display_mode_changed(f[0], f[1]); break;
        case UI_RUMBLE: winios_gamepad_set_vibration(f[0], (uint16_t)f[1], (uint16_t)f[2]); break;
        case UI_AUDIO: if (n >= 16) madeira_audio_write(f[0], f[1], f[2], f[3], req + 48, n - 16); break; // stream, format, channels, rate; the sound
        default: return -ENOSYS;
        }
    }
    return 0;
}

// --- input ---

typedef struct { uint32_t type; int32_t x, y; uint32_t flags, data; } Event; // (wasmdrv.c struct wasm_input)
enum { EV_MOUSE, EV_KEY, EV_TEXT, EV_CLOSE, EV_FOREGROUND, EV_RESTORE, EV_SIZE };
typedef struct { // (kernel/linux/syscalls.js pad)
    uint32_t packet, connected;
    uint16_t buttons;
    uint8_t left_trigger, right_trigger;
    int16_t lx, ly, rx, ry;
    uint8_t battery_type, battery_level;
    uint16_t rumble;
} Pad;
_Static_assert(sizeof(Event) == 20 && sizeof(Pad) == 24, "as the guest has them");

#define MAX_EVENTS 512
static struct { Event ev[MAX_EVENTS]; unsigned n; pthread_mutex_t lock; } out = { .lock = PTHREAD_MUTEX_INITIALIZER };
static Pad told[WINIOS_GAMEPAD_MAX];
static BOOL tell_pads = YES;
static pthread_mutex_t wake_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wake = PTHREAD_COND_INITIALIZER;
static unsigned wakes;

void madeira_input_wake(void) {
    pthread_mutex_lock(&wake_lock);
    wakes++;
    pthread_cond_signal(&wake);
    pthread_mutex_unlock(&wake_lock);
}
static void event(uint32_t type, int32_t x, int32_t y, uint32_t flags, uint32_t data) {
    pthread_mutex_lock(&out.lock);
    if (out.n < MAX_EVENTS) out.ev[out.n++] = (Event){ type, x, y, flags, data };
    pthread_mutex_unlock(&out.lock);
}

void winios_drv_post_mouse(int x, int y, unsigned int flags, unsigned int data, void *hwnd) { event(EV_MOUSE, x, y, flags, data); }
void winios_drv_post_key(unsigned short vk, unsigned int flags) { event(EV_KEY, vk, 0, flags, 0); }
void winios_drv_post_text(unsigned int scalar, unsigned short vk, int shift) { event(EV_TEXT, (int32_t)scalar, vk, shift != 0, 0); }
int winios_drv_post_restore(HWND hwnd) { event(EV_RESTORE, (int32_t)(uintptr_t)hwnd, 0, 0, 0); madeira_input_wake(); return 1; }
int winios_drv_foreground_if_owner(HWND hwnd) { event(EV_FOREGROUND, (int32_t)(uintptr_t)hwnd, 0, 0, 0); return 1; }
int winios_drv_close_desktop_if_owner(void) { event(EV_CLOSE, 0, 0, 0, 0); return 1; }
int winios_drv_size_game_window(void *hwnd, int width, int height) { event(EV_SIZE, (int32_t)(uintptr_t)hwnd, width, 0, (uint32_t)height); return 1; }
int winios_drv_census_owner(HWND hwnd, unsigned int *pid, unsigned int *style) {
    *pid = *style = 0;
    if (framing.hwnd != hwnd || !framing.top) return 0;
    *pid = framing.pid;
    *style = framing.style;
    return 1;
}
int winios_drv_process_image(unsigned int pid, char *image, unsigned int size) {
    if (!image || !size) return 0;
    image[0] = 0;
    pthread_mutex_lock(&lock);
    NSString *s = programs[@(pid)];
    pthread_mutex_unlock(&lock);
    for (NSUInteger i = 0; i < s.length && i + 1 < size; i++) {
        unichar c = [s characterAtIndex:i];
        image[i] = c >= 32 && c < 127 ? (char)c : '?';
        image[i + 1] = 0;
    }
    return image[0] != 0;
}

static unsigned pads_changed(Pad now[WINIOS_GAMEPAD_MAX]) {
    unsigned changed = 0;
    for (int i = 0; i < WINIOS_GAMEPAD_MAX; i++) {
        struct winios_gamepad g;
        struct winios_gamepad_battery b;
        memset(&now[i], 0, sizeof now[i]);
        if (winios_gamepad_get_state(i, &g)) {
            now[i] = (Pad){ g.packet, 1, g.buttons, g.left_trigger, g.right_trigger, g.lx, g.ly, g.rx, g.ry, WINIOS_BATTERY_TYPE_UNKNOWN, WINIOS_BATTERY_LEVEL_FULL, 0 };
            if (winios_gamepad_get_battery(i, &b)) { now[i].battery_type = b.type; now[i].battery_level = b.level; }
            now[i].rumble = (uint16_t)winios_gamepad_rumble_caps();
        }
        if (tell_pads || memcmp(&now[i], &told[i], sizeof told[i])) changed |= 1u << i;
    }
    return changed;
}

int32_t madeira_input_call(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap) {
    Pad now[WINIOS_GAMEPAD_MAX];
    if (cap < 8 + sizeof out.ev + sizeof now) return -EINVAL;
    for (int round = 0;; round++) {
        pthread_mutex_lock(&wake_lock);
        unsigned seen = wakes;
        pthread_mutex_unlock(&wake_lock);
        @autoreleasepool { winios_pProcessEvents(0); } // (its queue, through the functions above)
        unsigned changed = pads_changed(now);
        pthread_mutex_lock(&out.lock);
        uint32_t head[2] = { out.n, changed };
        memcpy(resp + 8, out.ev, out.n * sizeof(Event));
        out.n = 0;
        pthread_mutex_unlock(&out.lock);
        if (head[0] || changed || round == 25) {
            uint32_t at = 8 + head[0] * (uint32_t)sizeof(Event);
            for (int i = 0; i < WINIOS_GAMEPAD_MAX; i++) if (changed >> i & 1) { memcpy(resp + at, &now[i], sizeof(Pad)); at += sizeof(Pad); }
            memcpy(told, now, sizeof told);
            tell_pads = NO;
            memcpy(resp, head, 8);
            return (int32_t)at;
        }
        // (10 ms at most: pasted text comes out of the queue at a pace, with nobody to signal it)
        struct timespec until;
        clock_gettime(CLOCK_REALTIME, &until);
        until.tv_nsec += 10 * 1000000;
        if (until.tv_nsec >= 1000000000) { until.tv_nsec -= 1000000000; until.tv_sec++; }
        pthread_mutex_lock(&wake_lock);
        while (wakes == seen && !pthread_cond_timedwait(&wake, &wake_lock, &until)) { }
        pthread_mutex_unlock(&wake_lock);
    }
}

void madeira_ui_reset(void) {
    pthread_mutex_lock(&lock);
    for (NSNumber *key in surfaces.allKeys) drop_surface(key);
    [programs removeAllObjects];
    pthread_mutex_unlock(&lock);
    pthread_mutex_lock(&out.lock);
    out.n = 0;
    tell_pads = YES;
    pthread_mutex_unlock(&out.lock);
}
