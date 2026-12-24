// SPDX-License-Identifier: GPL-3.0-or-later
// Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Experimental diagnostic ABI with basic WSD display/input. Game/store handoffs
 * and full telemetry are not connected. One backend per app process lifetime. */
#define MD_OBELISK_API __attribute__((visibility("default")))
MD_OBELISK_API uint32_t md_obelisk_abi_version(void);
MD_OBELISK_API const char *md_obelisk_arena_open(void *rx, size_t size, char *details, size_t capacity);
MD_OBELISK_API size_t md_obelisk_arena_used(void);
MD_OBELISK_API int md_obelisk_jit_probe(void *rx, void *rw);
typedef void (*md_obelisk_done_fn)(void *context, int status);
MD_OBELISK_API int md_obelisk_run(const char *rootfs, const char *log_path,
                   const char *const *argv, int swap_mb,
                   md_obelisk_done_fn done, void *context);

/* Display and input calls belong on the main thread. The returned layer is
 * borrowed and stays owned by the server until process exit. */
MD_OBELISK_API int md_obelisk_display_start(const char *directory, int width, int height);
MD_OBELISK_API void *md_obelisk_display_layer(void);
MD_OBELISK_API void md_obelisk_display_touch(int phase, double x, double y);
MD_OBELISK_API void md_obelisk_display_right_click(double x, double y);
MD_OBELISK_API void md_obelisk_display_scroll(int phase, double x, double y, double dx, double dy);
MD_OBELISK_API void md_obelisk_display_type(uint32_t code, int shift, const char *text);
MD_OBELISK_API void md_obelisk_display_key(uint32_t code, int down, uint32_t modifiers);
MD_OBELISK_API void md_obelisk_display_release_keys(void);
/* WSD protocol counters, not visible-frame FPS. */
MD_OBELISK_API void md_obelisk_display_stats(uint32_t *windows, uint32_t *presents, uint32_t *buffers);
/* Longest interval between two presented WSD frames since the last call, in ns. */
MD_OBELISK_API uint64_t md_obelisk_display_take_max_frame_ns(void);

/* ABI 3: game route (ADR-0036). Call before md_obelisk_run, on the main thread for the
 * servers. directory is the private socket directory mounted at /run/obelisk. */
/* Neptune vtest server (guest Mesa -> DXMT native). dxmt is the DXMTNative framework binary.
 * Returns 0, -EALREADY if already running, -ENOTSUP if built without rendering. */
MD_OBELISK_API int md_obelisk_render_start(const char *directory, const char *dxmt);
/* Gamepad server (GameController -> guest input.sock). */
MD_OBELISK_API int md_obelisk_input_start(const char *directory);
MD_OBELISK_API void md_obelisk_metal_counters_install(void);
MD_OBELISK_API void md_obelisk_metal_counters(uint64_t *libraries, uint64_t *pipelines);
/* Largest FEX code buffer in the arena (0: FEX's own ceiling). */
MD_OBELISK_API void md_obelisk_set_code_cache_max(size_t bytes);
/* Called before the engine forces an exit (JIT arena exhausted). */
MD_OBELISK_API void md_obelisk_set_exit_cleanup(void (*fn)(void));
/* Stage name and ProcessInfo.ThermalState, repeated in each 1 Hz engine report. */
MD_OBELISK_API void md_obelisk_set_stage(const char *name);
MD_OBELISK_API void md_obelisk_set_thermal(int state);

/* ABI 4: Madeira owns collection/merging; never run two GCController collectors. */
MD_OBELISK_API int md_obelisk_input_use_host_state(void);
MD_OBELISK_API void md_obelisk_input_set_host_state(int slot, int connected, uint16_t buttons, uint8_t lt, uint8_t rt,
                                                    int16_t lx, int16_t ly, int16_t rx, int16_t ry);
MD_OBELISK_API uint64_t md_obelisk_display_shown_frames(void);
/* ABI 5: new Neptune overlay content confirmed on screen (not launcher GDI). */
MD_OBELISK_API uint64_t md_obelisk_display_rendered_frames(void);
MD_OBELISK_API unsigned md_obelisk_display_copy_frame_times(double *, unsigned, unsigned, double *);
MD_OBELISK_API void md_obelisk_display_pointer(double x, double y, uint32_t flags, uint32_t data);


#ifdef __cplusplus
}
#endif
