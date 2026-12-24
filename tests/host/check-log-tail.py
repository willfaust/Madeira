#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Linear-time line splitting and buffer reuse in app/Madeira/LogTail.swift.

Compiles the production LogTail.swift with swiftc -O and verifies:
  - exact differential parity against the reference Data line-splitting semantics
    across empty lines, CRLF, multi-byte UTF-8 (including codepoints split across
    64 KB chunk boundaries and incremental writes), UTF-8 BOM, invalid UTF-8,
    embedded NUL, exact 64 KB boundaries, > 1 MB unterminated-line eviction,
    setDisplayPaused transitions, and multi-chunk realistic log batches;
  - structural invariants: readAvailable reuses a stored 64 KB buffer instead of
    allocating per poll tick, and flushLines compacts lineBuffer once after its
    newline scan loop without per-line Data copies.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
TAIL_PATH = ROOT / "app/Madeira/LogTail.swift"
SWIFTC = os.environ.get("SWIFTC") or shutil.which("swiftc") or str(Path.home() / ".local/share/swiftly/bin/swiftc")

failures = []


def check(cond, what):
    print(("PASS: " if cond else "FAIL: ") + what)
    if not cond:
        failures.append(what)


def func_body(src, signature):
    i = src.find(signature)
    if i < 0:
        return ""
    j = src.find("{", i)
    depth = 0
    for k in range(j, len(src)):
        if src[k] == "{":
            depth += 1
        elif src[k] == "}":
            depth -= 1
            if depth == 0:
                return src[i:k + 1]
    return ""


def while_body(fn_src):
    i = fn_src.find("while ")
    if i < 0:
        return ""
    # Find the '{' that opens the while loop body (after any closure inside the condition).
    paren = 0
    j = -1
    for k in range(i, len(fn_src)):
        c = fn_src[k]
        if c == "(":
            paren += 1
        elif c == ")":
            paren -= 1
        elif c == "{" and paren == 0:
            j = k
            break
    if j < 0:
        return ""
    depth = 0
    for k in range(j, len(fn_src)):
        if fn_src[k] == "{":
            depth += 1
        elif fn_src[k] == "}":
            depth -= 1
            if depth == 0:
                return fn_src[j:k + 1]
    return ""


