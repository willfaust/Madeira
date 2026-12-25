// The app's side of a channel file (kernel/linux/web/chan_file.js says how it
// is laid out). GPL-3.0-or-later WITH the Madeira Converter Exception, version
// 1; see LICENSE-EXCEPTION.md.
#pragma once
#include <stdint.h>

enum { CHANNEL_REQ_MAX = 32 << 20, CHANNEL_RESP_MAX = 32 << 20 };
enum { CHANNEL_FILE_SIZE = 4096 + CHANNEL_REQ_MAX + CHANNEL_RESP_MAX };

// Answers a request: the response's length, or -errno (Linux's).
typedef int32_t (*channel_handler)(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap);

// Serves the file mapped at base until *run is 0: spins while requests come,
// checks less and less often when none do.
// The file is ready for the page once its word at 136 is 1, which the caller
// sets; requests before `last` (the word at 64) were there already.
void channel_serve(uint8_t *base, channel_handler h, volatile int *run, uint32_t last);
