#!/usr/bin/env python3
"""make-core-fonts.py: build the fonts-core/ bundle folder for fix core-fonts.

Renames free fonts so their FAMILY NAME is the one Windows programs ask for.
Only the name table changes; outlines, metrics and copyright strings are kept.
The use of names such as "Times New Roman" is for compatibility with programs
that require that exact string. These fonts are not the Microsoft/Monotype fonts.

Usage: python3 -I make-core-fonts.py <liberation-ttf-dir> <gelasio-ttf-dir> <selawik-ttf-dir> <out-dir>
Needs fontTools (pip install fonttools). Written with 4.69.1.
"""
import hashlib, os, sys
from fontTools.ttLib import TTFont

# out file, source file, family (ID 1), style (ID 2), full name (ID 4), PostScript name (ID 6),
# typographic family / style (ID 16 / 17, only where they differ from 1 / 2)
LIB, GEL, SEL = "lib", "gel", "sel"
FONTS = [
    # level 1: Liberation 2.1.5 (Latin, Greek, Cyrillic)
    ("times.ttf",    LIB, "LiberationSerif-Regular.ttf",    "Times New Roman", "Regular",     "Times New Roman",             "TimesNewRomanPSMT",            None, None),
    ("timesbd.ttf",  LIB, "LiberationSerif-Bold.ttf",       "Times New Roman", "Bold",        "Times New Roman Bold",        "TimesNewRomanPS-BoldMT",       None, None),
    ("timesi.ttf",   LIB, "LiberationSerif-Italic.ttf",     "Times New Roman", "Italic",      "Times New Roman Italic",      "TimesNewRomanPS-ItalicMT",     None, None),
    ("timesbi.ttf",  LIB, "LiberationSerif-BoldItalic.ttf", "Times New Roman", "Bold Italic", "Times New Roman Bold Italic", "TimesNewRomanPS-BoldItalicMT", None, None),
    ("cour.ttf",     LIB, "LiberationMono-Regular.ttf",     "Courier New",     "Regular",     "Courier New",                 "CourierNewPSMT",               None, None),
    ("courbd.ttf",   LIB, "LiberationMono-Bold.ttf",        "Courier New",     "Bold",        "Courier New Bold",            "CourierNewPS-BoldMT",          None, None),
    ("couri.ttf",    LIB, "LiberationMono-Italic.ttf",      "Courier New",     "Italic",      "Courier New Italic",          "CourierNewPS-ItalicMT",        None, None),
    ("courbi.ttf",   LIB, "LiberationMono-BoldItalic.ttf",  "Courier New",     "Bold Italic", "Courier New Bold Italic",     "CourierNewPS-BoldItalicMT",    None, None),
    ("ariali.ttf",   LIB, "LiberationSans-Italic.ttf",      "Arial",           "Italic",      "Arial Italic",                "Arial-ItalicMT",               None, None),
    ("arialbi.ttf",  LIB, "LiberationSans-BoldItalic.ttf",  "Arial",           "Bold Italic", "Arial Bold Italic",           "Arial-BoldItalicMT",           None, None),
    # level 2: Latin-only fonts (no Cyrillic): Gelasio 1.008, Selawik 1.01
    ("georgia.ttf",  GEL, "Gelasio-Regular.ttf",    "Georgia", "Regular",     "Georgia",             "Georgia",            None, None),
    ("georgiab.ttf", GEL, "Gelasio-Bold.ttf",       "Georgia", "Bold",        "Georgia Bold",        "Georgia-Bold",       None, None),
    ("georgiai.ttf", GEL, "Gelasio-Italic.ttf",     "Georgia", "Italic",      "Georgia Italic",      "Georgia-Italic",     None, None),
    ("georgiaz.ttf", GEL, "Gelasio-BoldItalic.ttf", "Georgia", "Bold Italic", "Georgia Bold Italic", "Georgia-BoldItalic", None, None),
    ("segoeui.ttf",  SEL, "selawk.ttf",   "Segoe UI",           "Regular", "Segoe UI",           "SegoeUI",           None, None),
    ("segoeuib.ttf", SEL, "selawkb.ttf",  "Segoe UI",           "Bold",    "Segoe UI Bold",      "SegoeUI-Bold",      None, None),
    ("segoeuil.ttf", SEL, "selawkl.ttf",  "Segoe UI Light",     "Regular", "Segoe UI Light",     "SegoeUI-Light",     "Segoe UI", "Light"),
    ("seguisb.ttf",  SEL, "selawksb.ttf", "Segoe UI Semibold",  "Regular", "Segoe UI Semibold",  "SegoeUI-Semibold",  "Segoe UI", "Semibold"),
    ("segoeuisl.ttf",SEL, "selawksl.ttf", "Segoe UI Semilight", "Regular", "Segoe UI Semilight", "SegoeUI-Semilight", "Segoe UI", "Semilight"),
]

def main():
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    dirs = {LIB: sys.argv[1], GEL: sys.argv[2], SEL: sys.argv[3]}
    out = sys.argv[4]
    os.makedirs(out, exist_ok=True)
    for name, kind, src, fam, style, full, ps, tfam, tstyle in FONTS:
        f = TTFont(os.path.join(dirs[kind], src), recalcTimestamp=False)  # keep head.modified: same input gives the same file
        want = {1: fam, 2: style, 4: full, 6: ps}
        if tfam:
            want[16], want[17] = tfam, tstyle
        table = f["name"]
        # drop IDs we do not set that would still carry the old family
        # (16/17 typographic, 18 Mac full, 21/22 WWS, 25 variations prefix); 3 (unique ID) is rewritten
        table.names = [r for r in table.names
                       if r.nameID not in (16, 17, 18, 21, 22, 25) or r.nameID in want]
        seen = set()
        for rec in table.names:
            if rec.nameID in want:
                rec.string = want[rec.nameID]
                seen.add(rec.nameID)
            elif rec.nameID == 3:
                rec.string = "Madeira core-fonts: " + ps
        for nid in sorted(set(want) - seen):
            table.setName(want[nid], nid, 3, 1, 0x409)
        dst = os.path.join(out, name)
        f.save(dst)
        g = TTFont(dst)
        got = {i: g["name"].getDebugName(i) for i in (1, 2, 4, 6, 16, 17)}
        for i, w in want.items():
            assert got[i] == w, (name, i, got[i], w)
        leftovers = [r.toUnicode() for r in g["name"].names
                     if r.nameID in (1, 2, 4, 6, 16, 17, 18, 21, 22) and r.toUnicode() != want.get(r.nameID)]
        assert not leftovers, (name, leftovers)
        assert g["hmtx"].metrics == TTFont(os.path.join(dirs[kind], src))["hmtx"].metrics, name
        h = hashlib.sha256(open(dst, "rb").read()).hexdigest().upper()
        print(f"{name}\t{os.path.getsize(dst)}\t{h}\t{src}\t{fam} / {style}")

if __name__ == "__main__":
    main()