HARNESS = r'''
import Foundation

func referenceSplit(_ raw: Data) -> [String] {
    var buf = raw
    var out: [String] = []
    while let nlIdx = buf.firstIndex(of: 0x0A) {
        let lineData = buf.prefix(nlIdx)
        buf.removeSubrange(0...nlIdx)
        if let line = String(data: Data(lineData), encoding: .utf8),
           !line.isEmpty {
            out.append(line)
        }
    }
    return out
}

func drainFile(_ data: Data, sentinel: String, in dir: String, name: String) -> [String] {
    let path = dir + "/" + name
    var payload = data
    payload.append(contentsOf: (sentinel + "\n").utf8)
    try! payload.write(to: URL(fileURLWithPath: path))

    let lock = NSLock()
    var lines: [String] = []
    let done = DispatchSemaphore(value: 0)
    let tail = LogTail(path: path) { line in
        lock.lock()
        lines.append(line)
        let hit = (line == sentinel)
        lock.unlock()
        if hit { done.signal() }
    }
    tail.start()
    let res = done.wait(timeout: .now() + 10.0)
    tail.stop()
    precondition(res == .success, "timeout waiting for sentinel \(sentinel) in \(name)")
    lock.lock()
    let copy = lines
    lock.unlock()
    precondition(copy.last == sentinel, "last line must be sentinel in \(name)")
    return Array(copy.dropLast())
}

func assertExactLines(_ got: [String], _ expected: [String], _ label: String) {
    if got.count != expected.count {
        fatalError("FAIL \(label): count got=\(got.count) expected=\(expected.count)")
    }
    for i in 0..<got.count {
        if got[i] != expected[i] || Array(got[i].utf8) != Array(expected[i].utf8) {
            fatalError("FAIL \(label) at index \(i): got=\(Array(got[i].utf8)) expected=\(Array(expected[i].utf8))")
        }
    }
}

func appendBytes(_ bytes: [UInt8], to path: String) {
    let handle = try! FileHandle(forWritingTo: URL(fileURLWithPath: path))
    handle.seekToEndOfFile()
    handle.write(Data(bytes))
    handle.closeFile()
}

let dir = CommandLine.arguments[1]

// 1. Differential test across empty lines, CRLF, multi-byte UTF-8, BOM, invalid UTF-8, embedded NUL.
do {
    let chunks: [[UInt8]] = [
        [],                                                            // empty line
        [],                                                            // consecutive empty line
        Array("plain ascii line".utf8),
        Array("crlf line\r".utf8),
        Array("\r".utf8),                                              // bare CR before LF
        Array("double cr\r\r".utf8),
        Array("jp \u{65E5}\u{672C}\u{8A9E}\u{30ED}\u{30B0}".utf8),
        Array("zh \u{4E2D}\u{6587}\u{65E5}\u{5FD7}".utf8),
        Array("emoji \u{1F3AE}\u{1F680}\u{1F525}".utf8),
        Array("symbols \u{2192} \u{2014} \u{2022}".utf8),
        [0xEF, 0xBB, 0xBF],                                            // BOM-only line
        [0xEF, 0xBB, 0xBF] + Array("bom-prefixed".utf8),               // BOM + text
        [0x61, 0x00, 0x62],                                            // embedded NUL
        [0x00],                                                        // lone NUL
        Array("pre".utf8) + [0x00] + Array("mid".utf8) + [0x00] + Array("post".utf8),
        [0x80],                                                        // lone continuation
        Array("after-lone-cont".utf8),
        [0xFF],                                                        // invalid 0xFF
        [0xFE],                                                        // invalid 0xFE
        [0xC0, 0xAF],                                                  // overlong '/'
        [0xED, 0xA0, 0x80],                                            // UTF-16 surrogate
        [0xF4, 0x90, 0x80, 0x80],                                      // out of Unicode range
        [0xC2],                                                        // truncated 2-byte
        [0xE2, 0x82],                                                  // truncated 3-byte
        [0xF0, 0x9F, 0x98],                                            // truncated 4-byte
        Array("abc".utf8) + [0xFF],                                    // valid + invalid tail
        [0x80] + Array("xyz".utf8),                                    // invalid head + valid
        Array("valid-after-all-invalid".utf8),
        [],
    ]
    var raw = Data()
    for c in chunks {
        raw.append(contentsOf: c)
        raw.append(0x0A)
    }
    let expected = referenceSplit(raw)
    // Verify specific semantic expectations on the reference too.
    precondition(expected.contains("crlf line\r"), "CRLF must keep trailing CR")
    precondition(expected.contains("\r"), "bare CRLF must yield CR")
    precondition(expected.contains("a\0b"), "embedded NUL must be preserved")
    precondition(expected.contains("\0"), "lone NUL must be preserved")
    precondition(!expected.contains(""), "empty and BOM-only lines must be omitted")
    let got = drainFile(raw, sentinel: "__SENTINEL_1__", in: dir, name: "edge_cases.log")
    assertExactLines(got, expected, "edge_cases")
    print("PASS: differential parity across empty, CRLF, UTF-8, BOM, invalid UTF-8, embedded NUL (\(got.count) lines)")
}

// 2. 64 KB chunk boundaries: ASCII straddle, split 4/3/2-byte UTF-8, exact 64 KB with/without newline.
do {
    var raw = Data()

    // Pad so a 4-byte emoji (F0 9F 8E AE) starts at byte 65535 (1 byte in chunk 1, 3 bytes in chunk 2).
    let pad1 = 65535 - 10
    raw.append(contentsOf: [UInt8](repeating: 0x61, count: pad1 - 1))
    raw.append(0x0A)
    raw.append(contentsOf: Array("split4-xy:".utf8)) // 10 bytes -> offset now 65535
    precondition(raw.count == 65535)
    raw.append(contentsOf: Array("\u{1F3AE}-ok\n".utf8))

    // Pad so a 3-byte Japanese char (E8 AA 9E) starts at 131070 (2 bytes in chunk 2, 1 byte in chunk 3).
    let rem2 = 131070 - raw.count
    raw.append(contentsOf: [UInt8](repeating: 0x62, count: rem2 - 1))
    raw.append(0x0A)
    precondition(raw.count == 131070)
    raw.append(contentsOf: Array("\u{8A9E}-ok\n".utf8))

    // Pad so a 2-byte UTF-8 char (C3 A9) starts at 196607 (1 byte in chunk 3, 1 byte in chunk 4).
    let rem3 = 196607 - raw.count
    raw.append(contentsOf: [UInt8](repeating: 0x63, count: rem3 - 1))
    raw.append(0x0A)
    precondition(raw.count == 196607)
    raw.append(contentsOf: Array("\u{00E9}-ok\n".utf8))

    // Pad so an ASCII line straddles byte 262144.
    let rem4 = 262100 - raw.count
    raw.append(contentsOf: [UInt8](repeating: 0x64, count: rem4 - 1))
    raw.append(0x0A)
    raw.append(contentsOf: Array((String(repeating: "z", count: 100) + "\n").utf8))

    let expected = referenceSplit(raw)
    let got = drainFile(raw, sentinel: "__SENTINEL_2__", in: dir, name: "chunk_splits.log")
    assertExactLines(got, expected, "chunk_splits")

    // Exact 64 KB chunk ending in '\n', followed by another line.
    var exactNL = Data(repeating: 0x79, count: 65535)
    exactNL.append(0x0A)
    exactNL.append(contentsOf: Array("after-exact-64k-nl\n".utf8))
    let gotExactNL = drainFile(exactNL, sentinel: "__SENTINEL_2B__", in: dir, name: "exact_64k_nl.log")
    assertExactLines(gotExactNL, referenceSplit(exactNL), "exact_64k_nl")

    // Exact 64 KB chunk with no newline, completed in chunk 2.
    var exactNoNL = Data(repeating: 0x78, count: 65536)
    exactNoNL.append(contentsOf: Array("-tail\n".utf8))
    let gotExactNoNL = drainFile(exactNoNL, sentinel: "__SENTINEL_2C__", in: dir, name: "exact_64k_nonl.log")
    assertExactLines(gotExactNoNL, referenceSplit(exactNoNL), "exact_64k_nonl")
    print("PASS: 64 KB chunk boundaries (split 2/3/4-byte UTF-8, ASCII straddle, exact 64 KB with/without newline)")
}

// 3. > 1 MB unterminated line cap: buffer resets after > 1 MB without newline, next line succeeds.
do {
    var raw = Data()
    let before = Array("before-oversize\n".utf8)
    raw.append(contentsOf: before)
    // Fill through the end of chunk 17 (17 * 65536 = 1,114,112 > 1,048,576) with no newline.
    raw.append(contentsOf: [UInt8](repeating: 0x41, count: 17 * 65536 - before.count))
    raw.append(contentsOf: Array("after-oversize\n".utf8))
    let got = drainFile(raw, sentinel: "__SENTINEL_3__", in: dir, name: "oversize.log")
    assertExactLines(got, ["before-oversize", "after-oversize"], "oversize_cap")
    print("PASS: > 1 MB unterminated line evicted cleanly and subsequent lines delivered")
}

// 4. Incremental appends including partial line and split UTF-8 codepoint across separate writes.
do {
    let path = dir + "/incremental.log"
    let rocket = Array("\u{1F680}".utf8) // 4 bytes: F0 9F 9A 80
    var initial = Array("inc-1\npart-".utf8)
    initial.append(contentsOf: rocket[0..<2])
    try! Data(initial).write(to: URL(fileURLWithPath: path))

    let lock = NSLock()
    var lines: [String] = []
    let sawFirst = DispatchSemaphore(value: 0)
    let sawLast = DispatchSemaphore(value: 0)
    let tail = LogTail(path: path) { line in
        lock.lock()
        lines.append(line)
        lock.unlock()
        if line == "inc-1" { sawFirst.signal() }
        if line == "inc-3" { sawLast.signal() }
    }
    tail.start()
    precondition(sawFirst.wait(timeout: .now() + 5.0) == .success, "timeout waiting for inc-1")

    var second = Array(rocket[2..<4])
    second.append(contentsOf: Array("-end\ninc-3\n".utf8))
    appendBytes(second, to: path)
    precondition(sawLast.wait(timeout: .now() + 5.0) == .success, "timeout waiting for inc-3")
    tail.stop()

    lock.lock()
    let got = lines
    lock.unlock()
    assertExactLines(got, ["inc-1", "part-\u{1F680}-end", "inc-3"], "incremental")
    print("PASS: incremental appends reassemble partial lines and split UTF-8 codepoints")
}

// 5. setDisplayPaused(true) -> append -> setDisplayPaused(false) delivers buffered lines.
do {
    let path = dir + "/paused.log"
    try! Data("pre-pause\n".utf8).write(to: URL(fileURLWithPath: path))

    let lock = NSLock()
    var lines: [String] = []
    let sawPre = DispatchSemaphore(value: 0)
    let sawPost = DispatchSemaphore(value: 0)
    let tail = LogTail(path: path) { line in
        lock.lock()
        lines.append(line)
        lock.unlock()
        if line == "pre-pause" { sawPre.signal() }
        if line == "paused-2" { sawPost.signal() }
    }
    tail.setDisplayPaused(true)
    tail.start()
    precondition(sawPre.wait(timeout: .now() + 5.0) == .success, "timeout waiting for pre-pause")
    appendBytes(Array("paused-1\npaused-2\n".utf8), to: path)
    tail.setDisplayPaused(false)
    precondition(sawPost.wait(timeout: .now() + 5.0) == .success, "timeout waiting for paused-2")
    tail.stop()

    lock.lock()
    let got = lines
    lock.unlock()
    assertExactLines(got, ["pre-pause", "paused-1", "paused-2"], "display_paused")
    print("PASS: setDisplayPaused(true) -> setDisplayPaused(false) delivers appended lines")
}

// 6. Multi-chunk realistic Wine/FEX/JIT-pool batch (~512 KB, > 6000 lines).
do {
    let templates = [
        "[22:02:41.548] [jit-pool] image 0x119810000+0x70000 (ntdll.dll) \u{2192} pool 0x148078000 used=0x17600000/0x23000000",
        "[xp] 22:36:38.872 +35.70 dt=315 cpu=25",
        "0024:err:module:load_dll [dll-missing] rev=ml336 #1 L\"winemac.drv\" status=c0000135",
        "",
        "[22:02:40.904] [ERR] ml1036: no hole fits a 896MB pool \u{2014} SHRINKING to 560MB",
    ]
    var raw = Data()
    raw.reserveCapacity(520 * 1024)
    var idx = 0
    while raw.count < 512 * 1024 {
        let t = templates[idx % templates.count]
        if t.isEmpty {
            raw.append(0x0A)
        } else {
            raw.append(contentsOf: "\(idx): \(t)\n".utf8)
        }
        idx += 1
    }
    let expected = referenceSplit(raw)
    let got = drainFile(raw, sentinel: "__SENTINEL_6__", in: dir, name: "realistic_512k.log")
    assertExactLines(got, expected, "realistic_512k")
    print("PASS: realistic 512 KB multi-chunk batch matched reference (\(got.count) lines)")
}
'''

