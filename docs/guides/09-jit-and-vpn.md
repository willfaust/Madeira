# JIT and the VPN: keeping games able to start

Games can only start while JIT is on.

## 1. See if JIT is on

<img src="clips/09-1.webp" width="300" alt="See if JIT is on">

If it is off, that row is the **Enable JIT** button.

## 2. Turn on the VPN

<img src="clips/09-2.webp" width="300" alt="Turn on the VPN">

On Wi-Fi: open SideStore, then turn on its tunnel in WireGuard. [Guide 16](16-jit-with-wireguard.md) sets it up once.

## 3. Pick the method

<img src="clips/09-3.webp" width="300" alt="Pick the method">

**Automatic** is right for most people.

## 4. Tap Play

<img src="clips/09-4.webp" width="300" alt="Tap Play">

Play turns JIT on by itself if it is off.

<details>
<summary><b>If it does not work</b></summary>

**“Couldn’t Enable JIT”**  
Turn the VPN on, check the pairing file, then try again. Where Madeira says “Connect LocalDevVPN”, the WireGuard tunnel counts too. Settings › JIT › Help with JIT walks through the usual causes. Madeira never silently switches methods.

**Free Apple ID: the app stops opening after a week**  
Signing lasts 7 days. Refresh with the same sideloading app. Settings shows a Signing row with the date when your copy is a 7-day one.

**JIT worked before and now it doesn’t**  
On Wi-Fi with the VPN on, open Settings › JIT › JIT setup, scroll to the bottom and tap **Reset Developer Disk Image**. Then tap **Check setup** and **Enable JIT**. It downloads the image again, so it needs internet.

</details>

<details>
<summary><b>More details</b></summary>

iOS only lets Madeira run Windows code while JIT is on. Madeira enables it with StikDebug or its built-in helper, through a VPN that stays inside your device: WireGuard, or LocalDevVPN if you still have it.

### Check the status

The top of **Settings** shows JIT and Memory+. When JIT is off, that row is the **Enable JIT** button. When it is on, the row reads **JIT On**.

### Turn on the VPN

Turn on the SideStore tunnel in **WireGuard** before you play, on Wi-Fi. **Guide 16** sets it up once. Still have LocalDevVPN? It keeps working: connect it instead. The **Madeira JIT shortcut** only works with LocalDevVPN.

### Choose the method

**JIT method**: Automatic, StikDebug or Built-in StikJIT. Automatic uses StikDebug when it is installed. **JIT setup** has pairing, Check setup and Reset Developer Disk Image. **Help with JIT** has plain steps.

### Play starts JIT

Starting a game turns JIT on by itself if needed (the button says **Starting JIT**), then starts the game. If JIT was turned on outside Madeira, Madeira offers its own Enable JIT instead of closing.

</details>

---
Clips marked Drawing are simplified. The others are the real app (Madeira 0.3.23) on a simulated iPhone, with example games. [All guides](README.md) · [one-page picture](09-jit-and-vpn.png)
