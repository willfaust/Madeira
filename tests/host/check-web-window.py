#!/usr/bin/env python3
"""[web-window] WebView2 pages shown by iOS: the switch, the log's privacy, the wire on both sides, the project entries.
With swiftc on PATH the app's real server (WebWindowCore.swift) also runs and is spoken to."""
import plistlib, re, shutil, socket, struct, subprocess, sys, tempfile
from pathlib import Path
from targets import main_project

R = Path(__file__).resolve().parents[2]
bad = 0
def read(p): return (R / p).read_text(encoding="utf-8")
def check(ok, what):
    global bad
    print(("ok   " if ok else "FAIL ") + what)
    bad += not ok

cpp, core, app = read("build/webwindow/madeira_webview2.cpp"), read("app/Madeira/WebWindowCore.swift"), read("app/Madeira/WebWindow.swift")
bridge, pbx = read("app/Madeira/WineProcessBridge.m"), main_project(read("app/Madeira.xcodeproj/project.pbxproj"))

# off = as before
begin = bridge[bridge.index("static void madeira_web_window_begin("):bridge.index("/* web-window end */")]
check(begin.index('if (!on || strcmp(on, "1")) return;') < begin.index("madeira_web_window_start(") < begin.index("setenv("), "only MADEIRA_WEB_WINDOW = 1 starts the server and changes the environment")
check(bridge.index("madeira_web_window_begin(NSBundle") < bridge.index("__wine_main(argc, argv);") < bridge.rindex("madeira_web_window_end();"), "set before the program starts, undone after it")
check(bridge.rindex("madeira_web_window_end();") < bridge.rindex("madeira_bepinex_restore();"), "undone before BepInEx's own entry")
check('strcasestr(cur, "webview2loader")' in begin, "a game's own webview2loader override wins")
row = re.findall(r'\("MADEIRA_WEB_WINDOW", "1", "([^"]*)"\)', read("app/Madeira/TestDefaults.swift"))
check(row == ["exe:bambu-studio.exe"], "on by itself for Bambu Studio only")
check('"env.MADEIRA_WEB_WINDOW", {' in read("build/tools/gen-config-catalog.py"), "the switch is in the config catalog")
check("webview2loader" not in read("build/tools/gen-config-catalog.py") and not (R / "app/Madeira/arm64ec-windows/webview2loader.dll").exists(), "the DLL is not in the folders every session links")

# nothing private in a log
logs = re.findall(r"\blog\((.*)\)\s*(?:\}.*)?$", app, re.M)
check(len(logs) >= 5, "the log lines are found")
for line in logs:
    text = line.replace('WebPaths.logName(web.url?.absoluteString ?? "")', "HOST")
    check(not re.search(r"absoluteString|\burl\b|title|cookie|json|text|field|key|address|localizedDescription|folder", text, re.I), "log line holds nothing private: " + line[:70])
check(not re.search(r"\b(print|NSLog|os_log|dprintf|debugPrint)\(", app + core), "the app part logs in one way only")
prints = re.findall(r"\b(?:fprintf|printf|OutputDebugString\w*|WriteFile)\([^;]*;", cpp)
check(len(prints) == 1 and "name.c_str()" in prints[0], "the Windows part logs one line, the program's name")
check(not re.search(r"dprintf\([^;]*(key|text|paths)", begin), "the bridge does not log the key or the port")

# the two sides agree
def names(text): return [n.lower().replace("_", "") for n in re.findall(r"\w+", text)]
enum = cpp[cpp.index("enum Op : uint8_t {"):]
enum = re.sub(r"//.*", "", enum[:enum.index("};")])
side = {}
n = 0
for m in re.finditer(r"OP_(\w+)(?: = (\d+))?", enum):
    n = int(m[2]) if m[2] else n + 1
    side[m[1].lower().replace("_", "")] = n
other = {}
for line in re.search(r"enum Op: UInt8 \{(.*?)\n    \}", core, re.S)[1].strip().splitlines():
    n = 0
    for m in re.finditer(r"(\w+)(?: = (\d+))?", line.replace("case", "", 1)):
        n = int(m[2]) if m[2] else n + 1
        other[m[1].lower()] = n
check(side == other and len(side) == 25, "both sides number the 25 operations alike")
exports = read("build/webwindow/madeira_webview2.def").split("EXPORTS")[1].split()
check(len(exports) == 5 and "CreateCoreWebView2EnvironmentWithOptions" in exports, "the loader's five functions")

# the build
check(read("tools/build-ipa.sh").index("setup-llvm-mingw.sh") < read("tools/build-ipa.sh").index("build/webwindow/build.sh"), "built after the toolchain is there")
for name, what in (("WebWindow.swift", "Sources"), ("WebWindowCore.swift", "Sources"), ("webwindow", "Resources")):
    check(len(re.findall(r"/\* %s in %s \*/" % (re.escape(name), what), pbx)) == 2 and len(re.findall(r"/\* %s \*/" % re.escape(name), pbx)) == 3, name + " is in the project")
