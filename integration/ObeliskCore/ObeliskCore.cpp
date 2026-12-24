// SPDX-License-Identifier: GPL-3.0-or-later
// Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
#include "ObeliskCore.h"
#include "Engine.h"
#include "NeptuneServer.h"
#include "GamepadInput.h"
#include "MetalCounters.h"
#include <errno.h>
#include <cstring>
#include <libkern/OSCacheControl.h>

uint32_t md_obelisk_abi_version(void) { return 5; }

const char *md_obelisk_arena_open(void *rx, size_t size, char *details, size_t capacity) {
    if (!rx || !size || !details || !capacity) return "Invalid JIT arena arguments";
    return obh_arena_open(rx, size, details, capacity);
}

size_t md_obelisk_arena_used(void) { return obh_arena_used(); }

int md_obelisk_jit_probe(void *rx, void *rw) {
    if (!rx || !rw) return -EINVAL;
    // Before FEX allocates code: mov w0, #42; ret. The engine may overwrite
    // these bytes once the probe has returned and the guest starts.
    const uint32_t code[] = {0x52800540, 0xd65f03c0};
    std::memcpy(rw, code, sizeof code);
    sys_dcache_flush(rw, sizeof code);
    sys_icache_invalidate(rx, sizeof code);
    return reinterpret_cast<int (*)()>(rx)();
}

int md_obelisk_run(const char *rootfs, const char *log_path,
                   const char *const *argv, int swap_mb,
                   md_obelisk_done_fn done, void *context) {
    if (!rootfs || !*rootfs || !log_path || !*log_path ||
        !argv || !argv[0] || !*argv[0] || swap_mb < 0 || !done) return -EINVAL;
    return obh_run(rootfs, log_path, argv, swap_mb, done, context);
}

int md_obelisk_render_start(const char *directory, const char *dxmt) {
    if (!directory || !*directory || !dxmt || !*dxmt) return -EINVAL;
    return obh_neptune_start(directory, dxmt);
}

int md_obelisk_input_start(const char *directory) {
    if (!directory || !*directory) return -EINVAL;
    return obh_input_start(directory);
}

void md_obelisk_metal_counters_install(void) { obh_metal_counters_install(); }
void md_obelisk_metal_counters(uint64_t *libraries, uint64_t *pipelines) { obh_metal_counters(libraries, pipelines); }
void md_obelisk_set_code_cache_max(size_t bytes) { obh_set_code_cache_max(bytes); }
void md_obelisk_set_exit_cleanup(void (*fn)(void)) { obh_set_exit_cleanup(fn); }
void md_obelisk_set_stage(const char *name) { if (name) obh_set_stage(name); }
void md_obelisk_set_thermal(int state) { obh_set_thermal(state); }

int md_obelisk_input_use_host_state(void) { return obh_input_use_host_state(); }
void md_obelisk_input_set_host_state(int slot, int connected, uint16_t buttons, uint8_t lt, uint8_t rt,
                                     int16_t lx, int16_t ly, int16_t rx, int16_t ry) {
    obh_input_set_host_state(slot, connected, buttons, lt, rt, lx, ly, rx, ry);
}
