#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""(xbox-progress-calm) An Xbox download's progress reaches the main thread about four times a second, not once per piece.

The callback and its box are cut out of XboxLibrary.swift and called 20,000 times from another thread, as Xodus does."""
from pathlib import Path
import shutil, subprocess, sys, tempfile

text = (Path(__file__).resolve().parents[2] / 'app/Madeira/XboxLibrary.swift').read_text(encoding='utf-8')
start = text.index('                final class Box {')
code = text[start:text.index('                var manifestPtr:', start)].replace('defer { box.release() }', '')
main = """import Foundation
typealias MadeiraXodusProgressCallback = @convention(c) (UnsafeMutableRawPointer?, UInt64, UInt64, UnsafePointer<CChar>?) -> Void
enum StorageScan { static func size(of: URL) -> Int64 { 0 } }
enum EpicDownloader { static func freeSpace(at: URL) -> Int64? { free } }
nonisolated(unsafe) var free: Int64 = .max
enum Phase { case downloading, preparing }
struct XboxDownloadProgress { var phase: Phase, doneBytes: UInt64, totalBytes: UInt64, status: String }
enum State: Equatable { case active, failed(String) }
struct Download { var state: State, progress: XboxDownloadProgress }
struct Active { let id: String; let cancelFlag: UnsafeMutablePointer<Int32> }
@MainActor final class Background { var last: UInt64 = 0; var count = 0; func progress(doneBytes: UInt64, totalBytes: UInt64) { count += 1; last = max(last, doneBytes) } }
@MainActor final class XboxLibrary {
    static let shared = XboxLibrary(); nonisolated static let downloadSafe = CommandLine.arguments.count < 2
    nonisolated static let drive = URL(fileURLWithPath: "/")
    var downloads: [String: Download] = [:]; var active: Active?; let background = Background()
}
let nextId = "g", destURL = URL(fileURLWithPath: "/"), calm = XboxLibrary.downloadSafe
func make() -> (MadeiraXodusProgressCallback, UnsafeMutableRawPointer) {
""" + code + """
    return (cb, box.toOpaque())
}
func say(_ ok: Bool, _ s: String) { print((ok ? "PASS: " : "FAIL: ") + s) }
@MainActor func run() async {
    let lib = XboxLibrary.shared, flag = UnsafeMutablePointer<Int32>.allocate(capacity: 1); flag.pointee = 0
    lib.downloads["g"] = Download(state: .active, progress: XboxDownloadProgress(phase: .preparing, doneBytes: 0, totalBytes: 0, status: ""))
    lib.active = Active(id: "g", cancelFlag: flag)
    let total: UInt64 = 20_000 * 16_384
    let seconds: Double = await withCheckedContinuation { done in Thread {
        let (cb, ctx) = make(), began = Date()
        for i in 0...20_000 { cb(ctx, UInt64(i) * 16_384, total, nil) }
        done.resume(returning: Date().timeIntervalSince(began)) }.start() }
    try? await Task.sleep(nanoseconds: 600_000_000)
    let most = Int(seconds * 4) + 3
    say(calm ? lib.background.count <= most : lib.background.count == 20_001, "20,001 reports in \\(String(format: "%.2f", seconds)) s: \\(lib.background.count) reach the main thread")
    say(lib.background.last == total, "the last one is shown")
    lib.downloads["g"]!.state = .active; free = 1000
    let (cb, ctx) = make(); cb(ctx, 0, total, nil); try? await Task.sleep(nanoseconds: 300_000_000)
    say(!calm || flag.pointee == 1, "the start still checks the space")
}
await run()
"""
with tempfile.TemporaryDirectory(prefix='xbox-progress-') as folder:
    file, program = Path(folder) / 'main.swift', Path(folder) / 'run'
    file.write_text(main.replace('\\\\(', '\\('), encoding='utf-8')
    subprocess.run([shutil.which('swiftc') or 'swiftc', '-swift-version', '5', '-suppress-warnings', str(file), '-o', str(program)], check=True)
    out = ''.join(subprocess.run([str(program), *a], check=True, capture_output=True, text=True).stdout for a in ((), ('off',)))
print(out, end='')
sys.exit('FAIL' in out or out.count('PASS') != 6)
