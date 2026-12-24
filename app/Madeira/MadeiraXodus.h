// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// Xodus (Xbox PC / Microsoft Store auth, library, MSIXVC download/extraction,
// and embedded xodus-service IPC) for iOS: build/xodus-ios, linked as
// libmadeira_xodus.a. Keep in step with build/xodus-ios/src/lib.rs.

#ifndef MADEIRA_XODUS_H
#define MADEIRA_XODUS_H

#include <stddef.h>
#include <stdint.h>

/// Progress callback for madeira_xodus_install_game.
/// `status` is valid only for the duration of the call.
typedef void (*MadeiraXodusProgressCallback)(void *context,
                                             uint64_t done_bytes,
                                             uint64_t total_bytes,
                                             const char *status);

/// Initializes the Xodus runtime, token store (under `home_dir`), device
/// credentials, and embedded xodus-service Unix socket (`<runtime_dir>/xodus.sock`).
/// Returns 0 on success, or non-zero with `*error` set (free with madeira_xodus_string_free).
int32_t madeira_xodus_init(const char *home_dir,
                           const char *runtime_dir,
                           char **error);

/// Returns 1 if a signed-in Xbox/MSA user token is stored, 0 otherwise.
int32_t madeira_xodus_is_signed_in(void);

/// Returns the localhost TCP port of the embedded Xodus token bridge (or 0 if unavailable).
uint16_t madeira_xodus_tcp_port(void);

/// Per-run key the token bridge requires on every request (NULL if unavailable).
/// Free with madeira_xodus_string_free.
char *madeira_xodus_ipc_key(void);

/// Returns JSON `{"puid":"...","username":"..."}` for the signed-in account,
/// or NULL if not signed in. Free with madeira_xodus_string_free.
char *madeira_xodus_account_json(void);

/// Clears the stored Xbox/MSA user tokens.
void madeira_xodus_sign_out(void);

/// Returns the Microsoft InlineLogin.srf URL for `market` (e.g. "en-US").
/// Free with madeira_xodus_string_free.
char *madeira_xodus_login_url(const char *market);

/// Exchanges the `ServerData` (`DAProperty`) JSON from InlineLogin.srf.
/// Returns:
///   0 = signed in (user & tokens saved)
///   1 = inline auth required (`*inline_auth_url` set; navigate WebView there)
///  -1 = error (`*error` set)
/// Free `*inline_auth_url` and `*error` with madeira_xodus_string_free.
int32_t madeira_xodus_exchange_da_token(const char *da_json,
                                        int32_t finish,
                                        char **inline_auth_url,
                                        char **error);

/// Fetches the signed-in account's Xbox PC library (owned + Game Pass PC titles)
/// as a JSON array of objects:
/// `[{"productId":"...","title":"...","cover":"...","wide":"...","isGamePass":false}]`.
/// Returns 0 on success, non-zero with `*error` set on failure.
/// Free `*out_json` and `*error` with madeira_xodus_string_free.
int32_t madeira_xodus_fetch_library(const char *market,
                                    char **out_json,
                                    char **error);

/// Downloads, decrypts, and extracts the Windows.Desktop MSIXVC package for
/// `product_id` into `destination`.
/// `cancel_flag` may be NULL or point to an atomic/volatile int32 (non-zero cancels).
/// On success returns 0 and sets `*out_manifest_json` to
/// `{"title":"...","launchExe":"...","installBytes":123}`.
/// Free `*out_manifest_json` and `*error` with madeira_xodus_string_free.
int32_t madeira_xodus_install_game(const char *product_id,
                                   const char *destination,
                                   const char *market,
                                   MadeiraXodusProgressCallback progress,
                                   void *context,
                                   const volatile int32_t *cancel_flag,
                                   char **out_manifest_json,
                                   char **error);

/// xbox-launch-unlock (after the Xodus project's `run`, GPL-3.0; camhawk).
/// Files the package keeps encrypted on disk stay encrypted after install, as
/// `<name>.xodusenc`, listed in `<game_dir>/.xodus-keep-encrypted.json`.
/// Before a launch: fetches the game's licence through the signed-in Xbox
/// account and decrypts each such file to `<name>` beside it, listed in
/// `<game_dir>/.xodus-unlocked`. No licence = -1 with `*error` set, nothing left
/// unlocked. A folder with nothing kept encrypted returns 0. Blocks: call off
/// the main thread.
int32_t madeira_xodus_prepare_launch(const char *game_dir,
                                     const char *market,
                                     char **error);

/// After the session, and at app start for each installed Xbox game: deletes
/// the unlocked copies (only files with a `.xodusenc` sibling). Idempotent.
/// Returns the number removed, or -1 with `*error` set.
int32_t madeira_xodus_finish_launch(const char *game_dir, char **error);

/// Frees any string returned by `madeira_xodus_*`.
void madeira_xodus_string_free(char *s);

#endif
