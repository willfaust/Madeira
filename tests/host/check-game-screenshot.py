#!/usr/bin/env python3
"""The Screenshot button (app/Madeira/GameScreenshot.swift): the pure rules, compiled with swiftc, and its places."""
from pathlib import Path
import os, plistlib, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'app/Madeira/GameScreenshot.swift').read_text()
pure = src.split('// MARK: - Pure screenshot rules', 1)[1].split('// MARK: - Taking one', 1)[0]
info = plistlib.loads((root / 'app/Madeira/Info.plist').read_bytes())
assert info['NSPhotoLibraryAddUsageDescription'], 'iOS ends an app that asks for Photos without this text'
library = (root / 'app/Madeira/Library.swift').read_text()
assert library.count('model.menu = false; GameScreenshot.take()') == 2 and library.count('if GameScreenshot.enabled {') == 2
tests = r'''
let ipad = CGSize(width: 1366, height: 1024), phone = CGSize(width: 852, height: 393)
assert(abs(ScreenshotRules.scale(for: ipad, screenScale: 2) * 1366 - 2000) < 1)
assert(abs(ScreenshotRules.scale(for: phone, screenScale: 3) * 852 - 2000) < 1)
assert(ScreenshotRules.scale(for: CGSize(width: 400, height: 300), screenScale: 2) == 2 && ScreenshotRules.scale(for: .zero, screenScale: 2) == 1)
let utc = TimeZone(identifier: "UTC")!, day = Date(timeIntervalSince1970: 1_793_000_000)
let name = ScreenshotRules.fileName(game: "NieR: Automata/../x\\n", date: day, timeZone: utc)
assert(name.hasPrefix("NieR Automata x n 2026-") && name.hasSuffix(".jpg") && !name.contains("/") && !name.contains(":"), name)
assert(ScreenshotRules.fileName(game: " .. ", date: day, timeZone: utc).hasPrefix("Madeira 2026-"))
assert(ScreenshotRules.fileName(game: String(repeating: "a", count: 90), date: day, timeZone: utc).count == 40 + 1 + 19 + 4)
assert(ScreenshotRules.isBlack([UInt8](repeating: 0, count: 64)) && ScreenshotRules.isBlack([]))
assert(!ScreenshotRules.isBlack((0..<16).flatMap { _ in [UInt8](arrayLiteral: 20, 10, 5, 255) }))
print("PASS: screenshot size, file name and black check")
'''
with tempfile.TemporaryDirectory(prefix='madeira-shot-') as tmp:
    main, exe = Path(tmp) / 'main.swift', Path(tmp) / 'check'
    main.write_text('import Foundation\n' + pure + tests)
    subprocess.run([os.environ.get('SWIFTC', 'swiftc'), str(main), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
