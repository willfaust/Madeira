import sys
from fontTools.ttLib import TTFont

src_r, src_b, out_r, out_b = sys.argv[1:5]
for src, out, want in (
    (src_r, out_r, {1: "Arial", 2: "Regular", 4: "Arial", 6: "ArialMT", 16: "Arial", 17: "Regular"}),
    (src_b, out_b, {1: "Arial", 2: "Bold", 4: "Arial Bold", 6: "Arial-BoldMT", 16: "Arial", 17: "Bold"}),
):
    f = TTFont(src)
    name = f["name"]
    for rec in name.names:
        if rec.nameID in want:
            rec.string = want[rec.nameID]
    f.save(out)
    g = TTFont(out)
    print(out.split("\\")[-1], sorted({(r.nameID, r.toUnicode()) for r in g["name"].names if r.nameID in (1, 2, 4, 6, 16, 17)}))
