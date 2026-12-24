# Madeira's Dock patches

Changes to Madeira Dock (the `madeira-dock` submodule) that live in this
repository until they are in Dock's own repository. `apply.sh` applies them,
in file-name order, to the `madeira-dock` working tree before
`build/madeira-dock/build.sh` builds `dockhost.exe`; it skips a patch that is
already applied, and `apply.sh --revert` takes them out. The `madeira-dock`
submodule pin does not change.

| Patch | What it fixes |
|---|---|
| `0001-scm-start-steam-client-service-before-ceg-request.patch` | Starts Valve's registered Steam Client Service before the custom-executable (CEG) request, so the request does not fail with 55 while the client's own demand start is still in progress under emulation (`MADEIRA_DOCK_CEG_SERVICE_START=0` skips it) |
| `0002-launch-retry-ceg-request-after-remote-call-failed.patch` | Sends a CEG request that failed with 55 (RemoteCallFailed) again, up to 3 times, 1.5 s apart |
| `0003-launch-start-when-ceg-already-prepared.patch` | Starts the game when Valve's client answers OK with no job, because it already prepared this account's executables (every launch after the first; Black Ops stopped with code 49 here until Repair) |
| `0004-main-report-a-crash-before-the-host-ends.patch` | When the host process crashes (an exception on one of Valve's client's threads, such as a DLL it loads), writes `host-unhandled-exception=<code>` and `probe-result=60` before the process ends, so the starting screen shows an error instead of waiting forever at "Waiting for Steam to confirm this game's license". The client's own crash filter still runs after it. `MADEIRA_DOCK_CRASH_REPORT=0` turns it off |
| `0005-launch-log-why-code-42.patch` | Log only: when the launch ends with 42 because Steam's ActiveProcess / Steam keys cannot be opened or the pid values cannot be published, logs which key, which value, the registry status and the existing value's type and size (`launch-discovery-open-*`, `launch-discovery-publish-*` events). The result is the same 42 as before |
| `0006-launch-open-or-create-the-steam-keys.patch` | When Steam's `ActiveProcess` (current user) or `Steam` (machine, 32-bit view) key cannot be opened, waits 1 s, tries once more and creates the key if it is still missing (event `launch-registry-created`), so the launch no longer ends with 42 on a prefix without them. `MADEIRA_DOCK_REGISTRY_CREATE=0` keeps open-only |
| `0009-launch-accept-same-folder-install-dir.patch` | Result 41 (`launch-install-directory-mismatch=1`) for every external-drive Steam game on 187/188: when Valve's client names the install folder with other text than the expected `C:\External\...` path, opens both and accepts them only if they are the same directory (volume serial + file index, both directories). Logs `launch-install-directory-actual-len` / `-expected-len` / `-common-prefix` / `-samefile-open` / `-samefile` (numbers only). Never accepts a different folder. `MADEIRA_DOCK_INSTALL_DIR_SAMEFILE=0` keeps the text-only check (the numbers are still logged) |
| `0010-launch-report-install-dir-paths.patch` | Log only: at result 41, writes the full actual and expected install folders, the `path` lines of the client's two `libraryfolders.vdf` files and where the app's manifest is, into the Dock report |
| `0011-launch-wait-for-the-drive-library.patch` | When Valve's client names a folder that does not exist while the game's folder and record do (result 41 on drive games), keeps asking for up to 60 s and stops 5 s after content_log.txt says the library was loaded. Never accepts another folder. On only with `MADEIRA_DOCK_WAIT_LIBRARY=1` (internal test builds); `0` off. At result 41 it also logs how many of the library's records the host can read |
| `0012-dock-late-signin.patch` | Result 34 after a slow sign-in: with `MADEIRA_DOCK_LICENCE_WAIT=1` a sign-in that came late gets 45 s after it for the licence list, never past 180 s from the logon start (event `session-licence-wait-ms`). Unset: the 90 s as before |
| `0013-dock-steam-readback.patch` | Trace and two experiments for a launcher that finds no running Steam: `MADEIRA_DOCK_READBACK=1` reports the published values once a second (`launch-discovery-readback`, `launch-loop-gap-ms`); `MADEIRA_DOCK_REASSERT=1` writes a changed value again; `MADEIRA_DOCK_PUMP_MS=1..50` shortens the wait loop for 20 s. All off unless set |
| `0014-dock-steam-views.patch` | A 32-bit game that finds no Steam because it reads the other registry view: with `MADEIRA_DOCK_STEAM_VIEWS=1` the pid, ActiveUser and missing static strings are also written into the 32-bit view and the two dynamic values are put back at the end (`launch-view-mirror`, `launch-steamapi-probe*`). Never creates Wow6432Node. Needs 0013 |
| `0015-dock-ceg-service-restart.patch` | Result 55 / 49 when the Steam Client Service dies right after it started: with `MADEIRA_DOCK_CEG_SERVICE_RESTART=1` its state is read again after the settle and it is started again, up to three rounds |
| `0016-dock-ceg-scm-restart.patch` | Same class, when the restart rounds did not help: with `MADEIRA_DOCK_CEG_SCM_RESTART=1`, and only when this host started the service manager, one fresh services.exe and one more service start. Needs 0015 |
| `0017-dock-steam-views-log.patch` | Log only: `launch-view-split` (0 or 1 = `MADEIRA_DOCK_STEAM_VIEWS`) when HKCU has a `Software\Wow6432Node` key, the state in which no game finds Steam unless 0014 is on. Needs 0014 |
| `0018-dock-steam-views-auto.patch` | 0014 runs without a line, but only when that key exists; `MADEIRA_DOCK_STEAM_VIEWS=0` turns it off, `=1` runs it always. Needs 0017 |

A patch must apply on the current `madeira-dock` pin. When the pin moves,
rebase the patches onto it (or drop a patch the new pin already covers).
