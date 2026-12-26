# Find and install runtimes (Visual C++, .NET, sound, web pages)

Some games need these Microsoft parts.

## 1. Open Runtimes

<img src="clips/g06-1.webp" width="300" alt="Open Runtimes">

**Settings › Runtimes**.

## 2. Install Visual C++

<img src="clips/g06-2.webp" width="300" alt="Install Visual C++">

Most games need this one. Use Wi-Fi.

## 3. Done

<img src="clips/g06-3.webp" width="300" alt="Done">

The next game start uses it.

## 4. The others

<img src="clips/g06-4.webp" width="300" alt="The others">

Wine Mono for .NET games, XAudio2 for missing sound.

<details>
<summary><b>If it does not work</b></summary>

**Download fails or stalls**  
Try again on Wi-Fi. The button changes to Try Again.

**Game still says a DLL is missing**  
Install the Visual C++ runtime, start the game again, then use Get Help (Guide 7) with the DLL name. The game’s Fixes page also has “Error about msvcp or the C++ runtime”.

**A runtime made things worse**  
Remove it. Games return to Wine’s own at the next start.

</details>

<details>
<summary><b>More details</b></summary>

Many games need Microsoft’s Visual C++ runtime. Madeira installs it without Windows. The same page has Wine Mono (.NET), XAudio2 for older games’ sound, and Wine Gecko (web pages in launchers).

### Open Settings › Runtimes

All runtimes are on one page now: **Settings › Runtimes**. The first-run step **Get Game Parts** can install them for you.

### Visual C++ runtimes

Tap **Download and install**. Madeira downloads Microsoft’s installers and takes the runtime out of them on the device. Use Wi-Fi. Nothing restarts: the next game start uses it.

### Installed

The row reads **Installed**. **Remove the runtime** sends games back to Wine’s own C++ runtime at their next start.

### Wine Mono, XAudio2 and Gecko

**.NET Framework** is Wine Mono, for .NET games. **DirectX audio (XAudio2)** is for older games with no sound. **Web pages in programs** is Wine Gecko, for launchers with built-in web pages. Each has its own install and remove buttons.

</details>

---
The clips are the real app (Madeira 0.3.13) on a simulated iPhone, with example games. [All guides](README.md) · [one-page picture](06-runtimes.png)
