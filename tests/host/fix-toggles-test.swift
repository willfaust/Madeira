// (fix-toggles, Dec 20 2026) Host test for GameFixToggles' pure parts: which games get which fixes, on/off writing.
// Build: mkdir -p /tmp/ft && cp tests/host/fix-toggles-test.swift /tmp/ft/main.swift &&
//        swiftc app/Madeira/GameFixToggles.swift /tmp/ft/main.swift -o /tmp/ft/t && /tmp/ft/t
// The app types GameFixToggles uses are stood in for below (Foundation only).
import Foundation

enum MadeiraConfig { static func flag(_ name: String, fallback: Bool = true) -> Bool { fallback } }
struct ConfigOption { let key: String; let testDefault: String; let testGames: String }
enum ConfigCatalog {
    static let generated: [ConfigOption] = [
        ConfigOption(key: "env.MADEIRA_CHILD_DESKTOP_REOPEN", testDefault: "", testGames: ""),
        ConfigOption(key: "env.MADEIRA_DXMT_DYN_KEEP_MB", testDefault: "", testGames: ""),
        ConfigOption(key: "env.MADEIRA_GS_EMPTY_STAGEIN", testDefault: "1", testGames: "exe:eldenring.exe steam:1245620"),
        ConfigOption(key: "env.MADEIRA_AARCH64_D3DCOMPILER", testDefault: "1", testGames: ""),
        ConfigOption(key: "env.MADEIRA_SC2_ARENA_TOP_MB", testDefault: "8192", testGames: "exe:BeamNG.drive.x64.exe steam:284160"),
        ConfigOption(key: "d3d9", testDefault: "", testGames: ""),
    ]
    static let keys = Set(generated.map(\.key))
}
enum TestDefaults {
    static var isTestBuild = true
    static var enabled = true
    static var autoFixes = false
    // (game-fixes-auto) stand-in: env.MADEIRA_SYSTEM_DPI_96 for Portal 2 only.
    static func autoOn(name: String, value: String, exe: String, steamAppID: Int?, auto: Bool) -> Bool {
        auto && name == "MADEIRA_SYSTEM_DPI_96" && value == "1" && (steamAppID == 620 || exe.lowercased().hasSuffix("portal2.exe"))
    }
    static func matches(_ games: String, exe: String, steamAppID: Int?) -> Bool {
        let name = (exe as NSString).lastPathComponent.lowercased()
        for token in games.split(whereSeparator: { $0 == " " || $0 == "," }) {
            if token.hasPrefix("exe:"), !name.isEmpty, token.dropFirst(4).lowercased() == name { return true }
            if token.hasPrefix("steam:"), let id = steamAppID, Int(token.dropFirst(6)) == id { return true }
        }
        return false
    }
}
var files: [String: String] = [:]
struct GameProfile {
    let windowsPath: String
    var text: String { get { files[windowsPath] ?? "" } nonmutating set { files[windowsPath] = newValue } }
    static func parse(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { out[k] = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces) }
        }
        return out
    }
}
enum LibraryPrefs { static func stableHash(_ s: String) -> UInt64 { UInt64(truncatingIfNeeded: s.hashValue) } }
enum LogLevel { case info, error }
final class LogStore { static let shared = LogStore(); var lines: [String] = []; func log(_ m: String, level: LogLevel = .info) { lines.append(m) } }

var bad = 0
func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { bad += 1 } }
typealias F = GameFixToggles

