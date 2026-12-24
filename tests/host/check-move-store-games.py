#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""move-store-games: no Move to on the page of a game whose store record would keep the old folder. BatchMove.movable
and storeManaged are built as they stand with stand-ins for the seven stores; the two pages are read."""
import os, pathlib, re, shutil, subprocess, sys, tempfile
swiftc = shutil.which("swiftc") or os.path.expanduser("~/.local/share/swiftly/bin/swiftc")
app = pathlib.Path(__file__).resolve().parents[2] / "app/Madeira"
b = (app / "BatchMove.swift").read_text(); l = (app / "Library.swift").read_text(); bad = 0
def check(what, ok):
    global bad
    print(("PASS " if ok else "FAIL ") + what); bad += not ok
lines = [x for x in l.splitlines() if "GameMoveSection(entry:" in x]
check("both pages ask it", len(lines) == 2 and all("BatchMove.movable(entry)" in x for x in lines))
stores = set(re.findall(r"^\s*(?:var|let) (\w+(?:AppName|ProductID|GameID|OfferID)): ", (app / "Library.swift").read_text(), re.M))
check("every store id of an entry is looked at: " + ", ".join(sorted(stores)), stores and all("entry." + s in b for s in stores))
if not os.path.exists(swiftc): print("SKIP: no swiftc"); sys.exit(bool(bad))
def cut(head): a = b.index(head); return b[a:b.index("\n    }\n", a) + 7]
code = "import Foundation\nlet on = CommandLine.arguments[1] == \"1\"\nenum MadeiraConfig { static func flag(_ n: String) -> Bool { on } }\n" \
    "struct LibraryEntry { var relativePath = \"x/y.exe\"; var epicAppName: String?; var gogProductID: String?; var itchGameID: Int?; var eaOfferID: String?; var xboxProductID: String?; var amazonProductID: String? }\n" \
    "struct G { var programPath = \"gamejolt/G/g.exe\" }\n"
for n, k in (("Epic", "String"), ("GOG", "String"), ("Itch", "Int"), ("EA", "String"), ("Xbox", "String"), ("Amazon", "String"), ("GameJolt", "Int")):
    code += "enum %sLibrary { struct S { var installed: [%s: G] = [%s: G()] }; static let shared = S() }\n" % (n, k, "7" if k == "Int" else '"a"')
code += "enum BatchMove {\n" + b[b.index("    static func movable("):b.index("    private static func storeManaged(")] + cut("    private static func storeManaged(") + "}\n" + r"""
var e = [LibraryEntry]()
e.append(.init(epicAppName: "a")); e.append(.init(gogProductID: "a")); e.append(.init(itchGameID: 7)); e.append(.init(eaOfferID: "a")); e.append(.init(xboxProductID: "a")); e.append(.init(amazonProductID: "a")); e.append(.init(relativePath: "gamejolt/G/g.exe"))
e.append(.init()); e.append(.init(epicAppName: "gone")); e.append(.init(relativePath: "Program Files (x86)/Steam/steamapps/common/G/g.exe"))
print(e.map { BatchMove.movable($0) ? "1" : "0" }.joined())
"""
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d); (p / "main.swift").write_text(code)
    r = subprocess.run([swiftc, "-swift-version", "5", "-o", str(p / "t"), str(p / "main.swift")], capture_output=True, text=True)
    if r.returncode: print("FAIL does not build\n" + r.stderr[:2000]); sys.exit(1)
    out = lambda a: subprocess.run([str(p / "t"), a], capture_output=True, text=True).stdout.strip()
    check("the seven stores' games stay; added, Steam and no longer installed ones move", out("1") == "0000000111")
    check("0: every game can move, as before", out("0") == "1111111111")
sys.exit(bool(bad))
