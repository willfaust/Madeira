# BeamNG.drive — iPhone observations (Madeira closed by iOS)

Contributor: brogamery2-byte. Device: iPhone 13 Pro Max, iOS 27.3 (screen
1284x2778 at 3x). Build: Madeira Nightly 0.2.95 (built 11-23 14:00). Game:
BeamNG.drive, Steam app 284160, `BeamNG.drive.x64.exe`, started through
Madeira Dock. JIT came from the built-in StikJIT helper. Run date: 2026-11-24.

**Observed milestone: the game window appears about 17 s after pressing Play,
and the game keeps running until iOS ends Madeira, about 56 s after the start.**
No Windows error or game crash appears in the log. This is one session on one
device. It is not a verification that the game is playable, and it says
nothing about frame rate.

## What happened

- The log shows two runs in a row, started at 14:45:02 and 14:46:31. The
  first one never returned to the library, and the log gives no reason for
  the end beyond "a crash or iOS ending it for memory".
- In the second run, Wine started at +9 s, the game window was shown and the
  Steam screen ended at +17.4 s. Audio ran steadily (the game wrote 10.03 s of
  audio in 10.00 s of wall time).
- At 14:47:12 iOS sent the first memory warning: 3423 MB in use, 672 MB left
  before iOS ends Madeira.
- At 14:47:25 Madeira went to the background. The log says the background
  keep-alive started and then "Madeira is closing (iOS asked it to end)" about
  30 ms later. The last memory sample before that was 3812 MB. I did not
  record whether I switched apps at that moment.
- The log contains no `0xC0000005` or other game exception.

## Not established

The log's presentation counters read 0 in every sample I checked (43 samples,
+31 s to +44 s), and a Direct3D 12 swap chain (1408x622) was created. From the
log alone I cannot say whether frames reached the screen. Treat the
"game shown" step as a window appearing, not as rendering.

## Memory and heat

- Memory available at launch: 4005 MB.
- Thermal state was already "serious" before the game started (14:46:14).
- Madeira clamped the reported physical memory from 5639 MB to 4096 MB.
- The log reports that all four variants of the memory-pool alias that would
  take the pool off the iOS memory footprint were refused on this device, so
  the pool stays counted by jetsam:

```text
[no-footprint] pool-RW-alias: ALL 4 variants refused — pool stays jetsam-counted
```

## Settings used

Game config (Game details › This game's config):

```text
env.MADEIRA_CEF_CMDLINE = 1
env.MADEIRA_CEF_PA_EXES = BeamNG.drive.x64.exe
env.MADEIRA_CHILD_ARGS = BeamNG.drive.x64.exe --single-process --js-flags=--jitless --disable-features=PartitionAllocBackupRefPtr
env.MADEIRA_CTX_CPU_AREA = 2
env.MADEIRA_EC_HOOK_TRACE = 0
env.MADEIRA_FREE_DELAY_MS = 2000
env.MADEIRA_JIT_DUMP = 0
env.MADEIRA_POOL_LOW_IMAGES = 1
env.MADEIRA_POOL_RECYCLE_IMAGES = 1
env.MADEIRA_SC_PA_POOLS = 2
env.MADEIRA_WAIT_CHILDREN = 1
env.MADEIRA_X64_IMAGE_NOCOPY = 1
pool-low = 1
```

`madeira.cfg`: `env.MADEIRA_JIT_SHORTCUT = 1`. Display 1416x656 fit, launch
option 0 (direct).

## Not included

No game files, saves, account data or raw full logs are included. The full
Madeira log (about 2.7 MB) exists and can be shared on request.
