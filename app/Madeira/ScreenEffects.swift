// SPDX-License-Identifier: GPL-3.0-only
// Portions copyright 2026 thebcd69 (BCD), https://github.com/thebcd69/bcd-games (GPL-3.0-only), modified for Madeira on 2026-12-23.
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md.
//
// Screen effects (sharper, more color, film look, old TV ... and .cube color tables), per game: what one
// `screen-fx` line means, and the .cube reader. Foundation only, so the host test compiles this file as it is
// (tests/host/check-screen-effects.py, which has its own L). The Metal side is ScreenEffectsEngine.m, the controls are
// ScreenEffectsUI.swift.
//
//   screen-fx = crisp
//   screen-fx = sharpen:55,vibrance:20,fxaa:1,lut:Warm.cube
//   screen-fx = cinema,bloom:0           a look, with one value changed

import Foundation

enum ScreenEffects {
    static let key = "screen-fx"

    /// The looks a player picks by name.
    enum Look: String, CaseIterable {
        case off, crisp, vivid, cinema, crt, noir
        var title: String {
            switch self {
            case .off: return L("Off")
            case .crisp: return L("Crisp")
            case .vivid: return L("Vivid")
            case .cinema: return L("Cinema")
            case .crt: return L("Old TV")
            case .noir: return L("Black and white")
            }
        }
        var config: Config {
            var c = Config()
            switch self {
            case .off: break
            case .crisp: c.sharpen = 55; c.fxaa = true
            case .vivid: c.sharpen = 30; c.vibrance = 45; c.contrast = 12
            case .cinema: c.vibrance = 15; c.contrast = 18; c.vignette = 35; c.bloom = 25
            case .crt: c.sharpen = 20; c.vignette = 30; c.crt = 65
            case .noir: c.vibrance = -100; c.contrast = 25; c.vignette = 40
            }
            return c
        }
    }

    /// One value with a slider.
    struct Dial {
        let name: String
        let title: String
        let range: ClosedRange<Int>
        let rest: Int
        let path: WritableKeyPath<Config, Int>
    }
    static let dials: [Dial] = [
        Dial(name: "sharpen", title: L("Sharpness"), range: 0...100, rest: 0, path: \.sharpen),
        Dial(name: "vibrance", title: L("Color"), range: -100...100, rest: 0, path: \.vibrance),
        Dial(name: "contrast", title: L("Contrast"), range: -50...50, rest: 0, path: \.contrast),
        Dial(name: "brightness", title: L("Brightness"), range: -50...50, rest: 0, path: \.brightness),
        Dial(name: "gamma", title: L("Gamma"), range: 50...250, rest: 100, path: \.gamma),
        Dial(name: "bloom", title: L("Bloom"), range: 0...100, rest: 0, path: \.bloom),
        Dial(name: "vignette", title: L("Dark corners"), range: 0...100, rest: 0, path: \.vignette),
        Dial(name: "crt", title: L("TV scan lines"), range: 0...100, rest: 0, path: \.crt),
    ]
    static let tableDial = Dial(name: "lut-strength", title: L("Color table strength"), range: 0...100, rest: 100, path: \.tableStrength)

    struct Config: Equatable {
        var sharpen = 0
        var vibrance = 0
        var contrast = 0
        var brightness = 0
        var gamma = 100
        var bloom = 0
        var vignette = 0
        var crt = 0
        var fxaa = false
        /// A file in the app's folder of .cube color tables; "" = none.
        var table = ""
        var tableStrength = 100

        /// Whether the picture would change at all.
        var isOn: Bool {
            ScreenEffects.dials.contains { self[keyPath: $0.path] != $0.rest } || fxaa || (!table.isEmpty && tableStrength > 0)
        }
        /// The look with exactly these values, nil = the player's own mix.
        var look: Look? { isOn ? Look.allCases.first { $0.config == self } : .off }

