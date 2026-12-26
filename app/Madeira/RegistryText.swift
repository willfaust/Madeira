// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

/// A few sections of a Wine .reg file. system.reg has about 90,000 lines, and splitting it into
/// Strings takes hundreds of milliseconds; this finds the wanted sections on the bytes, so the
/// parsers only see those.
enum RegistryText {
    /// The text of every section whose header line starts with one of `headers` (as in the file:
    /// `[Software\\Wine`, any ASCII case), header lines included, in file order. nil when the
    /// file cannot be read or is not UTF-8.
    ///
    /// The file is read, not mapped: wineserver truncates a linked system.reg in place, which
    /// would fault a mapping.
    /// env.MADEIRA_REG_SECTIONS = 0: the whole file, as the parsers got it before.
    static func sections(of file: URL, startingWith headers: [String]) -> String? {
        guard let data = try? Data(contentsOf: file), var text = String(data: data, encoding: .utf8) else { return nil }
        guard MadeiraConfig.flag("MADEIRA_REG_SECTIONS", fallback: true) else { return text }
        // Case is folded for ASCII only, so a header is compared up to its first other byte. The
        // caller's parser checks the whole header again.
        let wanted = headers.map { String(decoding: $0.utf8.prefix { $0 < 0x80 }, as: UTF8.self).lowercased() }
        // Many headers share few beginnings (Steam's redistributables have two): comparing those
        // first keeps the time independent of the number of headers.
        let common = min(32, wanted.map(\.utf8.count).min() ?? 0)
        let beginnings = Set(wanted.map { $0.prefix(common) }).map { strdup(String($0))! }
        let full = wanted.map { strdup($0)! }
        defer { (beginnings + full).forEach { free($0) } }
        return text.withUTF8 { utf8 in
            var found = ""
            guard let base = utf8.baseAddress else { return found }
            let end = base + utf8.count
            /// The next "[" that begins a line, at or after `position`.
            func header(from position: UnsafePointer<UInt8>) -> UnsafePointer<UInt8>? {
                var position = position
                while let bracket = memchr(position, 0x5b, end - position) {
                    position = UnsafePointer(bracket.assumingMemoryBound(to: UInt8.self))
                    if position == base || position[-1] == 0x0a { return position }
                    position += 1
                }
                return nil
            }
            var section = header(from: base)
            while let start = section {
                let next = header(from: start + 1)
                let size = (next ?? end) - start
                func begins(with text: UnsafeMutablePointer<CChar>) -> Bool {
                    let count = strlen(text)
                    return count <= size && strncasecmp(UnsafeRawPointer(start).assumingMemoryBound(to: CChar.self), text, count) == 0
                }
                if beginnings.contains(where: begins), full.contains(where: begins) {
                    found += String(decoding: UnsafeBufferPointer(start: start, count: size), as: UTF8.self)
                }
                section = next
            }
            return found
        }
    }
}