ids = re.findall(r"^\t\t([0-9A-F]{8,24}) /\* .* = \{", pbx, re.M)
check(len(ids) == len(set(ids)), "no project id is used twice")
check(plistlib.loads((R / "app/Madeira/Info.plist").read_bytes()).get("NSAppTransportSecurity") == {"NSAllowsLocalNetworking": True}, "http only to this device and the local network")
check("Redistribution and use in source and binary forms" in read("app/Madeira/licenses/WebView2-SDK-BSD-3-Clause.txt"), "Microsoft's header licence is in the app")

# the real server
if shutil.which("swiftc") and sys.platform.startswith("linux"):
    with tempfile.TemporaryDirectory() as t:
        t = Path(t)
        (t / "main.swift").write_text(read("build/webwindow/test/browser.swift"))
        (t / "Core.swift").write_text(core)
        (t / "u").mkdir()
        (t / "u" / "main.swift").write_text('''
import Foundation
func want(_ ok: Bool, _ s: String) { print((ok ? "ok   " : "FAIL ") + s) }
want(WebPaths.logName("https://id.example.com/cb?code=SECRET#t") == "id.example.com", "a log names the host only")
want(WebPaths.logName("https://user:pw@h.example/x") == "h.example", "a log never holds a user name")
want(WebPaths.logName("file:///C:/Users/me/x.html") == "a page of the program" && WebPaths.logName("bambustudio://open?t=1") == "a web page", "other addresses are not named")
let d = URL(fileURLWithPath: CommandLine.arguments[1])
let f = WebPaths.windowsFile("file:///C:/program%20files/APP/Index.html?lang=en#a")
want(f?.path == "C:/program files/APP/Index.html" && f?.tail == "?lang=en#a", "a file address")
let hit = WebPaths.resolve(f!.path, drive: d)
want(hit?.path == d.path + "/Program Files/App/index.html", "names match without case")
want(WebPaths.resolve("C:/../../etc/passwd", drive: d) == nil, "no way out of the drive")
want(WebPaths.toWindows(hit!.absoluteString + "?a=1", drives: [("C", d)]) == "file:///C:/Program%20Files/App/index.html?a=1", "the program sees its own address")
want(WebScript.give(json: "1);alert(1") == nil, "only JSON goes into the page's script")
want(WebScript.json(true) == "true" && WebScript.json(nil) == "null" && WebScript.json("a\\"b") == "\\"a\\\\\\"b\\"", "script results are JSON")
want(WebFrame(body: [1, 0, 0]) == nil && WebFrame(body: [1, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 255, 255]) == nil, "broken frames are refused")
''')
        (t / "drive" / "Program Files" / "App").mkdir(parents=True)
        (t / "drive" / "Program Files" / "App" / "index.html").write_text("x")
        for out, main in (("unit", t / "u" / "main.swift"), ("browser", t / "main.swift")):
            b = subprocess.run(["swiftc", "-o", str(t / out), str(main), str(t / "Core.swift")], capture_output=True, text=True)
            check(b.returncode == 0, out + " compiles" + b.stderr[-1500:])
        u = subprocess.run([str(t / "unit"), str(t / "drive")], capture_output=True, text=True).stdout
        print(u, end="")
        bad += u.count("FAIL ") + (u.count("ok   ") != 10)
        p = subprocess.Popen([str(t / "browser")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        try:
            port, key = int(p.stdout.readline().split()[1]), p.stdout.readline().split()[1]
            def frame(op, view, ident, *f):
                b = struct.pack("<BII", op, view, ident) + b"".join(struct.pack("<I", len(x.encode())) + x.encode() for x in f)
                return struct.pack("<I", len(b)) + b
            def talk(*frames):
                s = socket.create_connection(("127.0.0.1", port), 5)
                s.sendall(b"".join(frames))
                s.settimeout(5)
                try: return s.recv(4096)
                except OSError: return b""
                finally: s.close()
            create = frame(2, 1, 7, "C:\\d", "0", "")
            check(talk(frame(1, 0, 1, key, "a.exe", "C:\\a"), create) == frame(65, 1, 7, "1"), "the right key opens a page")
            check(talk(frame(1, 0, 1, "0" * len(key), "a.exe", "C:\\a"), create) == b"", "a wrong key is cut off")
            check(talk(create) == b"", "no key is cut off")
            check(talk(struct.pack("<I", 1 << 30)) == b"", "a huge first frame is cut off")
        finally:
            p.kill()
else:
    print("skipped: the server (needs Linux and swiftc)")
print("check-web-window:", "FAILED" if bad else "passed")
sys.exit(1 if bad else 0)
