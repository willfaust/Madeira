# Satisfactory — iPhone observations (crash after splash)

Contributor: brogamery2-byte. Device: iPhone 13 Pro Max, iOS 27.3.
Build: Madeira Nightly 0.2.181 (built 11-29 03:43). Game: Satisfactory,
Steam app 526870, started through Madeira Dock. JIT came from the built-in
StikJIT helper. Run date: 2026-11-30.

**Observed milestone: the game starts, shows its splash screen and runs for
about 110 seconds, then the game process crashes with `0xC0000005`.** This is
a failure report from one run, not a compatibility verification, and it says
nothing about performance in gameplay.

## What happened

- Madeira Dock started `FactoryGameSteam.exe`, which started the 64-bit game
  process `factorygamesteam-win64-shipping.exe`.
- The log reports "Game is presenting (#1, splash)" and no later stage.
- The game process ended after 109.8 s with status `0xC0000005`. Madeira
  returned to the library by itself.
- Over the 129 s session the log counts 56 s with frames on screen, 32 s
  frozen mid-play and 41 s still. The worst single frame took 9991 ms.

## Crash signature

The fault is an instruction fetch at address `0x30`, which is in no module:

```text
AV EXEC of 30 (code c0000005, addr 0x30)
[thunk-slot] WEDGE pc=0x30 lr_exec=0x30 lr_va=0x0 x0=0xc0000144
[thunk-slot] exec-relative slot @0x51480 UNREADABLE
```

The faulting code is in the game's `.text` section (a pool copy of the
executable image, RVA `0x93804`). The log's own operand check notes a value
whose upper 32 bits were present in memory but missing in the register, so a
load may have lost the high half of a pointer. This is what the log reports;
it is not a confirmed cause. The guest call chain printed at the fault is
empty (all return addresses 0).

## Memory and heat

- Memory available at launch: 3953 MB. Peak during the run: 3667 MB.
- iOS sent 12 memory warnings during the run.
- Madeira clamped the reported physical memory from 5639 MB to 4096 MB.
- The log counts 24 s at thermal state "serious" or worse.

It is not established whether the memory pressure and the crash are related.

## Settings used

Game config (Game details › This game's config):

```text
env.MADEIRA_EC_HOOK_TRACE = 0
env.MADEIRA_SWAP_MIN_KB = 64
env.MADEIRA_X64_IMAGE_NOCOPY = 1
pool-split = 1
rp-carry = 1
rp-discard = 1
swap-images = 1
swap-mb = 8192
swap-mode = 2
vram-mb = 768
```

`madeira.cfg`: `env.MADEIRA_EPIC_CLOUD_AUTO_UPLOAD = 1`,
`env.MADEIRA_JIT_SHORTCUT = 1`. Display 1416x656 fit, launch option 0 (direct),
Visual C++ runtime keys set automatically for an Unreal game.

## Not included

No game files, saves, account data or raw full logs are included. The full
Madeira log (about 6 MB) exists and can be shared on request.
