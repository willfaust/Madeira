#!/usr/bin/env python3
# Portions copyright 2026 thebcd69 (BCD): code taken from pull requests willfaust/Madeira#337 to #346 (thebcd69, 2026-10-15) and https://github.com/thebcd69/bcd-games
# under GPL-3.0-or-later and modified for Madeira in October and November 2026. See THIRD-PARTY-NOTICES.md.
"""Generate app/MadeiraAppStore/ConfigCatalog.generated.swift: every option the App Store target
reads (docs/WEB_ENGINE.md). build/tools/gen-config-catalog.py makes the other target's; what an
option is called and what its note says comes from there.

The scan covers the sources that target has (shared ones as it compiles them), the engine's
Wine and DXMT (engine/setup.sh) and Madeira Dock.

    engine/tools/gen-config-catalog.py           rewrite the Swift catalog
    engine/tools/gen-config-catalog.py --check   exit 1 if it is out of date
"""
import importlib.util, os, re, subprocess, sys

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
OUT = os.path.join(ROOT, "app", "MadeiraAppStore", "ConfigCatalog.generated.swift")
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("main_catalog", os.path.join(ROOT, "build", "tools", "gen-config-catalog.py"))
main = importlib.util.module_from_spec(spec)
spec.loader.exec_module(main)

REPOS = {
    ".": ["build/madeira_cfg.h", "app/Madeira", "app/MadeiraAppStore", "madeira-d3d12/src", "engine/host"],
    "engine/deps/dxmt": ["src"],
    "engine/deps/wine": ["dlls", "server"],
    "madeira-dock": ["src"],
}
EXT = (".c", ".h", ".m", ".mm", ".cpp", ".hpp", ".cc", ".inl", ".swift")
SKIP = ("/host-tests/", "/ffmpeg/", "ConfigCatalog.generated.swift")

ENV = re.compile(r'\b(getenv|GetEnvironmentVariable[AW]?|env::getEnvVar|madeiraSwitch|EnvNum|'
                 r'madeira_switch_for_caller|mad_env_is_zero|flag|envFlag|ios_srv_switch|setting)\(\s*L?"((?:MADEIRA|DXMT|MYTHIC)_[A-Z0-9_]+)"'
                 r'\s*(?:,\s*(?:fallback:|default:)?\s*([^,)]+))?')

# Options that something still looks up but that do nothing: what the native engine
# had and the web engine hasn't (synchronization engines, a HID controller,
# Vulkan), and what the app sets for one launch by itself.
NO_EFFECT = {
    "inproc-sync", "real-suspend", "vram-count-donor", "env.MADEIRA_FASTSYNC", "env.MADEIRA_CFG_EARLY_DOCS",
    "env.MADEIRA_DXGI_VK_SWAPCHAIN", "env.MADEIRA_PAD_MODE", "env.MADEIRA_HIDPAD_XINPUT", "env.MADEIRA_HIDPAD_AUTO_GENERIC",
    "env.MADEIRA_STORE_STEAM_IDENTITY", "env.MADEIRA_X64_GRAPHICS_ENTRY", "env.MADEIRA_DOCK_SESSION",
    "env.MADEIRA_NO_STEAM_IDENTITY", "env.MADEIRA_STEAM_APPID", "env.MADEIRA_STEAM_APPPATH", "env.MADEIRA_WORKDIR",
    "env.MADEIRA_GPU_VENDOR", "env.MADEIRA_GPU_DEVICE", "env.MADEIRA_GPU_NAME", "env.",
}

# The switches this target turns off unless madeira.cfg has them (EngineDefaults, StandIns.swift).
OFF = ["env." + name for name in re.findall(r'"(MADEIRA_\w+)"', open(os.path.join(ROOT, "app", "MadeiraAppStore", "StandIns.swift")).read()
                                            .split("static let off = [")[1].split("]")[0])]