        init() {}
        /// A `screen-fx` value. Unknown words and numbers that are none are left out; numbers are kept in range.
        init(_ text: String?) {
            for (i, raw) in (text ?? "").split(separator: ",").enumerated() {
                let part = raw.trimmingCharacters(in: .whitespaces)
                if i == 0, let look = Look(rawValue: part.lowercased()) { self = look.config; continue }
                guard let colon = part.firstIndex(of: ":") else { continue }
                let name = part[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = part[part.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if name == "fxaa" { fxaa = value == "1" }
                else if name == "lut" { table = ScreenEffects.isTableName(value) ? value : "" }
                else if let dial = (ScreenEffects.dials + [ScreenEffects.tableDial]).first(where: { $0.name == name }), let n = Int(value) {
                    self[keyPath: dial.path] = min(dial.range.upperBound, max(dial.range.lowerBound, n))
                }
            }
        }
        /// The shortest line that means these values; nil = off (no line).
        var text: String? {
            guard isOn else { return nil }
            if let look { return look.rawValue }
            var parts = ScreenEffects.dials.filter { self[keyPath: $0.path] != $0.rest }.map { "\($0.name):\(self[keyPath: $0.path])" }
            if fxaa { parts.append("fxaa:1") }
            if !table.isEmpty {
                parts.append("lut:\(table)")
                if tableStrength != 100 { parts.append("lut-strength:\(tableStrength)") }
            }
            return parts.joined(separator: ",")
        }
    }

    /// A file name that fits in one config line and stays inside its folder.
    static func isTableName(_ name: String) -> Bool {
        name.count <= 100 && name.lowercased().hasSuffix(".cube") && name.count > 5 && !name.hasPrefix(".")
            && name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || " ._-()".unicodeScalars.contains($0) }
    }
    /// The name a picked file is kept under.
    static func tableName(for file: String) -> String {
        var base = file.lowercased().hasSuffix(".cube") ? String(file.dropLast(5)) : file
        base = String(base.map { isTableName("a\($0).cube") ? $0 : "_" }.prefix(90)).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return (base.isEmpty ? "Table" : base) + ".cube"
    }

    enum TableError: LocalizedError, Equatable {
        case tooLarge, oneDimensional, badSize, badRange, badCount(expected: Int, got: Int), notATable
        var errorDescription: String? {
            switch self {
            case .tooLarge: return L("Pick a .cube file under 8 MB.")
            case .oneDimensional: return L("This is a 1D color table. Only 3D .cube files work.")
            case .badSize: return L("This .cube file has no size, or one that does not work (2 to 65).")
            case .badRange: return L("This .cube file has a broken color range.")
            case .badCount: return L("This .cube file has missing or extra colors.")
            case .notATable: return L("This is not a .cube color table.")
            }
        }
    }

    /// A 3D .cube file as RGBA8, red fastest.
    struct Table: Equatable {
        static let maxBytes = 8 << 20
        var size = 0
        var low: [Float] = [0, 0, 0]
        var high: [Float] = [1, 1, 1]
        var rgba: [UInt8] = []

        init(_ data: Data) throws {
            guard !data.isEmpty, data.count <= Self.maxBytes else { throw TableError.tooLarge }
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { throw TableError.notATable }
            var oneD = false
            for raw in text.split(whereSeparator: \.isNewline) {
                let parts = raw.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
                guard let head = parts.first else { continue }
                // Colors first: nearly every line is one.
                if parts.count == 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) {
                    guard r.isFinite, g.isFinite, b.isFinite else { throw TableError.notATable }
                    guard rgba.count < 65 * 65 * 65 * 4 else { throw TableError.badSize }
                    for v in [r, g, b] { rgba.append(UInt8((max(0, min(1, v)) * 255).rounded())) }
                    rgba.append(255)
                    continue
                }
                switch head.uppercased() {
                case "LUT_3D_SIZE":
                    guard parts.count == 2, let n = Int(parts[1]), (2...65).contains(n) else { throw TableError.badSize }
                    size = n; rgba.reserveCapacity(n * n * n * 4)
                case "LUT_1D_SIZE": oneD = true
                case "DOMAIN_MIN", "DOMAIN_MAX":
                    let v = parts.dropFirst().compactMap { Float($0) }.filter(\.isFinite)
                    guard parts.count == 4, v.count == 3 else { throw TableError.badRange }
                    if head.uppercased() == "DOMAIN_MIN" { low = v } else { high = v }
                case "TITLE", "LUT_3D_INPUT_RANGE", "LUT_1D_INPUT_RANGE": continue
                default: throw TableError.notATable
                }
            }
            if size == 0 { throw oneD ? TableError.oneDimensional : rgba.isEmpty ? TableError.notATable : TableError.badSize }
            guard zip(low, high).allSatisfy({ $0 < $1 }) else { throw TableError.badRange }
            guard rgba.count == size * size * size * 4 else { throw TableError.badCount(expected: size * size * size, got: rgba.count / 4) }
        }
    }
}
