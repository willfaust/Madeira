# Madeira's FEX patches

Changes to FEX that Madeira needs and that live in this repository, not in
the FEX submodule's repository. `apply.sh` applies them, in file-name order,
to the FEX working tree before `build/fex-arm64ec/build.sh` and
`build/fex-wow64/build.sh` build `xtajit64.dll` and `xtajit.dll`; it skips a
patch that is already applied, and `apply.sh --revert` takes them out. The
FEX submodule pin does not change.

These patches are for Madeira only and are not to be sent to FEX-Emu.

| Patch | What it fixes |
|---|---|
| `0001-windows-ios-smc-traps-per-16k-host-page.patch` | Self-modifying-code write traps per 16 KB iOS host page, both modules (The Escapists 2, Project Zomboid) |
| `0002-windows-skip-own-memory-notifications-during-invalidation.patch` | FEX's own frees during a code invalidation no longer re-enter the invalidation and deadlock on CodeBufferListLock, both modules (.NET games: Stardew Valley, Slay the Spire 2) |
| `0003-windows-skip-own-code-flushes-under-the-invalidation-lock.patch` | FEX's own code flushes while it holds the code invalidation lock no longer wait for ThreadCreationMutex, which deadlocked against a write fault on another thread, ARM64EC module (PvZ Fusion with MelonLoader: black screen) |

