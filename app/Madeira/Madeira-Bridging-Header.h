#import "JITAllocator.h"
#import "FEXBridge.h"
#import "WineServerBridge.h"
#import "WineProcessBridge.h"
#import "IOSDisplayShim.h"
#import "Winios/Winios.h"
#import "Winios/WiniosCursor.h"
#import "MemoryHostTest.h"
// ml2106: rumble / DualSense output to the physical pad (PadOutput.m)
#import "PadOutput.h"
#include "Winios/WiniosPadRumble.h"
// Steam content decoders (liblzma shim, zstd decoder, zip chunks), used by the owned library's downloads.
#import "SwiftSteam/lzma_shim.h"
// itch.io .7z downloads (ItchArchive.swift): a streaming 7z reader over liblzma and zlib.
#import "SwiftItch/itch_7z.h"
// wcp-import: .wcp (xz tar) unpack and DLL kind (SwiftWCP/wcp_untar.c).
#import "SwiftWCP/wcp_untar.h"
// On-device remote pairing for Built-in StikJIT (build/rppairing-ios, JITPairing.swift).
#import "MadeiraRPPairing.h"
// Xbox / Xodus auth, library, and MSIXVC downloader (build/xodus-ios, XboxLibrary.swift).
#import "MadeiraXodus.h"
// madeira-bcd: the bundled prefix template, read by the Dock's Reset (DockReset.swift).
#include "PrefixExtractor.h"
#include "MadeiraTsoProbe.h"
#include "CabinetReader.h"
#include "ScreenEffectsEngine.h"
#include "VideoFrames.h"
#include "TouchSlide.h"

// Wine file-based logging (server_ios.c)
void wine_log_set_file(const char *path);

// (game-child-exit) The child-process table as text (build/ntdll-unix/process_ios.c): one line per
// process, tab-separated; LogTrail.gameChildEnd reads the ended ones for the [game-end] line.
int madeira_child_report(char *buf, int len);
// respawn-guard (process_ios.c): the image a self-respawn loop was stopped for this session, "" when none.
int madeira_respawn_guard_image(char *buf, int len);
void madeira_respawn_guard_reset(void);

// UI log callback (wine_log_ios.c) — forwards C logs to Swift UI
typedef void (*wine_ui_log_callback_t)(const char *message);
void wine_set_ui_log_callback(wine_ui_log_callback_t cb);

// Madeira in the background (audio_null_ios.c, BackgroundRun.swift): keep the
// RemoteIO endpoint running with no client (keepalive), render silence (mute),
// or stop it so iOS can suspend Madeira (halt). Returns 1 when it runs.
int madeira_audio_background(int keepalive, int mute, int halt);
// Start the endpoint again after an audio interruption ended.
void madeira_audio_resume_after_interruption(void);
// The audio session of a game that may use the microphone (WineProcessBridge.m); 0: not this game, set your own.
int madeira_mic_category(int mix);
// Restart a running endpoint that rendered nothing since the last call (1 = restarted).
int madeira_audio_check(void);
// CPU cap while Madeira runs in the background (Winios/BackgroundCPUCap.c):
// percent of one core, 0 = off (returns once every held thread runs again).
void madeira_bg_cpu_cap(int percent);
void madeira_bg_cpu_stats(double *cpu_s, double *wall_s, double *held_s);
// Metal command buffers off the main thread wait while Madeira is inactive
// (Winios/MetalBackgroundGate.m). Returns the number of classes wrapped.
int madeira_metal_gate_install(void);
void madeira_metal_gate_skip_system(int on);

// DXMT present counter (winemetal_unix.c) — for SwiftUI FPS overlay
#include <stdint.h>
uint64_t madeira_get_present_count(void);
// pause-game: hold the game at its next picture / open again; threads waiting there (winemetal_unix.c).
void madeira_game_pause_set(int on);
int madeira_game_pause_waiting(void);
// The game's sound clock stands still while paused (audio_null_ios.c).
void madeira_audio_set_paused(int paused);
// DXMT presents plus OpenGL presents (Winios/WiniosGL.m)
uint64_t madeira_frame_count(void);
// madeira_frame_count without the frames hidden desktop windows present (Winios.m): the FPS readouts
uint64_t madeira_shown_frame_count(void);
// Frame intervals (µs, oldest first) of the last window_ms, for the overlay's graph and 1% figures (Winios.m)
int madeira_frame_times_us(uint32_t *out, int max, uint32_t window_ms, uint32_t *since_last_us);
// ml1174: GPU busy time for the performance overlay (winemetal_unix.c). While
// enabled, each committed command buffer adds its GPU time (union) on completion.
void madeira_gpu_meter_enable(int on);
/// ml2021: swap tier figures for the performance overlay (virtual_ios.c): file-backed MB,
/// MB served from the donor pool, the pool's registered size, takes the guard refused.
void madeira_swap_overlay_stats(unsigned long long *file_mb, unsigned long long *donor_mb, unsigned long long *donor_pool_mb,
                                unsigned long long *donor_guarded);