# What is this engine's own, or different with it.
OWN = {
    "engine-tune": {
        "title": "Engine tuning (JSON)",
        "note": "Changes any of the engine page's own settings (TUNE in engine/kernel/linux/web/session.js), to try something without a "
                "build: {\"workers\":{\"shared\":2}}. Read at session start; the game's own file wins."},
    "env.MADEIRA_CPU_COUNT": {
        "kind": "int", "default": "4", "sources": ["engine/host/Launch.swift"],
        "note": "How many processors a program sees, 1 to 16."},
    "env.MADEIRA_WAIT_CHILDREN": {
        "kind": "bool", "default": "1", "sources": ["engine/host/Launch.swift"],
        "note": "The session goes on when its program ends but left others running, as launchers do. 0: it ends with its program."},
    "env.MADEIRA_SERVICES": {
        "kind": "bool", "default": "0", "sources": ["engine/host/Launch.swift"],
        "note": "1: Windows' services run from the session's start, not once a program asks for one. They take memory."},
    "env.MADEIRA_UNREAL_RHI_THREAD": {
        "category": "Direct3D 9/10/11 (DXMT)", "title": "Unreal Engine: Direct3D 11 on a thread of its own", "kind": "bool", "default": "1",
        "sources": ["dxmt/src/d3d11/remote/d3d_guest_device.inl"],
        "note": "On by default. Unreal Engine makes its Direct3D 12 calls on a thread of their own, but its Direct3D 11 calls on the thread "
                "that prepares them. This turns the engine's own switch on for Direct3D 11 too, for 64-bit games: up to a tenth more frames "
                "where the processor is the limit. It changes nothing on disk, and leaves games with an anti-cheat alone. 0: as the game has "
                "it, for one that flickers or crashes; the argument -norhithread does the same. Read when the game makes its device."},
    "d3d11": {
        "category": "Direct3D 9/10/11 (DXMT)", "title": "Where Direct3D 11 runs", "kind": "choice", "default": "",
        "choices": [("", "In the app (default)"), ("guest", "With the game's code")],
        "note": "Unset: 64-bit programs' Direct3D 11 calls go to DXMT in the app, compiled for this device. guest: DXMT runs with the game, "
                "translated like it, as Direct3D 9 and 10 do; slower, for a game with wrong graphics. Read at session start; the game's own "
                "file wins."},
    "env.MADEIRA_DINPUT_PAD": {
        "category": "Controllers", "kind": "bool", "default": "0", "sources": ["wine/dlls/dinput/joystick_host.c"],
        "note": "1: the first controller is a DirectInput joystick too, for games older than XInput. A game that reads both sees two."},
    "env.MADEIRA_WGI_HOST_PADS": {
        "category": "Controllers", "kind": "bool", "default": "1", "sources": ["wine/dlls/windows.gaming.input/provider.c"],
        "note": "Controllers are Windows.Gaming.Input gamepads too. 0: XInput only."},
    "env.DXMT_ENABLE_NVEXT": {
        "note": "1: DXGI names NVIDIA as the vendor and DXMT's NVAPI answers. Per game: Game details > Report an NVIDIA GPU, which also sets "
                "the matching DXGI device id."},
}


def category(path):
    p = path.replace("\\", "/")
    rules = [
        ("madeira-d3d12", "Direct3D 12"), ("dxmt", "Direct3D 9/10/11 (DXMT)"),
        ("madeira-dock", "Steam & Dock"), ("win32u", "Windows, display & input"), ("host/ui", "Windows, display & input"),
        ("Winios", "Windows, display & input"), ("Input", "Windows, display & input"), ("Gamepad", "Controllers"),
        ("Touch", "Controllers"), ("dinput", "Controllers"), ("xinput", "Controllers"),
        ("Steam", "Steam & Dock"), ("Dock", "Steam & Dock"), ("Onboarding", "Steam & Dock"),
        ("Library", "App & front end"), ("FPSOverlay", "App & front end"), ("app/Madeira", "App & front end"),
        ("engine/", "Engine"), ("wine/", "Wine"), ("build/", "Engine"),
    ]
    for needle, name in rules:
        if needle in p:
            return name
    return "Other"


def sources():
    """The files of app/Madeira that the target compiles."""
    text = open(os.path.join(ROOT, "app", "Madeira.xcodeproj", "project.pbxproj")).read()
    objects = {m[1]: m[0] for m in re.finditer(r'^\t\t(\w+)(?: /\*[^\n]*?\*/)? = \{\n.*?^\t\t\};\n', text, re.S | re.M)}
    target = next(o for o in objects.values() if "isa = PBXNativeTarget" in o and "\t\t\tname = MadeiraAppStore;" in o)
    files = objects[re.search(r'(\w+) /\* Sources \*/', target)[1]]
    return set(re.findall(r'/\* (.*?) in Sources', files))


