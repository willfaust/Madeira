# JIT with WireGuard (instead of LocalDevVPN)

LocalDevVPN is no longer in the App Store. The free WireGuard app does the same job together with SideStore. You need SideStore 0.7.0 or newer already set up on this device, and Wi-Fi.

## 1. Install WireGuard

Get **WireGuard** from the App Store.

## 2. Send it SideStore’s profile

In **SideStore** open **Settings › User Customizations**. Tap the share button next to **Export WireGuard Config**, choose **WireGuard**, and allow it to add a VPN.

## 3. Turn on EMProxy

On the same page turn on **EMProxy (WireGuard) Server** and tap **Restart Now**. SideStore closes. Open it again.

## 4. Turn on the tunnel

Open **WireGuard** and turn on the **SideStore** tunnel. Only one VPN can be on at a time.

## 5. Enable JIT in Madeira

Leave SideStore open in the background; don’t swipe it away. Go to Madeira and tap **Enable JIT**. First time? Pair first in **Settings › JIT › JIT setup** (Guide 9).

<img src="clips/g16-3.webp" width="300" alt="JIT with WireGuard (instead of LocalDevVPN), step 5: Enable JIT in Madeira">

## If it does not work

**Madeira can’t reach this device**  
Check Wi-Fi, that the tunnel is on, and that SideStore is still open. Then in SideStore open Settings › Developer Options and tap **Start EMProxy**. Where Madeira says “Connect LocalDevVPN”, the WireGuard tunnel counts too.

**JIT worked before and now it doesn’t**  
On Wi-Fi, open Madeira’s Settings › JIT › JIT setup, scroll to the bottom and tap **Reset Developer Disk Image**. Then tap **Check setup** and **Enable JIT**.

**On cellular or in Airplane Mode**  
WireGuard needs Wi-Fi for this and turns itself off without a network. LocalDevVPN, if it is still on your device, also works without one.

**Already have LocalDevVPN**  
Keep it. It still works, and you don’t need WireGuard. Don’t delete it: you may not be able to get it back.

---
The clips are the real app screens (Madeira 0.3.6) on a simulated iPhone, with example games. [All guides](README.md)
