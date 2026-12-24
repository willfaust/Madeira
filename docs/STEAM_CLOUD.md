# Steam Cloud saves

Madeira syncs the save files of installed Steam games with the signed-in
account's Steam Cloud. It uses the app's own Steam connection (the one the
library and downloads use, `docs/STEAM_LIBRARY.md`), which is closed
while a game session holds the account: saves sync before and after a
session, and during one only on the game menu's upload button.

It is on by default. The **Steam Cloud saves** switch in **Settings › Steam**
turns it off, which keeps `env.MADEIRA_STEAM_CLOUD = 0` in `madeira.cfg`.
Off, Madeira checks, downloads and uploads nothing: Play never waits or
asks, the game page's Steam Cloud section and the game menu's upload button
are hidden, a running transfer stops between files, and saves stay as they
are on the device and in the cloud. The log says `[steam-cloud] off (setting)`
once per app run. Turning it back on drops what earlier checks found and
syncs the installed games at once against the record of the last sync.
`env.MADEIRA_STEAM_CLOUD_AUTO = 0` keeps the comparison and the game page
but copies nothing in either direction unless the user asks there.

## When it runs

- Once when Madeira starts, for every installed Steam game.
- When a Steam game's details page opens, and on its **Sync now** button.

- On **Upload saves and close Madeira** in the game menu of a running Steam
  game.

Madeira cannot close a game: the user leaves one by quitting the app. So
there is no sync at exit. What was played is uploaded at the next start,
unless the menu button sent it first.

The button works while the game still runs. Madeira's own Steam connection
is closed for a session, because a second logon replaces the first; the
button logs Madeira on again, which ends the logon of Valve's client in the
session, and the app quits once the upload is confirmed. It only uploads:
files that changed on this device and not in the cloud. It waits until two
looks 2 s apart find the same device files, since the game may be writing.
A file that also changed in the cloud is not sent without the user choosing
to replace the cloud's copy. On any failure the app stays open and says so.
`env.MADEIRA_STEAM_CLOUD_QUIT = 0` hides the button.

## Before a game starts

Play checks the game's cloud state first (`env.MADEIRA_STEAM_CLOUD_PLAY_CHECK = 0`
turns this off):

- In sync, checked in the last 10 minutes: the game starts.
- Not checked yet in this app run (Play pressed before the start-up sync got
  to the game), or checked longer ago: the saves are synced first, then the
  game starts.
- The game's own check is running: Play waits for it up to 20 seconds, then
  asks as below.
- A transfer is running: an alert offers **Wait and sync** (the game starts
  when it finishes) or **Launch anyway**.
- The check failed (no network, for example): **Try again** or **Launch
  anyway**.
- Saves wait for a choice: **Choose** opens the game's page, or **Launch
  anyway**.

A start closes the app's own Steam connection, which cuts off checks of other
games. A check or transfer that ends this way is not a failure: the game counts
as not checked, and the start-up sync runs again after the session.
`env.MADEIRA_STEAM_CLOUD_RESUME = 0` keeps it as failed and lets Play ask at
once while a check runs, as before.

Steam can also say something about a request that is not its answer
(JobHeartbeat: still working; DestJobFailed: not run), or answer with a result
other than OK and an empty body. Neither is read as a file list: an empty list
would mean that every device save is new. A refused list copies nothing either
way. `env.MADEIRA_STEAM_JOB_REPLIES = 0` reads them as before.

Steam stores a file's content once. When it already has the content of a save,
its answer to an upload names no place to send it to; that file counts as
uploaded and is not sent or committed. `env.MADEIRA_STEAM_CLOUD_DEDUPE = 0`
stops the whole upload there, as before.

A start interrupts a running download between files, never inside one: each
file is written whole.

## What it does

1. Asks Steam for the app's cloud file list (`Cloud.GetAppFileChangelist`).
2. Maps each cloud path to a file of Madeira Dock's Wine prefix, through
   the `%Root%` placeholder of the path and the app's `ufs` product info:
   `GameInstall` is the game's folder, `WinAppDataLocalLow` and its
   siblings are under the Windows user folder: the profile the prefix's
   registry names (ProfileList's `ProfileImagePath`, where Wine points
   `%USERPROFILE%` and so the games; the template's is `C:\users\mythic`,
   not the unix user `mobile`), else the one named after `$USER`. At start
   Madeira makes that profile the unix user's (`ProfileUnification`): the
   registry's profile paths are rewritten to `C:\users\mobile` and the
   template profile's files are copied there, because a game Valve's client
   starts in a Madeira Dock session gets its environment from the account
   name and writes under `mobile` regardless. A path
   with no placeholder is under Steam's
   `userdata/<account>/<app>/remote`. Names are matched without regard to
   case. A path that would leave its folder is refused.
