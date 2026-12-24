// SPDX-License-Identifier: GPL-3.0-or-later
// Part of tests/host/check-screen-effects.py: the screen-fx line and the .cube reader (ScreenEffects.swift).
import Foundation

func L(_ text: String) -> String { text }   // Library.swift
var failed = 0
func expect(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { failed += 1 } }
typealias Config = ScreenEffects.Config

expect(!Config(nil).isOn && !Config("").isOn && !Config("off").isOn && Config("off").text == nil, "no line, an empty one and off: nothing")
for look in ScreenEffects.Look.allCases where look != .off {
    expect(look.config.isOn && look.config.text == look.rawValue && Config(look.rawValue) == look.config && Config(look.rawValue).look == look, "look \(look.rawValue) reads back")
}
let mix = Config("sharpen:55, vibrance:-20 ,fxaa:1,lut:Warm film (2).cube,lut-strength:60")
expect(mix.sharpen == 55 && mix.vibrance == -20 && mix.fxaa && mix.table == "Warm film (2).cube" && mix.tableStrength == 60 && mix.look == nil, "a mix reads")
expect(Config(mix.text) == mix, "a mix reads back: \(mix.text ?? "nil")")
let changed = Config("cinema,bloom:0")
expect(changed.bloom == 0 && changed.vignette == 35 && Config(changed.text) == changed, "a look with one value changed")
let wild = Config("sharpen:900,gamma:1,contrast:x,what:3,lut:../x.cube,brightness:-999")
expect(wild.sharpen == 100 && wild.gamma == 50 && wild.contrast == 0 && wild.table.isEmpty && wild.brightness == -50, "numbers stay in range, unknown words and unsafe names are left out")
expect(Config("lut:a.cube,lut-strength:0").isOn == false, "a color table at strength 0 is off")
expect(ScreenEffects.tableName(for: "Käse, #1; x.CUBE") == "K_se_ _1_ x.cube" && ScreenEffects.isTableName(ScreenEffects.tableName(for: "../../x.cube"))
       && ScreenEffects.tableName(for: ".cube") == "Table.cube" && ScreenEffects.isTableName(ScreenEffects.tableName(for: String(repeating: "a", count: 300))), "file names are made safe")
func error(_ text: String) -> ScreenEffects.TableError? { do { _ = try ScreenEffects.Table(Data(text.utf8)); return nil } catch { return error as? ScreenEffects.TableError } }
let two = "0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n"
let table = try! ScreenEffects.Table(Data(("# c\r\nTITLE \"My film\"\r\nLUT_3D_SIZE 2\r\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 2\n\n" + two).utf8))
expect(table.size == 2 && table.rgba.count == 32 && Array(table.rgba[4..<8]) == [255, 0, 0, 255] && table.high == [1, 1, 2], "a .cube file reads, red first")
expect(error("LUT_1D_SIZE 2\n0 0 0\n1 1 1\n") == .oneDimensional, "1D table")
expect(error("LUT_3D_SIZE 2\n0 0 0\n") == .badCount(expected: 8, got: 1), "missing colors")
expect(error("LUT_3D_SIZE 99\n") == .badSize && error(two) == .badSize, "size out of range or missing")
expect(error("LUT_3D_SIZE 2\nDOMAIN_MIN 1 1 1\n" + two) == .badRange, "empty range")
expect(error("hello world\n") == .notATable && error("") == .tooLarge && error("LUT_3D_SIZE 2\nnan 0 0\n") == .notATable, "not a table")
let big = "LUT_3D_SIZE 65\n" + String(repeating: "0.123456 0.654321 0.5\n", count: 65 * 65 * 65), start = Date()
expect((try? ScreenEffects.Table(Data(big.utf8)))?.rgba.count == 65 * 65 * 65 * 4, String(format: "the largest table reads (%.1f s here)", Date().timeIntervalSince(start)))
exit(failed == 0 ? 0 : 1)
