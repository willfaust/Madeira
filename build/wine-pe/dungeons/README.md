# Minecraft Dungeons on ARM64EC

Steam 1672970 reached gameplay on a custom Madeira Test 0.2.203 installation. These patches port its Wine changes to the public Wine pin. A device test of this port is still needed.

The ARM64EC build scripts use `with-patch.sh` to apply each patch during compilation and reverse it afterwards. A conflicting checkout stops the build. The wrapper leaves an already applied patch alone. The Wine source remains under its existing LGPL terms. The normal Windows runtime build picks up both scripts, and the Windows component key includes this directory.

## Startup

Wine clears the caller's token handle before asking the server to open a token. The shipping executable supplied an inaccessible output address on both thread and process calls. The wrappers pass the real operation a local slot and use Madeira's guarded self-copy for the caller's output. A failed transfer reports an access violation and closes any newly opened handle.

The memory protection wrapper keeps the existing callback sequence. It invokes the original operation once, saves the previous protection locally and delivers that value to the original destination. On the tested game version, the native copy sometimes failed before an unaligned write to the game's image could reach the translated write-fault path. The alternative store is limited to the observed output RVA 0x4f020c5, a successful local protection change and an access violation with zero bytes copied. It requires a matching readback. This address may change with game updates. The wrapper never changes permissions a second time.

The long-message fix splits oversized complete draw summaries for this game so they fit Wine's debug buffer. It does not enable draw tracing or change exception dispatch.

## Sign-in

After the registry enumeration succeeds, an absent mount manager can prevent Wine from returning its results. Handle only a missing device on the first host pass. Use the existing registry results and skip the second host pass in that case. Empty results and access failures retain their normal errors. The patch adds no credential logging.

## Testing and rollback

Run these from the repository root with the Wine submodule initialized and the normal build dependencies installed.

```sh
python3 tests/host/check-dungeons-wine.py
python3 tests/host/check-game-recommendations.py --require-swift
python3 tests/host/check-mfplay.py
bash build/wine-pe/build-ntdll.sh
bash build/wine-pe/build-modules.sh advapi32 mfplay-optin
```

All Wine changes apply automatically to Dungeons-Win64-Shipping.exe. To isolate one change set its game profile line to zero, then restart Madeira. Remove the line to restore the default.

| Game profile line | Disables |
| --- | --- |
| `env.MADEIRA_MCD_TOKEN_GUARD = 0` | Token output wrappers |
| `env.MADEIRA_MCD_PROTECT_GUARD = 0` | Local protection output handling including the alternative store |
| `env.MADEIRA_MCD_GUEST_RESULT = 0` | Alternative store alone |
| `env.MADEIRA_MCD_REGISTRY = 0` | Registry fallback |
| `env.MADEIRA_MCD_DRAW_LOG = 0` | Long draw-summary handling |

The separate Steam recommendation enables MFPlay, 64-bit media parsing and x64 image mapping. It also uses the 150 ms audio lead from the playable run, which may increase latency. Set `env.MADEIRA_AUDIO_LEAD_MS = 60` for the normal buffer. Existing customized profiles are preserved. Back them up before using Reset to Recommended.

Verify startup, sign-in, the first-run transition and offline gameplay on a device. Online session creation is a separate unresolved issue.