# Deterministic complexity and allocation invariants on app/Madeira/LogTail.swift.
# Always run unconditionally (pure Python, works on macOS and Linux without swiftc).
src = TAIL_PATH.read_text(encoding="utf-8")
read_fn = func_body(src, "private func readAvailable()")
flush_fn = func_body(src, "private func flushLines()")
flush_loop = while_body(flush_fn)

check(bool(read_fn), "readAvailable() found")
check(bool(flush_fn), "flushLines() found")
check(bool(flush_loop), "flushLines() newline loop found")
check(
    "[UInt8](repeating:" not in read_fn and "64 * 1024" not in read_fn,
    "readAvailable() does not allocate a 64 KB buffer per poll tick",
)
check(
    "[UInt8](repeating: 0, count: 64 * 1024)" in src.replace(read_fn, ""),
    "LogTail stores a reusable 64 KB read buffer on the instance",
)
check(
    "removeSubrange" not in flush_loop and "removeFirst" not in flush_loop,
    "flushLines() does not shift lineBuffer inside the newline loop",
)
check(
    "Data(lineData)" not in flush_loop,
    "flushLines() does not copy each line into a fresh Data allocation",
)
after_loop = flush_fn[flush_fn.index(flush_loop) + len(flush_loop):] if flush_loop else ""
check(
    "removeSubrange(" in after_loop and "removeFirst(" not in after_loop,
    "flushLines() compacts lineBuffer once with removeSubrange after scanning all complete lines",
)
check(
    "lineBuffer.count > 1024 * 1024" in flush_fn and "lineBuffer.removeAll(keepingCapacity: true)" in flush_fn,
    "flushLines() keeps the 1 MB runaway line cap",
)