3. Compares SHA-1 and size, and also lists files matching the app's save
   patterns that the cloud does not have.
4. Looks each file up in its record of what was last identical on both
   sides (`steam-cloud-sync.json` in Application Support):
   - changed on one side only, or new on one side: copied to the other;
   - changed on both, or different with no record: **left alone**. The
     start-up check names the games, and the game's page shows each such
     save with both dates and sizes and asks which side to keep;
   - synced before and now missing on this device while the cloud still has
     it (a reset prefix, or the game deleted it): **a choice**, like a save
     that changed on both sides, and Play waits for it. Keeping the cloud's
     copy downloads it; keeping this device's state leaves it missing, which
     is recorded and not asked again unless the cloud's copy changes. Until
     the choice, a save of that name that appears on the device is a choice
     too, never uploaded over the cloud's copy unasked;
   - synced before and now missing in the cloud (deleted elsewhere): left
     alone, not sent back.

## Valve's client's file list

Files a game writes through the Steam Cloud API live in Steam's
`userdata/<account>/<app>/remote`, and Valve's client in a Madeira Dock
session shows the game only those its `remotecache.vdf` lists. That client
never downloads for the game (Madeira starts the game itself, so the launch
sync does not run), and with no list it answers that there are no saves:
Slay the Spire 2 then started a new profile over the progress Madeira had
downloaded, and that new profile was uploaded as a change made on the device.
So after every comparison, while no session runs, Madeira rewrites the list
from the device: a file identical to the cloud's is listed as synced at the
cloud's change number, one that differs or that only the device has keeps the
client's entry (or gets the one the client gives a file the game wrote), and
one that only the cloud has is left out. Log: `[steam-cloud] app=<id>
remotecache synced=<n> device-only=<n> dropped=<n>`.
`env.MADEIRA_STEAM_CLOUD_REMOTECACHE = 0` leaves the list as the client wrote
it, as before; the log says `[steam-cloud] remotecache off` once per app run.

Moving a game waits for its own cloud work only (not the launch-time check of
the other games); removing a drive waits for all of it. A check left at
"checking" without running no longer counts. A refusal logs
`[move] blocked: download=<bool> cloudBusy=<ids> deleting=<ids> checking=<ids>`.
`env.MADEIRA_MOVE_IGNORE_STALE_CLOUD = 0` brings the old, stricter wait back.

## Safety

- A downloaded file is checked against the SHA-1 in Steam's list before
  anything is written.
- Backups are kept where the Files app shows them, in
  `Madeira/Steam Cloud Backups/<game> (<App ID>)/<time>/`:
  - `device/` holds each device file a download replaced;
  - `cloud/` holds each cloud file an upload replaced. Steam keeps no copy
    of those, so Madeira downloads the cloud's copy (checked against its
    SHA-1) before the upload starts; if it cannot, nothing is uploaded.
- An upload over a differing cloud file only happens on the user's choice or
  when the record shows the cloud copy is the one this device last synced.
- Nothing is ever deleted in the cloud.

## Limits

- No download while a game runs, no upload except by the menu button, and no sync between pressing Play and the game
  starting: a cloud save newer than the device's that had not come down yet
  becomes a choice at the next start.
- A game whose Windows saves are redirected by a `rootoverrides` entry for
  Windows is compared and downloaded, but new device files there are not
  uploaded.
- Encrypted cloud files are not supported.
- Log tag `[steam-cloud]`: App IDs, counts and results; no file names or paths.

Profile migration copies files before it changes registry paths. The old profile stays as a recovery copy. A copy or backup failure stops the migration. The sync record is cleared before copying, so a changed save needs a new comparison.

### Unreadable local saves

A local save whose checksum cannot be read completely is not evidence of a
local change. Read errors discard the partial SHA-1, and an existing cloud/local
pair with no local checksum waits for a choice instead of being automatically
uploaded or downloaded. A local-only file without a checksum is not uploaded.
An empty, readable file still has its valid SHA-1 and follows normal sync rules.
