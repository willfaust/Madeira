#!/usr/bin/env python3
"""Host check for compat-page: Settings > Game compatibility (app/Madeira/CompatibilityPage.swift).

Usage: python3 tests/host/check-compat-page.py [repo root]

1. The page is in the Xcode project, in Settings' Games group, and has its off line.
2. It sends nothing, and does not show a result's source.
3. The list says a build for every result, and nothing a player should not see: no names, IDs,
   device model numbers, links, addresses or log file names.
4. With swiftc on the path: the page's own search and its pick of a result, run on the real list.
"""
import json, os, re, shutil, subprocess, sys, tempfile
from targets import main_project

root = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", ".."))
fails = 0


def ok(cond, msg):
    global fails
    print(("PASS " if cond else "FAIL ") + msg)
    fails += (not cond)


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8") as f:
        return f.read()


page = read("app/Madeira/CompatibilityPage.swift")
settings = read("app/Madeira/SettingsPages.swift")
status = read("app/Madeira/RunStatus.swift")
project = main_project(read("app/Madeira.xcodeproj/project.pbxproj"))

# 1. in the app
ok(project.count("/* CompatibilityPage.swift in Sources */") == 2 and project.count("/* CompatibilityPage.swift */") == 3,
   "CompatibilityPage.swift is compiled into the app")
ok(settings.count(".compatibility") >= 6 and '("Games", [.compatibility,' in settings
   and "case .compatibility: CompatibilitySection()" in settings, "Settings lists the page and opens it")
ok('MadeiraConfig.flag("MADEIRA_COMPAT_PAGE")' in page and "case .compatibility: return CompatibilityPage.shown" in settings,
   "env.MADEIRA_COMPAT_PAGE = 0 takes the page away (on by default)")

# 2. nothing leaves the device
code = re.sub(r"//[^\n]*", "", page)
ok(not re.search(r"URLSession|URLRequest|https?:|GetHelp|UIPasteboard|ShareLink", code), "the page sends nothing")
ok(".source" not in code, "a result's source is not shown")

# 3. the list
games = json.loads(read("app/Madeira/run-status.json"))["games"]
results = [(g["title"], r) for g in games for r in g["results"]]
ok(len(games) > 300 and all(r["build"].strip() and r["summary"].strip() for _, r in results),
   f"{len(games)} games, and every one of {len(results)} results says its build and what was seen")
private = re.compile(r"@|https?:|0x[0-9a-f]{3}|iP(hone|ad)\d|\bMD-[A-Z]|\bBCD\b|thebcd|\bhis\b|\.txt|\.dll", re.I)
bad = [f"{t}: {r['summary']}" for t, r in results if private.search(t + " " + r["summary"] + " " + r["build"])]
ok(not bad, "no names, IDs, model numbers, links, addresses or file names in the list" + (": " + "; ".join(bad[:5]) if bad else ""))
long = [t for t, r in results if len(r["summary"]) > 160]
ok(not long, "every summary fits a row" + (": " + ", ".join(long[:5]) if long else ""))

# 4. the real search and pick
if shutil.which("swiftc"):
    enum = page[page.index("enum CompatibilityPage {"):page.index("/// The page's sections")]
    tiers = status[status.index("enum RunTier:"):status.index("// MARK: - Data (run-status.json)")]
    tiers = re.sub(r"    var color: Color \{.*?\n    \}\n", "", tiers, flags=re.S)
    data = status[status.index("struct RunStatusFile: Decodable {"):status.index("enum RunStatusStore {")]
    pick = re.search(r"    static func status\(of game: RunStatusFile\.Game\) -> RunStatus \{.*?\n    \}\n", status, re.S).group(0)
    main = f"""import Foundation
func L(_ s: String) -> String {{ s }}
enum MadeiraConfig {{ static func flag(_ s: String) -> Bool {{ true }} }}
{tiers}
{data}
enum RunStatusStore {{
    static let file: RunStatusFile? = try? JSONDecoder().decode(RunStatusFile.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
    static let thisDevice = CommandLine.arguments[2]
{pick}
}}
{enum}
func show(_ rows: [CompatibilityPage.Row]) -> String {{ rows.map(\\.title).joined(separator: "|") }}
print(CompatibilityPage.shown, CompatibilityPage.rows.count, Set(CompatibilityPage.rows.map(\\.id)).count)
print(show(CompatibilityPage.find("nier automata", tier: nil)))
print(show(CompatibilityPage.find("  ELDEN ", tier: nil)))
print(show(CompatibilityPage.find("baldurs gate", tier: nil)))
print(show(CompatibilityPage.find("no such game zz", tier: nil)) + ".")
print(RunTier.allCases.filter {{ $0 != .notTested }}.map {{ CompatibilityPage.find("", tier: $0).count }}.reduce(0, +))
for r in CompatibilityPage.rows where r.title == "Stardew Valley" {{ print(r.status.result!.device, r.status.result!.build) }}
print(CompatibilityPage.rows.filter {{ $0.status.tier == .notTested }}.count)
"""
    with tempfile.TemporaryDirectory() as tmp:
        src, exe = os.path.join(tmp, "main.swift"), os.path.join(tmp, "t")
        open(src, "w", encoding="utf-8").write(main)
        built = subprocess.run(["swiftc", "-swift-version", "5", src, "-o", exe], capture_output=True, text=True)
        ok(built.returncode == 0, "the page's list code compiles" + ("" if built.returncode == 0 else ":\n" + built.stderr[-3000:]))
        if built.returncode == 0:
            stardew = next(g for g in games if g["title"] == "Stardew Valley")["results"]
            for device in ("iPhone", "iPad"):
                r = subprocess.run([exe, os.path.join(root, "app/Madeira/run-status.json"), device], capture_output=True, text=True, timeout=60)
                out = r.stdout.splitlines()
                want = [x for x in stardew if x["device"] == device][-1]
                ok(out == [f"true {len(games)} {len(games)}", "NieR:Automata", "ELDEN RING", "Baldur's Gate 3", ".", str(len(games)),
                           f"{device} {want['build']}", "0"],
                   f"{device}: every game once, search ignores signs and case, the device's own newest result is picked"
                   + ("" if r.returncode == 0 else r.stderr[-500:]) + ("" if len(out) == 8 else f" ({out})"))
else:
    print("skip the page's list code: no swiftc here")

print(f"{fails} failed")
sys.exit(1 if fails else 0)