# Compiled Swift differential harness (Darwin-only because LogTail uses DispatchSourceFileSystemObject).
has_swiftc = bool(SWIFTC and (Path(SWIFTC).exists() or shutil.which(SWIFTC)))
ran_swift = False
if sys.platform != "darwin":
    print("SKIP: compiled LogTail Swift harness requires macOS/Darwin")
elif not has_swiftc:
    if "--require-swift" in sys.argv:
        check(False, "Swift compiler unavailable")
    else:
        print("SKIP: Swift compiler unavailable locally")
else:
    with tempfile.TemporaryDirectory(prefix="madeira-logtail-") as directory:
        main_swift = Path(directory) / "main.swift"
        binary = Path(directory) / "check"
        main_swift.write_text(HARNESS, encoding="utf-8")
        subprocess.run(
            [SWIFTC, "-O", "-swift-version", "5", str(TAIL_PATH), str(main_swift), "-o", str(binary)],
            check=True,
        )
        subprocess.run([str(binary), directory], check=True)
        ran_swift = True

if failures:
    sys.exit(f"FAIL: {len(failures)} check(s) failed")
if ran_swift:
    print("PASS: LogTail linear scan, buffer reuse, and differential parity verified")
else:
    print("PASS: LogTail static linear-scan and buffer-reuse invariants verified")
