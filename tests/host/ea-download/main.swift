// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

// Host driver for EADownloader.swift against check-ea-formats.py's local server.

import Foundation

enum EAAPI { static let userAgent = "Madeira host check" }
enum EALog { static func event(_ message: String) { print(message) } }

let args = CommandLine.arguments
let url = URL(string: args[2])!
switch args[1] {
case "install":
    // install <url> <folder>
    let folder = URL(fileURLWithPath: args[3])
    let downloader = EADownloader()
    let result = try await downloader.install(archive: try await downloader.archive(url), folder: folder, previous: nil, verifyAll: false,
                                              journal: folder.appendingPathExtension("journal"), progress: { _ in })
    print("written=\(result.filesWritten) fetched=\(result.bytesFetched)")
case "slow":
    // slow <url> <size>: takes one piece and says so, then does what each line of input says:
    // "read" reads the rest at 100 MB/s, printing the bytes read so far, "leave" drops the transfer.
    let client = EARangeClient()
    func transfer() async throws {
        var pieces = client.stream(url, range: 0..<Int64(args[3])!).makeAsyncIterator()
        var total = try await pieces.next()?.count ?? 0
        print("started"); fflush(stdout)
        guard readLine() == "read" else { return }
        while let piece = try await pieces.next() {
            total += piece.count
            print(total); fflush(stdout)
            usleep(UInt32(piece.count / 100))
        }
    }
    try await transfer()
    print("left"); fflush(stdout)
    _ = readLine()
default:
    print("unknown command"); exit(2)
}
