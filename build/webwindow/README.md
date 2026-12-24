# Web window: WebView2 pages shown by iOS

Programs that show web pages with Microsoft Edge WebView2 (Bambu Studio's home page and sign-in, launchers, installers)
load `WebView2Loader.dll` and ask it for a browser. Microsoft's browser cannot start in a session here: it reserves six
32 GB blocks of address space on 32 GB boundaries, and there is room for two (measured with runtime 159 under Wine
11.23, December 2026). So the program gets this folder's `webview2loader.dll` instead, and iOS's own WebKit shows the page
over the program's window.

| Part | Where |
|---|---|
| The loader and the WebView2 objects the program uses | `madeira_webview2.cpp` (`gen-stubs.py` writes `webview2_stubs.h` from Microsoft's SDK header) |
| Server, wire format, addresses, page scripts | `app/Madeira/WebWindowCore.swift` |
| The page on the screen | `app/Madeira/WebWindow.swift` |
| The switch | `madeira_web_window_begin` / `_end` in `app/Madeira/WineProcessBridge.m` |

**Switch:** `env.MADEIRA_WEB_WINDOW = 1`, on by itself only for `bambu-studio.exe` (`TestDefaults.moreGames`). `0` in a
game's own config turns it off: nothing listens, the DLL's folder is in no search path, and the program finds what it found before.

**Privacy.** The app listens on 127.0.0.1 on a random port and cuts off anyone whose first frame lacks the session's
random key. Passwords are typed into WebKit, not into Madeira. Page addresses, messages, scripts and cookies pass between
page and program, as with WebView2, and are never logged: a log line holds a program name, a host name and numbers.
Cookies stay in WebKit's store on the device, one store for each program and data folder.

## Wire

Both ways: `u32 length | u8 op | u32 view | u32 id | fields`, little-endian; a field is `u32 length | UTF-8`. At most 64 MB.

Program to app: 1 HELLO key, program, folder. 2 CREATE data folder, private, browser arguments. 3 CLOSE. 4 BOUNDS whole
`x,y,w,h` on the guest's screen, visible part, shown, zoom x 1000, then the windows that lie over it. 5 NAVIGATE. 6 HTML.
7 SCRIPT. 8 ADD_SCRIPT. 9 REMOVE_SCRIPT. 10 POST `json`/`text`, text. 11 GO `back`/`forward`/`reload`/`stop`. 12 SETTING
name, value. 13 ANSWER. 14 COOKIES `get`/`set`/`delete`/`delete-for`/`clear`. 15 FOCUS.

App to program: 65 RESULT. 66 NAV_START address, user, redirect, main frame, number (wants ANSWER `go`/`stop`).
67 NAV_DONE ok, error status, HTTP status. 68 STATE address, title, back, forward, new document. 69 MESSAGE JSON, is a
string, string, address. 70 NEW_WINDOW address, name, user (wants ANSWER `handled`/`popup`/`view:N`). 71 DOM_LOADED.
72 CLOSE_ASKED. 73 FAILED `page`/`app`. 74 COMMIT.

## Not done

- Programs with the loader built in: they look for Microsoft's runtime in the registry and do not load this DLL.
- Answering the page's web requests (`WebResourceRequested`), virtual host names for folders, host objects, downloads,
  DevTools, printing, messages from inner frames. The calls exist and fail or do nothing.
- A page's request headers are not known to the program.

## Tests

`tests/host/check-web-window.py` (every computer) and `test/run.sh` (a computer with Wine: a program goes through a whole
visit against the app's real server).
