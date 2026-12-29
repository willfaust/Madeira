# JIT with WireGuard (instead of LocalDevVPN)

Set this up once. You need SideStore 0.7.0 or newer, and Wi-Fi.

## 1. Get WireGuard

<img src="clips/16-1.webp" width="300" alt="Get WireGuard">

It is free in the App Store.

## 2. Send it the config

<img src="clips/16-2.webp" width="300" alt="Send it the config">

In **SideStore › Settings › User Customizations**.

## 3. Turn on EMProxy

<img src="clips/16-3.webp" width="300" alt="Turn on EMProxy">

SideStore closes. Open it again.

## 4. Turn on the tunnel

<img src="clips/16-4.webp" width="300" alt="Turn on the tunnel">

Open SideStore first and leave it open in the background.

## 5. Enable JIT

<img src="clips/09-1.webp" width="300" alt="Enable JIT">

First time? Pair first in **Settings › JIT › JIT setup**.

<details>
<summary><b>If it does not work</b></summary>

**Madeira can’t reach this device**  
Check Wi-Fi, that the tunnel is on, and that SideStore is still open. Then in SideStore open Settings › Developer Options and tap **Start EMProxy**. Where Madeira says “Connect LocalDevVPN”, the WireGuard tunnel counts too.

**JIT worked before and now it doesn’t**  
On Wi-Fi, open Madeira’s Settings › JIT › JIT setup, scroll to the bottom and tap **Reset Developer Disk Image**. Then tap **Check setup** and **Enable JIT**.

**On cellular or in Airplane Mode**  
WireGuard needs Wi-Fi for this and turns itself off without a network. LocalDevVPN, if it is still on your device, also works without one.

**Already have LocalDevVPN**  
Keep it. It still works, and you don’t need WireGuard. Don’t delete it: you may not be able to get it back.

</details>

<details>
<summary><b>More details</b></summary>

LocalDevVPN is no longer in the App Store. The free WireGuard app does the same job together with SideStore. You need SideStore 0.7.0 or newer already set up on this device, and Wi-Fi.

### Install WireGuard

Get **WireGuard** from the App Store.

### Send it SideStore’s profile

In **SideStore** open **Settings › User Customizations**. Tap the share button next to **Export WireGuard Config**, choose **WireGuard**, and allow it to add a VPN.

### Turn on EMProxy

On the same page turn on **EMProxy (WireGuard) Server** and tap **Restart Now**. SideStore closes. Open it again.

### Turn on the tunnel

Open **WireGuard** and turn on the **SideStore** tunnel. Only one VPN can be on at a time.

### Enable JIT in Madeira

Leave SideStore open in the background; don’t swipe it away. Go to Madeira and tap **Enable JIT**. First time? Pair first in **Settings › JIT › JIT setup** (Guide 9).

</details>

---
Clips marked Drawing are simplified. The others are the real app (Madeira 0.3.23) on a simulated iPhone, with example games. [All guides](README.md) · [one-page picture](16-jit-with-wireguard.png)