/// swap-disk-overlay: MB the swap file really occupies on storage (st_blocks), 0 with the tier off (virtual_ios.c).
unsigned long long madeira_swap_disk_mb(void);
double madeira_gpu_meter_busy_seconds(void);
uint64_t madeira_gpu_meter_cmdbufs(void);
// (gpu-meter-vk) The same figure for every way a game draws: DXMT and Direct3D 12 (winemetal's meter above), or
// MoltenVK and KosmicKrisp (Winios/MetalBackgroundGate.m). Main thread; read the seconds first, then the count.
void madeira_gpu_total_enable(int on);
double madeira_gpu_total_busy_seconds(void);
uint64_t madeira_gpu_total_cmdbufs(void);
// ml1098: capture the next N frames: the D3D12 runtime, or DXMT for Direct3D 9-11 (dx11-capture, winemetal_unix.c)
void madeira_capture_request(int frames);
// capture-dx12-note: 1 while a Direct3D 9, 10, 11 or 12 game is drawing, the kinds that can be captured (winemetal_unix.c)
int madeira_capture_ready(void);
// ml1133: ECO switch (ntdll unix sync.c). 1 = every guest thread drops to a
// low QoS class (efficiency cores, lower clocks) to save the SoC burst budget.
void madeira_set_eco(int on);
int madeira_get_eco(void);
// (heat-hold) Seconds iOS has kept the fast cores back under load: withheld, or pinned at their lowest clock
// (server_ios.c, from the [xp] sampler). 0 when it does not, or when the sampler is off.
int madeira_cpu_clamped_seconds(void);
// ml1136: live GPU encoder-sync mode (winemetal_unix.c): 1, 5, 6; 7 = mode 0 (no fences).
// The D3D12 runtime applies it at the next Present, for lists that start after that.
void madeira_set_fence_mode(int mode);

// DXMT vsync-lock toggle (winemetal_unix.c) — 1 = pace presents to 60
// via afterMinimumDuration, 0 = free-run to display max (120 ProMotion,
// requires CADisableMinimumFrameDurationOnPhone in Info.plist).
// Read per present; safe to flip live mid-game.
void madeira_set_vsync_locked(int locked);
int madeira_get_vsync_locked(void);
// (lossless-scaling, winemetal_unix.c) Frames shown per game frame while Lossless Scaling adds some (1 = none): the FPS limit counts
// every one. And MetalFX frame generation's live switch: 1, 0, or -1 for "as the game started".
void madeira_lsfg_set_shown(int frames_per_game_frame);
int madeira_fgl_set(int on);

// ml1050: what the PANEL can do and what we asked it for, published from
// Swift (only UIKit knows) so the native [frame] line can print the
// quantisation grid every present snaps to. panel_hz = the display's own
// maximum, intent_hz = the CADisplayLink rate currently requested (0 = no
// intent armed). Both are diagnostics; nothing branches on them.
// Defined by DXMT from willfaust/dxmt#1 on; IOSDisplayShim.m carries a weak
// no-op fallback, so the app links and runs against main's DXMT too.
void madeira_set_display_max_fps(int panel_hz, int intent_hz);
// 1 when DXMT's own madeira_set_display_max_fps (and with it the 30 FPS cap,
// vsync mode 3) is linked; valid after the first madeira_set_display_max_fps call.
int madeira_dxmt_has_display_pacing(void);
// 1 when DXMT has the 40 FPS cap (vsync mode 4). Defined by DXMT; IOSDisplayShim.m
// carries a weak fallback that returns 0, so the app links against a DXMT without it.
int madeira_dxmt_has_40_cap(void);

/* ml526: startup phase timeline (Winios.m) */
void winios_phase(const char *name);

/* madeira-d3d12: M1 shader-converter canary, compiled into libdxmt.
 * Returns the number of failed checks; 0 means the gate passed. Output goes to
 * stderr, which is already captured into madeira-log.txt. */
int madeira_d3d12_canary_run(const char *fixture_dir, const char *dylib_path,
                             void (*sink)(const char *));
/* Same run, but also writes the full per-check transcript to log_path, which is
 * how the in-app detail is captured: stderr is not redirected into
 * madeira-log.txt until later in startup. */
int madeira_d3d12_canary_run_log(const char *fixture_dir, const char *dylib_path,
                                 void (*sink)(const char *), const char *log_path,
                                 const char *build_id);

/* PhonePointer.m: opt-in iPhone pointer experiments (env.MADEIRA_PHONE_HOVER,
 * env.MADEIRA_PHONE_IPAD_IDIOM). Setup runs in MadeiraApp.init; the status says
 * what was applied, for the [hwinput] log. */
void madeira_phone_pointer_setup(void);
const char *madeira_phone_pointer_status(void);

/* DonorPool.m: donated regions mapped together for Wine Linux's swap tier (LKD_SWAP_DONOR).
 * Returns the bytes mapped at *base, or 0. Blocks up to ~15 s. */
unsigned long long ObeliskLinuxDonorStart(long megabytes, unsigned long long *base);
