/* mem-breakdown (Dec 20 2026, thread "Fix SpaceEngine player crash"): a TRACE, no behaviour change.
 * OFF by default. On only with env.MADEIRA_MEM_BREAKDOWN = 1 in a game's own config (written for
 * SpaceEngine, Steam 314650). Off line: env.MADEIRA_MEM_BREAKDOWN = 0 (or no line).
 *
 * Why: SpaceEngine on an iPad (A16, 4 GB limit) reaches "iOS memory warning #1: 3313 MB in use ...
 * swap file 1316 MB" and the log ends, with the footprint going 3148 -> 3786 MB in 0.5 s. Nothing in
 * the log says what the 3.3 GB is (Metal/GPU memory, malloc, guest memory, JIT). This prints it.
 *
 * What it does: a background thread reads TASK_VM_INFO once a second. When phys_footprint has grown
 * 256 MB since the last dump, or first passes 70 %, 85 % and 95 % of the limit (footprint + remaining),
 * it prints one [mem-bd] summary line (internal, compressed, iokit-mapped, purgeable, graphics/media
 * ledgers) and one [mem-bd] line per VM tag (top 12 by dirty+compressed), from vm_region_recurse_64.
 * mem-bd-2 (Dec 23 2026, memory-lists-2): also the 8 fullest 1 GB address windows, so the JIT pool, the game's own
 * memory and the driver's can be told apart late in a run; pages of mapped files (the swap file) are counted apart.
 * At most 40 dumps per run. Read-only: it never maps, frees or changes memory. */
#include <mach/mach.h>
#include <mach/vm_statistics.h>
#include <pthread.h>

static const char *mem_bd_tag_name(unsigned tag)
{
    switch (tag) {
    case 0: return "untagged";
    case VM_MEMORY_MALLOC: return "malloc";
    case VM_MEMORY_MALLOC_SMALL: return "malloc-small";
    case VM_MEMORY_MALLOC_LARGE: return "malloc-large";
    case VM_MEMORY_MALLOC_HUGE: return "malloc-huge";
    case VM_MEMORY_MALLOC_TINY: return "malloc-tiny";
    case VM_MEMORY_MALLOC_NANO: return "malloc-nano";
    case VM_MEMORY_MALLOC_MEDIUM: return "malloc-medium";
    case VM_MEMORY_IOKIT: return "iokit";
    case VM_MEMORY_STACK: return "stack";
    case VM_MEMORY_SHARED_PMAP: return "shared-pmap";
    case VM_MEMORY_UNSHARED_PMAP: return "unshared-pmap";
    case VM_MEMORY_COREGRAPHICS: return "coregraphics";
    case VM_MEMORY_DYLD: return "dyld";
    case VM_MEMORY_DYLD_MALLOC: return "dyld-malloc";
    case VM_MEMORY_IOSURFACE: return "iosurface";
    case VM_MEMORY_IOACCELERATOR: return "ioaccelerator(GPU)";
    default: return "";
    }
}

