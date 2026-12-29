#!/usr/bin/env python3
"""coffee-line-1: the Credits page's coffee footer has the maintainer's Dec 26 wording; the link is Ko-fi."""
import pathlib, sys
root = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2]
s = (root / "app/Madeira/SettingsPages.swift").read_text(encoding="utf-8")
new = 'Text("If Madeira got your game running, a coffee helps keep the fixes coming. It pays for the Get Help server and Claude.")'
assert new in s, "new coffee line missing"
assert "the tools behind every build" not in s, "old coffee line still there"
assert 'URL(string: "https://ko-fi.com/camhoc")' in s, "Ko-fi link missing"
assert "buymeacoffee" not in s, "old Buy Me a Coffee link still there"
print("check-coffee-line: PASS")
