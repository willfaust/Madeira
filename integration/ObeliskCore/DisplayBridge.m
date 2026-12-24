// SPDX-License-Identifier: GPL-3.0-or-later
// Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
#import "ObeliskCore.h"
#import "WsdServer.h"
#include <errno.h>
#include <math.h>
#include <pthread.h>

int md_obelisk_display_start(const char *directory, int width, int height) {
    if (!pthread_main_np() || !directory || !*directory ||
        width < 320 || width > 3840 || height < 240 || height > 2160) return -EINVAL;
    return wsd_ios_start(directory, width, height);
}

void *md_obelisk_display_layer(void) { return (__bridge void *)wsd_ios_layer(); }

void md_obelisk_display_touch(int phase, double x, double y) {
    if (pthread_main_np() && phase >= 0 && phase <= 2 && isfinite(x) && isfinite(y)) wsd_ios_touch(phase, x, y);
}

void md_obelisk_display_right_click(double x, double y) {
    if (pthread_main_np() && isfinite(x) && isfinite(y)) wsd_ios_right_click(x, y);
}

void md_obelisk_display_scroll(int phase, double x, double y, double dx, double dy) {
    if (pthread_main_np() && phase >= 0 && phase <= 2 && isfinite(x) && isfinite(y) && isfinite(dx) && isfinite(dy))
        wsd_ios_scroll(phase, x, y, dx, dy);
}

void md_obelisk_display_type(uint32_t code, int shift, const char *text) {
    if (pthread_main_np()) wsd_ios_type(code, shift != 0, text);
}

void md_obelisk_display_key(uint32_t code, int down, uint32_t modifiers) {
    if (pthread_main_np()) wsd_ios_key(code, down != 0, modifiers);
}

void md_obelisk_display_release_keys(void) { if (pthread_main_np()) wsd_ios_release_keys(); }

void md_obelisk_display_stats(uint32_t *windows, uint32_t *presents, uint32_t *buffers) {
    wsd_ios_stats(windows, presents, buffers);
}

uint64_t md_obelisk_display_take_max_frame_ns(void) { return wsd_ios_take_max_frame_ns(); }

uint64_t md_obelisk_display_shown_frames(void) { return wsd_ios_shown_frame_count(); }
unsigned md_obelisk_display_copy_frame_times(double *ms, unsigned capacity, unsigned window_ms, double *since_ms) {
    return wsd_ios_copy_frame_times(ms, capacity, window_ms, since_ms);
}
void md_obelisk_display_pointer(double x, double y, uint32_t flags, uint32_t data) {
    if (pthread_main_np() && isfinite(x) && isfinite(y)) wsd_ios_pointer(x, y, flags, data);
}

uint64_t md_obelisk_display_rendered_frames(void) { return wsd_ios_rendered_frame_count(); }