static void mem_bd_dump(const task_vm_info_data_t *vmi, mach_msg_type_number_t cnt, const char *why, unsigned n)
{
    const double MB = 1024.0 * 1024.0;
    double limit = 0;
    if (cnt >= TASK_VM_INFO_REV4_COUNT) limit = ((double)vmi->phys_footprint + (double)vmi->limit_bytes_remaining) / MB;
    fprintf(stderr, "[mem-bd] #%u %s: footprint %.0f MB of %.0f | internal %.0f compressed %.0f external %.0f "
            "purgeable-nonvol %.0f graphics %.0f (+%.0f compressed) media %.0f rev=mem-bd-2\n",
            n, why, vmi->phys_footprint / MB, limit, vmi->internal / MB, vmi->compressed / MB, vmi->external / MB,
            cnt >= TASK_VM_INFO_REV3_COUNT ? vmi->ledger_purgeable_nonvolatile / MB : -1.0,
            cnt >= TASK_VM_INFO_REV3_COUNT ? vmi->ledger_tag_graphics_footprint / MB : -1.0,
            cnt >= TASK_VM_INFO_REV3_COUNT ? vmi->ledger_tag_graphics_footprint_compressed / MB : -1.0,
            cnt >= TASK_VM_INFO_REV3_COUNT ? vmi->ledger_tag_media_footprint / MB : -1.0);

    /* Per VM tag: resident, dirty and compressed pages (vm_region_recurse_64, depth-first). */
    enum { NTAG = 256 };
    static uint64_t res[NTAG], dirty[NTAG], swp[NTAG], virt[NTAG];
    memset(res, 0, sizeof res); memset(dirty, 0, sizeof dirty); memset(swp, 0, sizeof swp); memset(virt, 0, sizeof virt);
    enum { NWIN = 4096 };
    static struct { uint64_t win, dirty, swp, file, res; } win[NWIN];
    memset(win, 0, sizeof win);
    unsigned nwin = 0;
    vm_address_t addr = 0;
    natural_t depth = 0;
    unsigned regions = 0;
    for (;;) {
        vm_size_t size = 0;
        struct vm_region_submap_info_64 info;
        mach_msg_type_number_t icnt = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &addr, &size, &depth, (vm_region_recurse_info_t)&info, &icnt) != KERN_SUCCESS)
            break;
        if (info.is_submap) { depth++; continue; }
        unsigned t = info.user_tag < NTAG ? info.user_tag : NTAG - 1;
        res[t] += info.pages_resident;
        dirty[t] += info.pages_dirtied;
        swp[t] += info.pages_swapped_out;
        virt[t] += size;
        /* Addresses only rise, so the window of this region is the last one or a new one. */
        uint64_t w = (uint64_t)addr >> 30;
        if ((!nwin || win[nwin - 1].win != w) && nwin < NWIN) win[nwin++].win = w;
        if (win[nwin - 1].win == w) {
            win[nwin - 1].res += info.pages_resident;
            if (info.external_pager) win[nwin - 1].file += info.pages_resident;
            else { win[nwin - 1].dirty += info.pages_dirtied; win[nwin - 1].swp += info.pages_swapped_out; }
        }
        regions++;
        addr += size;
        if (regions > 2000000) break;
    }
    double pg = (double)vm_page_size / MB;
    for (int k = 0; k < 12; k++) {
        int best = -1; uint64_t bv = 0;
        for (int t = 0; t < NTAG; t++) if (dirty[t] + swp[t] > bv) { bv = dirty[t] + swp[t]; best = t; }
        if (best < 0 || bv * pg < 1.0) break;
        fprintf(stderr, "[mem-bd] #%u tag %d %s: dirty %.0f MB compressed %.0f MB resident %.0f MB virtual %.0f MB\n",
                n, best, mem_bd_tag_name((unsigned)best), dirty[best] * pg, swp[best] * pg, res[best] * pg, virt[best] / MB);
        dirty[best] = swp[best] = 0;
    }
    for (int k = 0; k < 8; k++) {
        int best = -1; uint64_t bv = 0;
        for (unsigned i = 0; i < nwin; i++) if (win[i].dirty + win[i].swp > bv) { bv = win[i].dirty + win[i].swp; best = (int)i; }
        if (best < 0 || bv * pg < 16.0) break;
        fprintf(stderr, "[mem-bd] #%u window 0x%llx (1 GB): dirty %.0f MB compressed %.0f MB resident %.0f MB of which file %.0f MB\n",
                n, (unsigned long long)(win[best].win << 30), win[best].dirty * pg, win[best].swp * pg, win[best].res * pg, win[best].file * pg);
        win[best].dirty = win[best].swp = 0;
    }
    fprintf(stderr, "[mem-bd] #%u %u regions walked, %u windows\n", n, regions, nwin);
}

static void *mem_bd_thread(void *arg)
{
    (void)arg;
    uint64_t last = 0;
    int crossed = 0;   /* bit 0: 70 %, bit 1: 85 %, bit 2: 95 % */
    unsigned n = 0;
    while (n < 40) {
        task_vm_info_data_t vmi;
        mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmi, &cnt) != KERN_SUCCESS || cnt < TASK_VM_INFO_REV1_COUNT) {
            fprintf(stderr, "[mem-bd] task_info failed; trace stops rev=mem-bd-2\n");
            return NULL;
        }
        uint64_t fp = vmi.phys_footprint;
        double share = 0;
        if (cnt >= TASK_VM_INFO_REV4_COUNT && fp + vmi.limit_bytes_remaining)
            share = (double)fp / (double)(fp + vmi.limit_bytes_remaining);
        const char *why = NULL;
        if (!last) why = "start";
        else if (share >= 0.95 && !(crossed & 4)) { why = "95% of limit"; crossed |= 7; }
        else if (share >= 0.85 && !(crossed & 2)) { why = "85% of limit"; crossed |= 3; }
        else if (share >= 0.70 && !(crossed & 1)) { why = "70% of limit"; crossed |= 1; }
        else if (fp >= last + (256ull << 20)) why = "+256 MB";
        if (why) { mem_bd_dump(&vmi, cnt, why, ++n); last = fp; }
        usleep(1000000);
    }
    fprintf(stderr, "[mem-bd] 40 dumps done; trace stops rev=mem-bd-2\n");
    return NULL;
}

/* Called once per game launch after the game's own env lines are exported. */
static void madeira_mem_breakdown_start(void)
{
    static int started;
    const char *e = getenv("MADEIRA_MEM_BREAKDOWN");
    if (started || !e || strcmp(e, "1")) return;
    started = 1;
    pthread_t th;
    if (pthread_create(&th, NULL, mem_bd_thread, NULL) == 0) {
        pthread_detach(th);
        fprintf(stderr, "[mem-bd] on (env.MADEIRA_MEM_BREAKDOWN = 1): footprint breakdown every +256 MB and at 70/85/95%% of the limit rev=mem-bd-2\n");
    }
}
