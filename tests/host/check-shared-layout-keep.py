#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""shared-layout-keep: the shared touch layout files are not written while a game's own layout is on screen. The places
and their order in begin(), finish(), the two save() functions and the edit switch are read in the source; nothing is run."""
from pathlib import Path
import re, sys
app = Path(__file__).resolve().parents[2] / "app/Madeira"
v = (app / "ContentView.swift").read_text(); z = (app / "GestureZones.swift").read_text(); l = (app / "Library.swift").read_text()
bad = 0
def check(what, ok):
    global bad
    print(("PASS " if ok else "FAIL ") + what); bad += not ok
def body(t, head, end="\n    }\n"): a = t.index(head); return t[a:t.index(end, a)]
save = body(v[v.index('"madeira-controls.json"'):], "private func save()"); zsave = body(z, "private func save()")
check("neither file is written while a game's layout is up", "!Self.holdsGameLayout" in save.split("encode")[0] and "!TouchControlsModel.holdsGameLayout" in zsave.split("encode")[0])
begin = body(l, "func begin(_ entry: LibraryEntry"); fin = body(l, "private func finish() {")
hold, drop = begin.index("holdsGameLayout = MadeiraConfig.flag(\"MADEIRA_SHARED_LAYOUT_KEEP\")"), fin.index("holdsGameLayout = false")
check("begin(): after the shared layout is remembered, before the game's is loaded", max(begin.index("savedControls = "), begin.index("savedZones = "), begin.index("savedLayout = ")) < hold < min(m.start() for m in re.finditer(r"controls\.controls = (?!savedC)|zones\.zones = |controls\.visible = ", begin)))
check("finish(): the game's own is saved first, the shared one is put back after", fin.index("saveCurrentProfile()") < drop < min(fin.index("controls.controls = savedControls"), fin.index(".zones = savedZones"), fin.index("controls.layoutID = savedLayout")))
check("only these two places change it", (v + z + l).count("holdsGameLayout = ") == 3)
edit = body(v, "@Published var editing = false", "\n    }\n")
check("an edit in a game goes to the game's entry when it ends", edit.index("editingEnded(") < edit.index("LibraryModel.shared.saveCurrentProfile()"))
sys.exit(bool(bad))
