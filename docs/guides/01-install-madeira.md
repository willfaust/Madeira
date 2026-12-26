# Install Madeira and turn on JIT

From download to your first game. You need an iPhone or iPad on iOS 26 or later and an Apple ID.

## 1. Download the IPA

Get the newest build from the **latest release** on [github.com/willfaust/Madeira](https://github.com/willfaust/Madeira/releases/latest). The file ends in **.ipa**.

## 2. Sideload it

With **SideStore** or **AltStore** you can skip the download: open **Sources**, tap **+**, paste this address and install Madeira from there. New versions then show up by themselves.

```
https://raw.githubusercontent.com/camhoc/Madeira/main/apps.json
```

Install the IPA with your own Apple ID using SideStore, AltStore, Sideloadly or Plume. A free Apple ID signs the app for **7 days**, then it has to be refreshed.

## 3. Follow the first-run setup

On first open Madeira walks you through: **Install LocalDevVPN** (no longer in the App Store: tap **I’ll do this later** and use WireGuard, Guide 16), **Set up JIT**, **Sign in to Steam**, **Prepare Madeira Dock** and **Get Game Parts** (Visual C++, .NET and more). Every step can be skipped and done later. In-app pairing needs iOS 27.

<img src="clips/g01-3.webp" width="300" alt="Install Madeira and turn on JIT, step 3: Follow the first-run setup">

## 4. Turn JIT on

Turn on the **WireGuard** tunnel first (Guide 16), or LocalDevVPN if you still have it. Then tap **Enable JIT** at the top of Settings, or the **Enable JIT** pill on the Library. When it is on, the row reads **JIT On**. Tapping a game also turns JIT on by itself.

## 5. Add a game

An empty Library offers **Go to Stores** (Steam, Epic, GOG, itch.io, EA app, Amazon Games, Xbox, see Guide 2 and Guide 11) and **Add a Game** for a Windows game folder you copied in. Your games and saves stay when you reinstall Madeira.

<img src="clips/g11-4.webp" width="300" alt="Install Madeira and turn on JIT, step 5: Add a game">

## If it does not work

**Couldn’t Enable JIT**  
Settings › JIT › Help with JIT has plain steps for the common problems. Check that the VPN is on (WireGuard, Guide 16, or LocalDevVPN) and the pairing file is imported. Madeira does not silently change methods after a failure.

**Memory+ shows Off**  
JIT still works, but iOS gives this copy about half the memory, so many games close while they start. [Guide 17](17-memory-plus.md) shows how to turn Memory+ on.

**The app stopped opening after a week**  
A free Apple ID signs for 7 days. Refresh it with the same sideloading app that installed it. Games and saves are kept.

**“In-app” says it needs iOS 27**  
Pairing without a computer needs iOS 27 or later. On iOS 26 use a pairing file or StikDebug.

---
The clips are the real app screens (Madeira 0.3.6) on a simulated iPhone, with example games. [All guides](README.md)
