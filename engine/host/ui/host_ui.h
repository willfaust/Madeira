// The guest's windows, cursor and input, on the app's side. GPL-3.0-or-later
// WITH the Madeira Converter Exception, version 1; see LICENSE-EXCEPTION.md.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Channel handlers (engine/host/channel). ui: what Wine's display driver says
// (dlls/win32u/wasmdrv.c, through kernel/linux/web/kworker_web.js): given to
// the compositor in app/Madeira/Winios. input: waits for something to happen,
// a while at most, and answers with it (kernel/linux/web/input_web.js).
int32_t madeira_ui_call(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap);
int32_t madeira_input_call(const uint8_t *req, uint32_t len, uint8_t *resp, uint32_t cap);

// Something is in the queue (Winios.m) or a controller changed (WiniosGamepad.c).
void madeira_input_wake(void);
// A session starts: no windows, no programs, every controller told anew.
void madeira_ui_reset(void);

#ifdef __cplusplus
}
#endif
