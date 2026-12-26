# Find and install runtimes (Visual C++, .NET, sound, web pages)

Many games need Microsoft’s Visual C++ runtime. Madeira installs it without Windows. The same page has Wine Mono (.NET), XAudio2 for older games’ sound, and Wine Gecko (web pages in launchers).

## 1. Open Settings › Runtimes

All runtimes are on one page now: **Settings › Runtimes**. The first-run step **Get Game Parts** can install them for you.

<img src="clips/g06-1.webp" width="300" alt="Find and install runtimes (Visual C++, .NET, sound, web pages), step 1: Open Settings › Runtimes">

## 2. Visual C++ runtimes

Tap **Download and install**. Madeira downloads Microsoft’s installers and takes the runtime out of them on the device. Use Wi-Fi. Nothing restarts: the next game start uses it.

<img src="clips/g06-2.webp" width="300" alt="Find and install runtimes (Visual C++, .NET, sound, web pages), step 2: Visual C++ runtimes">

## 3. Installed

The row reads **Installed**. **Remove the runtime** sends games back to Wine’s own C++ runtime at their next start.

<img src="clips/g06-3.webp" width="300" alt="Find and install runtimes (Visual C++, .NET, sound, web pages), step 3: Installed">

## 4. Wine Mono, XAudio2 and Gecko

**.NET Framework** is Wine Mono, for .NET games. **DirectX audio (XAudio2)** is for older games with no sound. **Web pages in programs** is Wine Gecko, for launchers with built-in web pages. Each has its own install and remove buttons.

<img src="clips/g06-4.webp" width="300" alt="Find and install runtimes (Visual C++, .NET, sound, web pages), step 4: Wine Mono, XAudio2 and Gecko">

## If it does not work

**Download fails or stalls**  
Try again on Wi-Fi. The button changes to Try Again.

**Game still says a DLL is missing**  
Install the Visual C++ runtime, start the game again, then use Get Help (Guide 7) with the DLL name. The game’s Fixes page also has “Error about msvcp or the C++ runtime”.

**A runtime made things worse**  
Remove it. Games return to Wine’s own at the next start.

---
The clips are the real app screens (Madeira 0.3.6) on a simulated iPhone, with example games. [All guides](README.md)
