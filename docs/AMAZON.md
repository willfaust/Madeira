# Amazon Games

Stores › Amazon Games, and Settings › Amazon Games: sign in, see the PC games of the account
(also the ones claimed with Prime), install, update, repair and uninstall them. On by default;
`env.MADEIRA_AMAZON = 0` turns it off (installed files stay).

## How it works

- **Sign-in** (`app/Madeira/SwiftAmazon/AmazonAuth.swift`, `AmazonSignInView`): the player signs in
  on Amazon's own page, in a private web view. Madeira reads only the one-use code at the end and
  registers this device with Amazon the way the Amazon Games app does (PKCE, `api.amazon.com`). No
  account or server of Madeira's is involved. The tokens are in one Keychain item of this device
  only. Signing out deletes them and tells Amazon the device is gone.
- **Library** (`SwiftAmazon/AmazonAPI.swift`): `gaming.amazon.com/api/distribution`, the account's
  entitlements without in-game items, and the live build ids for the update check.
- **Downloads** (`AmazonInstall`, `SwiftAmazon/AmazonManifest.swift`): the build's file list is
  signed by Amazon and refused when the signature does not match; every file is checked against its
  SHA-256. Games go to `C:\Amazon\<title>_<id>`. Files of 32 MB and more arrive in 16 MB pieces and
  continue where they stopped. An update is complete and checked before the first installed file
  changes; then files the new build no longer has are removed. Files the game or the player made
  stay. Downloads pause for a game session and in the background.
- **Starting a game**: the program, arguments and working folder come from the game's own
  `fuel.json`. The entry starts like a program added by hand, on Wine iOS or Wine Linux, and needs
  no sign-in.

The files are the ones Amazon serves the account, unchanged. Madeira removes no protection.

## What it does not do

- There is no Amazon Games app and no stand-in for it. A game that asks that app for something
  (Amazon's Fuel SDK: online play, achievements) may not start or may miss that part.
- `PostInstall` programs of `fuel.json` (Visual C++, DirectX and similar) are not run; Settings ›
  Runtimes has the usual ones.
- No download size before the download starts: Amazon's answer names it only in the file list.

## Privacy

`[amazon]` and `[amazon-download]` log lines hold counts, sizes, states, the game's product id and
the first characters of a build id: no token, code, address, device id, entitlement or account
name. `PrivacyScrub.swift` also hides Amazon tokens, sign-in codes, device ids and signed download
addresses from anything a player shares, should another line ever hold one.

## Origin

`SwiftAmazon/` is taken from [Porthole](https://github.com/tylerkaska112/Porthole) (commit 99ec315,
GPL-3.0-or-later) by way of BCD by thebcd69, and modified for Madeira. The protocol follows
[Nile](https://github.com/imLinguin/nile) (GPL-3.0); no Nile code is included.
`AmazonLibrary.swift` and `AmazonGames.swift` are Madeira's own, shaped like its EA store.

## Checks

`python3 tests/host/check-amazon-store.py` builds the store with a stand-in for Amazon and drives
sign-in, install, pause, resume, update, repair, cancel, uninstall and sign-out. It never contacts
Amazon.