// Which games
let fifa = F.fixes(title: "FIFA 12", exe: "Game/fut12go.exe", steamAppID: nil).map(\.id)
check(fifa == ["child-desktop-reopen", "dyn-keep-mb"], "FIFA 12 gets its two 218 fixes (\(fifa))")
check(F.fixes(title: "EA SPORTS FIFA 12", exe: "", steamAppID: nil).count == 2, "found by title words alone")
check(F.fixes(title: "Hollow Knight", exe: "hollow_knight.exe", steamAppID: 367520).isEmpty, "other games get none")
check(F.fixes(title: "Requiem", exe: "re9.exe", steamAppID: 3764200).isEmpty, "a fix not in this build's catalog is hidden")
check(F.fixes(title: "ELDEN RING", exe: "Game/eldenring.exe", steamAppID: 1245620).isEmpty, "test build: a fix already on for this game is hidden")
check(F.fixes(title: "BeamNG.drive", exe: "", steamAppID: 284160).isEmpty, "test build: BeamNG's two are on by default, both hidden")
TestDefaults.isTestBuild = false
check(F.fixes(title: "ELDEN RING", exe: "Game/eldenring.exe", steamAppID: 1245620).map(\.id) == ["gs-empty-stagein"], "public build: shown")
check(F.fixes(title: "BeamNG.drive", exe: "", steamAppID: 284160).count == 2, "public build: BeamNG's two shown")
// (game-fixes-auto) a one-line fix the build turns on by itself for this game has no switch, in any build.
let dpi = F.table.first { $0.id == "system-dpi-96" }!
check(!F.onByMadeira(dpi, exe: "portal2.exe", steamAppID: 620, auto: false), "auto off: Portal 2's DPI fix is not on by Madeira")
check(F.onByMadeira(dpi, exe: "portal2.exe", steamAppID: 620, auto: true), "auto on: Portal 2's DPI fix is on by Madeira (hidden)")
check(!F.onByMadeira(dpi, exe: "hl2.exe", steamAppID: 220, auto: true), "auto on: another game is not")
let reopenRow = F.table.first { $0.id == "child-desktop-reopen" }!
check(!F.onByMadeira(reopenRow, exe: "fifa.exe", steamAppID: nil, auto: true), "a two-line fix (FIFA 12 reopen + d3d9) stays a switch")
TestDefaults.isTestBuild = true

// On and off
let reopen = F.table.first { $0.id == "child-desktop-reopen" }!
let start = "# Recommended\npool-split = 1\n"
let on = F.turnedOn(reopen, in: start)!
check(on == start + "\n# New fix turned on from the game page: child-desktop-reopen\nenv.MADEIRA_CHILD_DESKTOP_REOPEN = 1\nd3d9 = wined3d\n", "on: header then both lines at the end")
check(F.isOn(reopen, in: on) && !F.isOn(reopen, in: start), "isOn reads the lines")
check(F.turnedOn(reopen, in: on) == nil, "on twice changes nothing")
check(F.turnedOff(reopen, in: on) == start, "off gives back the file as it was")
let had = "d3d9 = wined3d\n"
let on2 = F.turnedOn(reopen, in: had)!
check(!on2.hasSuffix("d3d9 = wined3d\nd3d9 = wined3d\n") && on2.contains("env.MADEIRA_CHILD_DESKTOP_REOPEN = 1"), "a line the player already had is not written twice")
check(F.turnedOff(reopen, in: on2) == had, "off keeps the player's own d3d9 line")
let hand = "env.MADEIRA_CHILD_DESKTOP_REOPEN=1\nd3d9 = wined3d\nfoo = 2\n"
check(F.turnedOff(reopen, in: hand) == "foo = 2\n", "no header (edited by hand): the fix's lines come out, others stay")
check(F.turnedOff(reopen, in: "") == "", "off on an empty file stays empty")
check(F.turnedOff(reopen, in: on + "x = 1\n").hasSuffix("pool-split = 1\nx = 1\n"), "a line added after the block stays")

// set() writes the game's own file
let path = "C:\\FIFA 12\\fifa.exe"
check(F.set(true, reopen, windowsPath: path, title: "FIFA 12") && F.isOn(reopen, in: GameProfile(windowsPath: path).text), "set on writes the game's file")
check(F.set(false, reopen, windowsPath: path, title: "FIFA 12") && GameProfile(windowsPath: path).text == "", "set off empties it again")
check(LogStore.shared.lines.last?.hasPrefix("[fix-toggle] FIFA 12: child-desktop-reopen off") == true, "[fix-toggle] log line")

print(bad == 0 ? "ALL PASS" : "FAILED: \(bad)"); exit(bad == 0 ? 0 : 1)