def compiled(text):
    """A source file as the target has it: MADEIRA_WEB_ENGINE set (blank lines keep the numbers)."""
    out, stack = [], []
    for line in text.split("\n"):
        s = line.strip()
        ours = s in ("#if MADEIRA_WEB_ENGINE", "#if !MADEIRA_WEB_ENGINE")
        if ours:
            stack.append([True, s == "#if MADEIRA_WEB_ENGINE"])
        elif re.match(r"#\s*if", s):
            stack.append([False, True])
        elif re.match(r"#\s*else\b", s) and stack and stack[-1][0]:
            stack[-1][1] = not stack[-1][1]
        elif re.match(r"#\s*endif", s) and stack:
            stack.pop()
        out.append(line if all(holds for _, holds in stack) else "")
    return "\n".join(out)


def scan():
    opts, own = {}, sources()
    for repo, dirs in REPOS.items():
        base = os.path.join(ROOT, repo)
        if not os.path.isdir(base):
            continue
        out = subprocess.run(["git", "-C", base, "ls-files", "-co", "--exclude-standard", "--"] + dirs,
                             capture_output=True, text=True).stdout.split()
        for rel in out:
            path = os.path.normpath(os.path.join(repo, rel))
            if path.startswith("app/Madeira/") and not path.endswith(".h") and os.path.basename(path) not in own:
                continue
            if not path.endswith(EXT) or any(s in path for s in SKIP):
                continue
            try:
                txt = compiled(open(os.path.join(ROOT, path), errors="ignore").read())
            except OSError:
                continue
            path = path.removeprefix("engine/deps/")
            lines = txt.split("\n")
            for pat, is_env in ((main.CFG, False), (ENV, True)):
                for m in pat.finditer(txt):
                    reader, name, arg = m.group(1), m.group(2), (m.group(3) or "").strip()
                    if is_env or reader == "MadeiraConfig.flag":
                        key = "env." + name
                    else:
                        key = name
                    ln = txt.count("\n", 0, m.start())
                    kind = "bool" if reader in main.BOOL_READERS else "int" if reader in main.INT_READERS else "text"
                    dflt = ""
                    if reader in ("madeira_cfg_int", "madeira_cfg_bool", "mad_cfg_int_pe"):
                        dflt = arg if re.fullmatch(r'-?\d+|0x[0-9a-fA-F]+', arg or "") else ""
                    elif reader in ("MadeiraConfig.flag", "flag", "envFlag"):
                        dflt = "0" if arg.endswith("false") else "1" if (not arg or arg.endswith("true")) else ""
                    elif reader in ("madeiraSwitch", "madeira_switch_for_caller"):
                        dflt = "32-bit only"
                    elif reader == "MadeiraConfig.bool":
                        dflt = "1" if arg.endswith("true") else "0"
                    o = opts.setdefault(key, {"key": key, "kind": kind, "default": dflt, "sites": []})
                    if o["kind"] == "text" and kind != "text":
                        o["kind"] = kind
                    if not o["default"] and dflt:
                        o["default"] = dflt
                    o["sites"].append((path, ln + 1, main.comment_near(lines, ln)))
    # The engine code that acts on an option describes it better than the
    # Settings UI that merely reads it back: prefer sites outside app/.
    for o in opts.values():
        sites = sorted(o.pop("sites"), key=lambda s: (s[0].startswith("app/"), s[0], s[1]))
        o["category"] = category(sites[0][0])
        o["note"] = next((n for _, _, n in sites if n), "")
        files = []
        for p, _, _ in sites:                 # file names only: line numbers would make
            if p not in files:                # the catalog stale on every unrelated edit
                files.append(p)
        o["sources"] = files[:3]
    for key in NO_EFFECT:
        opts.pop(key, None)
    for key, extra in main.OVERLAY.items():   # titles and notes, for what this target reads
        if key in opts:
            opts[key].update({k: v for k, v in extra.items() if k not in ("sources", "category")})
    for key, extra in OWN.items():
        opts.setdefault(key, {"key": key, "kind": "text", "default": "", "category": "Engine", "note": "", "sources": []}).update(extra)
    for key in OFF:
        if key in opts:
            opts[key]["default"] = "0"
    return [opts[k] for k in sorted(opts, key=lambda k: (opts[k]["category"], k.lower()))]


def render(opts):
    return main.render(opts).replace("Generated by build/tools/", "Generated by engine/tools/").replace(
        "run the script (tests/host/check-config-catalog.py fails when stale)", "run the script (--check says when it's stale)")


if __name__ == "__main__":
    text = render(scan())
    if "--check" not in sys.argv:
        open(OUT, "w").write(text)
        print(f"wrote {OUT}")
    elif not os.path.exists(OUT) or open(OUT).read() != text:
        sys.exit("ConfigCatalog.generated.swift is out of date: run engine/tools/gen-config-catalog.py")
    else:
        print("ConfigCatalog.generated.swift is current")
