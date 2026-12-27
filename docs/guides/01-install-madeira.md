# Install Madeira and turn on JIT

You need an iPhone or iPad on iOS 26 or later and an Apple ID.

## 1. Download Madeira

<img src="clips/01-1.webp" width="600" alt="Download Madeira">

Get the **.ipa** from the [latest release](https://github.com/willfaust/Madeira/releases/latest).

## 2. Sign in to Levada

<img src="clips/01-2.webp" width="600" alt="Sign in to Levada">

**Already have SideStore or AltStore on the device? Skip Levada and go to step 4. Levada can break them.**

On a computer: get [Levada 0.2.2](https://github.com/camhoc/Levada/releases/tag/v0.2.2), connect your device with a cable, open Levada’s settings and add your Apple ID. Windows also needs [iTunes](https://support.apple.com/en-us/106372).

## 3. Install it

<img src="clips/01-3.webp" width="600" alt="Install it">

Import the **.ipa** and press **Install**.

## 4. Already have SideStore or AltStore?

<img src="clips/01-4.webp" width="300" alt="Already have SideStore or AltStore?">

Skip the first three steps. Open **Sources**, tap **+**, paste this address and install Madeira from there. New versions then show up by themselves.

```
https://raw.githubusercontent.com/camhoc/Madeira/main/apps.json
```

## 5. Trust the app

<img src="clips/01-5.webp" width="300" alt="Trust the app">

Only if iOS says the developer is not trusted. You do it once, in the Settings app.

## 6. Follow the setup

<img src="clips/01-6.webp" width="300" alt="Follow the setup">

You can skip any step and do it later.

## 7. Turn JIT on

<img src="clips/09-1.webp" width="300" alt="Turn JIT on">

Turn on the VPN first ([Guide 16](16-jit-with-wireguard.md)), then tap **Enable JIT** in Settings.

## 8. Add a game

<img src="clips/11-3.webp" width="300" alt="Add a game">

Or install one from the **Store** tab ([Guide 2](02-steam-sign-in.md)).

<details>
<summary><b>If it does not work</b></summary>

**Apple sign-in fails with error -20970 or -29004**  
Apple changed its sign-in on December 25, so older sideloading apps fail even with the right password. Too many tries can lock your Apple account, so update first, then sign in again:

- [Levada](https://github.com/camhoc/Levada/releases/tag/v0.2.2) 0.2.2
- [iloader](https://github.com/nab138/iloader/releases/latest) 2.4.8 or newer
- [SideInstaller](https://github.com/FrizzleM/SideInstaller/releases/latest) 2.7.1 or newer. Its first sign-in can take a few minutes.

**Couldn’t Enable JIT**  
Settings › JIT › Help with JIT has plain steps for the common problems. Check that the VPN is on (WireGuard, Guide 16, or LocalDevVPN) and the pairing file is imported. Madeira does not silently change methods after a failure.

**Memory+ shows Off**  
It depends on how this copy of Madeira was signed. JIT being on is the one that matters for playing.

**The app stopped opening after a week**  
A free Apple ID signs for 7 days. Refresh it with the same sideloading app that installed it. Games and saves are kept.

**“In-app” says it needs iOS 27**  
Pairing without a computer needs iOS 27 or later. On iOS 26 use a pairing file or StikDebug.

</details>

<details>
<summary><b>More details</b></summary>

From download to your first game. You need an iPhone or iPad on iOS 26 or later and an Apple ID.

### Download the IPA

Get the newest build from the **latest release** on [github.com/willfaust/Madeira](https://github.com/willfaust/Madeira/releases/latest). The file ends in **.ipa**.

### Sideload it

Install the IPA with your own Apple ID using SideStore, AltStore, Sideloadly or Levada. A free Apple ID signs the app for **7 days**, then it has to be refreshed.

### Follow the first-run setup

On first open Madeira walks you through: **Set up WireGuard** (the steps are on the page, and in Guide 16), **Set up JIT**, **Sign in to Steam**, **Prepare Madeira Dock** and **Get Game Parts** (Visual C++, .NET and more). Every step can be skipped and done later. In-app pairing needs iOS 27.

### Turn JIT on

Turn on the **WireGuard** tunnel first (Guide 16), or LocalDevVPN if you still have it. Then tap **Enable JIT** at the top of Settings. When it is on, the row reads **JIT On**. Tapping a game also turns JIT on by itself.

### Add a game

An empty Library offers **Go to Stores** (Steam, Epic, GOG, itch.io, EA app, Amazon Games, Xbox, see Guide 2 and Guide 11) and **Add a Game** for a Windows game folder you copied in. Your games and saves stay when you reinstall Madeira.

</details>

---
Clips marked Drawing are simplified. The others are the real app (Madeira 0.3.23) on a simulated iPhone, with example games. [All guides](README.md) · [one-page picture](01-install-madeira.png)
