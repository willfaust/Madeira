// The app's side of a channel file (channel_file.h). GPL-3.0-or-later WITH the
// Madeira Converter Exception, version 1; see LICENSE-EXCEPTION.md.
#include "channel_file.h"
#include <time.h>
#include <unistd.h>

// (DXMT's shared events, kept in the file for the guest to read: dxmt/src/winemetal/wasm/wmt_app.c)
int32_t wmt_app_serve(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap);
void wmt_board_drop(uint8_t *base);

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

void channel_serve(uint8_t *base, channel_handler h, volatile int *run, uint32_t last) {
    volatile uint32_t *req_seq = (volatile uint32_t *)(base + 64), *req_len = (volatile uint32_t *)(base + 68);
    volatile uint32_t *resp_seq = (volatile uint32_t *)(base + 128);
    volatile int32_t *resp_len = (volatile int32_t *)(base + 132);
    uint64_t done = now_ns();
    unsigned n = 0;
    while (__atomic_load_n(run, __ATOMIC_RELAXED)) {
        uint32_t s = __atomic_load_n(req_seq, __ATOMIC_ACQUIRE);
        if (s == last) {
            // (a game's requests come tens of microseconds apart: spin 30 us
            // after the last, no longer, or every channel's thread heats the
            // phone; then look every 20 us for 2 ms, every 100 us for 50 ms,
            // every 1 ms after that)
            if ((++n & 63) || now_ns() - done < 30000) continue;
            uint64_t idle = now_ns() - done;
            usleep(idle < 2000000 ? 20 : idle < 50000000 ? 100 : 1000);
            continue;
        }
        *resp_len = h(base + 4096, *req_len, base + 4096 + CHANNEL_REQ_MAX, CHANNEL_RESP_MAX);
        __atomic_store_n(resp_seq, s, __ATOMIC_RELEASE);
        last = s;
        done = now_ns();
    }
    if (h == wmt_app_serve) wmt_board_drop(base);
}
