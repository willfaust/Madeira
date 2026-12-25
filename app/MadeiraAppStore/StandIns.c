// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// The C side of StandIns.swift: what the shared code calls and this target doesn't have.

#include <stdlib.h>
#include <string.h>
#include "MadeiraXodus.h"

// The Xbox library (build/xodus-ios isn't linked; EngineDefaults turns the library off).
static int32_t none(char **error) {
    if (error) *error = strdup("This version of Madeira has no Xbox library.");
    return -1;
}
int32_t madeira_xodus_init(const char *home, const char *runtime, char **error) { return none(error); }
int32_t madeira_xodus_is_signed_in(void) { return 0; }
uint16_t madeira_xodus_tcp_port(void) { return 0; }
char *madeira_xodus_ipc_key(void) { return NULL; }
char *madeira_xodus_account_json(void) { return NULL; }
void madeira_xodus_sign_out(void) {}
char *madeira_xodus_login_url(const char *market) { return NULL; }
int32_t madeira_xodus_exchange_da_token(const char *json, int32_t finish, char **url, char **error) { return none(error); }
int32_t madeira_xodus_fetch_library(const char *market, char **json, char **error) { return none(error); }
int32_t madeira_xodus_install_game(const char *product, const char *destination, const char *market, MadeiraXodusProgressCallback progress,
                                   void *context, const volatile int32_t *cancel, char **manifest, char **error) { return none(error); }
int32_t madeira_xodus_prepare_launch(const char *dir, const char *market, char **error) { return none(error); }
int32_t madeira_xodus_finish_launch(const char *dir, char **error) { return 0; }
void madeira_xodus_string_free(char *s) { free(s); }

// Pause (EngineDefaults turns it off): this engine's DXMT doesn't have it yet.
void madeira_game_pause_set(int on) {}
int madeira_game_pause_waiting(void) { return 0; }
void madeira_audio_set_paused(int paused) {}