A patch must apply on the current FEX pin. When the pin moves, rebase the
patches onto it (or drop a patch the new pin already covers).
| `0005-windows-ios-section-views.patch` | Overwatch 2: several views of one file mapping are tracked so a write through one view invalidates translated code in the others, and the changed-code block sits right after the current block (`MADEIRA_EC_SECTION_VIEWS=0` off). Contains code from MetalSharp (AGPL-3.0); see THIRD-PARTY-NOTICES.md |
| `0006-windows-ios-fo4-alias-miss-probe.patch` | Fallout 4: log only. Names why an image was never pushed to the alias table (`MADEIRA_ALIAS_PUSH_PROBE=0` off) |
| `0016-fexcore-crashmailer-dump.patch` | Overwatch 2, log only: when the game starts CrashMailer, dumps the program state, stack, exception history and the last blocks it ran (the block history is on for Overwatch.exe only). `MADEIRA_EC_CRASHMAILER_DUMP=0` off; `MADEIRA_BLOCK_RING=0` turns only the block history off. |
| `0017-fexcore-kuser-rebase.patch` | Reads of the shared system data page (KUSER_SHARED_DATA) are rebased when the code is compiled instead of failing each time. After BOR1NG's MetalSharp FEX patch 0001 (MIT). `MADEIRA_FEX_KUSER_REBASE=0` off. |
| `0018-fexcore-cpu-identity.patch` | CPU brand text shows a speed ("@ x.xxGHz") and the CPU reports its own details. After BOR1NG's MetalSharp FEX patch 0028 (MIT). `MADEIRA_CPU_IDENTITY=0` off; `MADEIRA_FEX_CPUID_FREQ=1` turns the speed leaf on. |
| `0019-fexcore-code-buffer-big.patch` | Overwatch 2, opt-in: `MADEIRA_FEX_CODE_BUFFER_MB=256` lets one ARM64EC FEX code buffer grow past 128 MB from the JIT-pool region (needs the matching change in build/ntdll-unix/virtual_ios.c). Idea after BOR1NG's MetalSharp FEX patch 0045 (MIT). |
| `0020-fexcore-multiblock-fault-rip.patch` | Overwatch 2: when a fault happens inside a multiblock translation, the guest RIP reported is the right one. `MADEIRA_FEX_MB_FAULT_RIP=0` off. |
| `0021-fexcore-cpu-identity-2.patch` | Overwatch 2: the CPU count the emulator reports matches Wine and the registry (leaf 0xB, hyper-threading, APIC id size); x64 identity (Intel Core i3-N305, AMD64) where programs read it. `MADEIRA_CPU_IDENTITY=0` off; parts `MADEIRA_CPU_IDENTITY_BRAND`, `MADEIRA_FEX_CPU_COUNT`, `MADEIRA_CPU_X64_IDENTITY` = 0; opt-in `MADEIRA_CPU_X64_NATIVE=1`. |
| `0022-fexcore-getctx-guest.patch` | Overwatch 2: reading another thread's context while it runs emulated code returns its x64 state. `MADEIRA_GETCTX_GUEST=0` off (and `MADEIRA_CTX_FRAME=0` for the system-call-frame part). |
| `0023-fexcore-crashmailer-exit-probe-2.patch` | Overwatch 2, log only: a 65536-block history for Overwatch.exe, logged at process end, at the known crash addresses and at the first unrecoverable raise. `MADEIRA_EC_EXIT_PROBE=0` off. |
| `0024-fexcore-pfaf-int3-2.patch` | Overwatch 2: the alignment flag reaches the handler for int3, invalid-instruction and single-step traps. `MADEIRA_EC_PFAF_INT3=0` off. |
| `0037-fexcore-aot-diskcache.patch` | Translated-code disk cache, rev 2 (aot-diskcache). Off by default (FEX's own `DiskCache` = false); off line `FEX_DISKCACHE = 0`. 64-bit only |
| `0038-windows-wow-syscall-zext.patch` | 32-bit programs: syscall results are cut to 32 bits when written back to the guest (port of upstream FEX 07a51e7f6, MIT). OFF unless `MADEIRA_WOW_SYSCALL_ZEXT=1`. xtajit.dll only. |
| `0039-windows-fex-skip-reserve.patch` | Address space that is only reserved is no longer tracked for code invalidation (port of upstream FEX ba800514b, MIT). OFF unless `MADEIRA_FEX_SKIP_RESERVE=1`. Both FEX modules. |
| `0040-fexcore-aot-diskcache-rev3.patch` | Disk cache rev 3 on top of 0037. Off by default as 0037; off line `FEX_DISKCACHE = 0` |
| `0075-fexcore-aot-diskcache-rev4.patch` | Disk cache rev 4 on top of 0037 and 0040: one cache for every launch and one file per program. Off by default, on for Resident Evil Requiem; off line `FEX_DISKCACHE = 0` |

0041 fex-free-before (build 205; off by default; source and credit: fix fex-free-before/README.md)

0042 fex-codebuf-lockfix (build 205; off by default; source and credit: fix fex-codebuf-lockfix/README.md)

0043 fex-smc-crosspage (build 205; off by default; source and credit: fix fex-smc-crosspage/README.md)

0044 fex-term-suspend (build 205; off by default; source and credit: fix fex-term-suspend/README.md)

0045 fex-wow64-int81 (build 205; off by default; source and credit: fix fex-wow64-int81/README.md)

0058 fex-moffs-rip (off by default; source and credit: fix fex-moffs-rip/README.md)

0059 fex-exit-runaway (off by default; source and credit: fix fex-exit-runaway/README.md)

0060 fex-inval-null-thread (off by default; source and credit: fix fex-inval-null-thread/README.md)

0061 fex-ec-teardown-ctx (off by default; source and credit: fix fex-ec-teardown-ctx/README.md)

0062 fex-threadterm-clear-area (off by default; source and credit: fix fex-threadterm-clear-area/README.md)

0063 fex-flush-selfshared (off by default; source and credit: fix fex-flush-selfshared/README.md)

0064 fex-wow-threads-ctor (off by default; source and credit: fix fex-wow-threads-ctor/README.md)

0065 fex-thread-init-nomem (off by default; source and credit: fix fex-thread-init-nomem/README.md)

0066 fex-wow-recursive-tcm (off by default; source and credit: fix fex-wow-recursive-tcm/README.md)

0067 fex-mono-bp-unlocked-miss (off by default; source and credit: fix fex-mono-bp-unlocked-miss/README.md)

0068 fex-spin-park (off by default; source and credit: fix fex-spin-park/README.md)

0069 fex-memmove-exit-thunk (build-time, no switch; source and credit: fix fex-memmove-exit-thunk/README.md)

0070 fex-apple-features (off by default; source and credit: fix fex-apple-features/README.md)

0071 fex-flush-direction (off by default; source and credit: fix fex-flush-direction/README.md)

0072 fex-store-before-flags (off by default; source and credit: fix fex-store-before-flags/README.md)

0077 fex-rpres-needs-afp (no switch of its own: only reached with env.MADEIRA_FEX_APPLE_FEATURES = 1; see fix fex-rpres-needs-afp/README.md)
0079 fex-fast-locks (off by default; ported from MetalSharp-Wine e95950b27a by AxxzyWasTaken, MIT; source: fix fex-fast-locks/README.md)

0076 dead-thread-codebuf (off by default, on in the Slay the Spire 2 list; source: fix dead-thread-codebuf/README.md)

0073 fex-iosb-wow (off by default; Madeira's own, camhawk; see fix plutonium-start/README.md)

0080 fex-int-av (off by default; FEX PR 6247 by Sean LaPlante, MIT; source: fix fex-int-av/README.md)

0078 fex-compile-guard (off by default; ported from BCD 0.1.1024, GPL-3.0-only, LICENSE-BCD.md; source: fix fex-compile-guard/README.md)

0083 fex-mingw-no-preserve-all (on; off by building FEX with -DMADEIRA_FEX_MINGW_PRESERVE_ALL=ON; after hitori-chan/proton-ge-custom and Broyojo/hadron, MIT; source: fix fex-mingw-no-preserve-all/README.md)

0081 fex-lookup-unmark-first (on; off env.MADEIRA_FEX_LOOKUP_UNMARK_FIRST = 0; after Broyojo/hadron, MIT; source: fix fex-lookup-unmark-first/README.md)

0082 fex-heap-owner (off by default; after Broyojo/hadron, MIT; source: fix fex-heap-owner/README.md)

0085 fex-restart-safe (off by default; on env.MADEIRA_FEX_RESTART_SAFE = 1; after MetalSharp FEX patch 0144 by Avery Felts, MIT; source: fix fex-setjump-returns-twice/README.md)
0086 fex-threadlist-lock (off by default; Madeira's own; source: fix fex-threadlist-lock/README.md)
0087 fex-smc-16k (off by default; Madeira's own; source: fix fex-smc-16k/README.md)
0088 fex-link-recheck (off by default; Madeira's own; source: fix fex-link-recheck/README.md)
0089 fex-cache-rebase (on; off env.MADEIRA_FEX_CACHE_NO_REBASE = 0; only matters with env.FEX_DISKCACHE = 1; source: fix fex-cache-rebase/README.md)
0095 getctx-x18 (only reached with env.MADEIRA_GETCTX_X18 = 1; Madeira's own, after a lead by Claude Duet; source: fix getctx-x18/README.md)
0096 smc-plain-store (part of the smc-store-fastpath and off with it; Madeira's own, after a lead by Claude Duet; source: fix fex-kuser-inline/README.md)
0097 kuser-inline (off by default, env.MADEIRA_FEX_KUSER_INLINE = 1; Madeira's own, after a lead by Claude Duet; source: fix fex-kuser-inline/README.md)
0098 fex-append-hint (off by default, env.MADEIRA_FEX_APPEND_HINT = 1; after squark FEX patch 0051 by jason5545, GPL-3.0; source: fix fex-append-hint/README.md)
0099 fex-suspend-tcm (off by default, env.MADEIRA_FEX_SUSPEND_TCM = 1; Madeira's own, after FEX issue 6216; source: fix fex-suspend-tcm/README.md)
0101 short-map-fex-arena (on, only when the WoW64 emulator found no memory band at all; off env.MADEIRA_SHORT_MAP_FEX_ARENA = 0; Madeira's own; source: fix short-map-fex-arena/README.md)
0102 fex-fist-range (on; off env.MADEIRA_FEX_FIST_RANGE = 0; Madeira's own: an x87 store to an integer that cannot hold the value writes the integer indefinite; source: fix fex-fist-range/README.md)
0103 fex-smc-late-state (on; off env.MADEIRA_FEX_SMC_LATE_STATE = 0; Madeira's own: code that changes the block it is running; source: fix fex-smc-late-state/README.md)
0104 fex-trap-sibling (on; off env.MADEIRA_FEX_TRAP_SIBLING = 0; Madeira's own: on 16 KB iOS pages the other 4 KB pages' translations are dropped when one page is made writable; source: fix fex-trap-sibling/README.md)
0105 fex-small-repairs (on; off env.MADEIRA_FEX_SMALL_REPAIRS = 0; Madeira's own: small repairs found by the FEX hunt; source: fix fex-small-repairs/README.md)
0106 fex-early-trap (on; off env.MADEIRA_FEX_EARLY_TRAP = 0; Madeira's own: pages are trapped before they are decoded; source: fix fex-early-trap/README.md)
0107 fex-raw-section (on; off env.MADEIRA_FEX_SMALL_REPAIRS = 0; Madeira's own: a section with VirtualSize 0 is mapped with SizeOfRawData; source: fix fex-raw-section/README.md)

0108 fex-lookup-nomem (no crash when a thread starts without memory for its code table; no off line; from BCD by thebcd69, GPL-3.0; source: fix fex-lookup-nomem/README.md)

0109 fex-dep-repromote (memory freed and taken again can hold code again; env.MADEIRA_FEX_DEP_REPROMOTE; from BCD by thebcd69, GPL-3.0; source: fix fex-dep-repromote/README.md)

0110 fex-callret-small (smaller call table per thread; env.MADEIRA_FEX_CALLRET_RESERVE_KB; from BCD by thebcd69, GPL-3.0; source: fix fex-callret-small/README.md)

0111 fex-no-cpu-area (threads of Windows itself do not crash the translator; no off line; from BCD by thebcd69, GPL-3.0; source: fix fex-no-cpu-area/README.md)

0112 fex-tracker-own-heap (on by default; Madeira's own, camhawk; see fix fex-tracker-own-heap/README.md)

0113 kuser-hot (off by default, env.MADEIRA_FEX_KUSER_INLINE = 2; Madeira's own, camhawk; source: fix re9-freezes/README.md)
0115 vex-unasked (on; off env.MADEIRA_FEX_VEX_UNASKED = 0; Madeira's own; source: fix vex-unasked/README.md)
0116 off-fix-signs (log only; `[off-fix]` lines name an off switch at the moment it would have helped; Madeira's own; source: fix off-fix-signs/README.md)

0119 codebuf-once (off, on for Black Ops III; env.MADEIRA_FEX_CODEBUF_ONCE = 1; Madeira's own; source: fix bo3-code-room/README.md)

0121 ow2-guest-view (guest-view protection and FCW hardware hint in the ARM64EC module; env.MADEIRA_VQ_GUEST_PROT; Madeira's own; source: fix ow2-guest-view/README.md)

0125 fex-noexec-inval (on by default, off env.MADEIRA_FEX_NOEXEC_INVAL = 0; stop caching pure NOEXEC/PARTIAL_DECODE fault stubs and invalidate the preceding 4 KB page on exec-grant so page-straddling instructions do not keep a stale partial-decode fault)
0126 fex-subpage-read (off by default, env.MADEIRA_FEX_SUBPAGE_READ = Overwatch.exe or 1; lazy per-4 KB subpage read guard via IosSubpageGuard IR op for programs that keep encrypted 4 KB subpages inside 16 KB host pages)
0127 fex-section-mtrack (off by default, env.MADEIRA_FEX_SECTION_MTRACK = Overwatch.exe or 1; track writes to sibling shared-section views via page faults instead of per-instruction SMC_FULL validation)
