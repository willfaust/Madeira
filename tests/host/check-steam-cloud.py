#!/usr/bin/env python3
"""Steam Cloud sync decisions (app/Madeira/SteamCloud.swift SteamCloudPlan); no Steam runs. Compiles
the production SteamCloudEntry and SteamCloudPlan and checks what each comparison leads to against
the record of the last sync: one-sided changes are copied, two-sided ones wait for a choice, and a
save synced before that is now missing on this device is a choice whose mark keeps a new save of
that name from going up over the cloud's copy unasked (the reset-prefix case), and runs the
production comparison (SteamCloudPaths, SteamCloudAudit) over a synthetic prefix: a save folder
named with {64BitSteamID} gets a cloud name with the ID filled in, the name the cloud lists for
that file. Source checks: Steam Cloud is on unless Settings › Steam turns it off, and off stops every
check, transfer and Play prompt; turning it back on starts clean; a game not checked yet syncs before
Play, every upload that replaces a cloud file backs up the cloud's copy first, and backups are in
Documents.
"""
from pathlib import Path
import os, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
SWIFTC = os.environ.get('SWIFTC') or shutil.which('swiftc') or str(Path.home() / '.local/share/swiftly/bin/swiftc')
failures = 0


def require(condition, label):
    global failures
    print(('PASS: ' if condition else 'FAIL: ') + label)
    if not condition:
        failures += 1


cloud = (app / 'SteamCloud.swift').read_text()
owned = (app / 'SteamOwnedLibrary.swift').read_text()
compare = cloud[cloud.index('// MARK: - Where a cloud path lives in the Wine prefix'):cloud.index('// MARK: - Download')]
compare = compare[:compare.index('// MARK: - One Windows profile per prefix')] + compare[compare.index('// MARK: - Comparison'):]
plan = cloud[cloud.index('// MARK: - What to do with a comparison'):cloud.index('// MARK: - Upload')]
state = cloud[cloud.index('// MARK: - State the interface shows'):]

# ------------------------------------------------------------------ static
require('SteamSignIn.flag("MADEIRA_STEAM_CLOUD", default: true)' in owned,
        'Steam Cloud is on unless turned off (env.MADEIRA_STEAM_CLOUD = 0)')
onboarding = (app / 'Onboarding.swift').read_text()
games = (app / 'SteamGames.swift').read_text()
steam_settings = onboarding[onboarding.index('struct SteamSettingsSection'):onboarding.index('// MARK: - Madeira Dock in the library')]
require('Toggle("Steam Cloud saves", isOn: $cloud.on)' in steam_settings and 'SteamCloudSetting.shared' in steam_settings,
        'Settings › Steam has the Steam Cloud saves switch')
require('MadeiraConfig.set("env.MADEIRA_STEAM_CLOUD", on ? nil : "0")' in games
        and 'SteamOwnedLibrary.shared.cloudTurnedOff()' in games,
        'the switch is kept in madeira.cfg and turning it off reaches the library')
hold = owned[owned.index('func cloudHold('):owned.index('// MARK: Upload and quit')]
require('guard Self.cloudEnabled else { noteCloudOff(); return nil }' in hold
        and 'guard Self.cloudPlayCheck else { return nil }' in hold,
        'off: Play neither waits nor asks')
require('static var cloudQuitEnabled: Bool { cloudEnabled &&' in owned and 'if SteamOwnedLibrary.cloudEnabled {' in games
        and 'if SteamOwnedLibrary.cloudEnabled, !steam.cloudUndecided.isEmpty {' in games,
        "off: the game page's section, the library's note and the upload button are hidden")
require(owned.count('Self.cloudEnabled else { throw CancellationError() }') == 3
        and 'guard Self.cloudEnabled, !cloudBusy.contains(appID)' in owned,
        'off: a running transfer stops between files and no choice is applied')
turned_on = owned[owned.index('func cloudTurnedOn()'):owned.index('func cloudTurnedOff()')]
require('cloud.removeAll()' in turned_on and 'cloudAudited = false' in turned_on
        and turned_on.index('cloudBusy.isEmpty') < turned_on.index('cloud.removeAll()'),
        'turning it back on drops earlier results and syncs again once running transfers ended')
require(owned.count('"[steam-cloud] off (setting)"') == 1 and 'private var cloudOffLogged = false' in owned,
        'off is logged once per app run')
require('guard let state = cloud[appID] else { return .stale }' in owned,
        'Play on a game not checked yet in this app run syncs it first, without asking')
upload = owned[owned.index('private func upload(_ appID: Int'):owned.index('// MARK: Before Play')]
require(upload.index('cloudFile(appID, entry)') < upload.index('.cloudBeginAppUploadBatch'),
        "an upload fetches the cloud's copy of every file it replaces before the batch opens")
require('appendingPathComponent("cloud", isDirectory: true)' in upload,
        "the cloud's copies go to the backup's cloud/ folder")
require('urls(for: .documentDirectory' in owned and '"Steam Cloud Backups"' in owned,
        'backups are in Documents (Files › Madeira › Steam Cloud Backups)')
require('$0.kind == .cloudOnly' in owned[owned.index('func resolveCloud'):owned.index('private func download(')],
        "keeping this device's side leaves a missing save missing instead of uploading nothing")

begun = upload.index('.cloudClientBeginFileUpload')
stored = upload.index('SteamCloudUploadBlock.alreadyStored(result: reply.eresult, blocks: answer.blocks.count)')
require('MadeiraConfig.flag("MADEIRA_STEAM_CLOUD_DEDUPE")' in owned
        and begun < stored < upload.index('SteamCloudTransfer.send(file') < upload.index('.cloudClientCommitFileUpload')
        and 'if Self.cloudDedupe, SteamCloudUploadBlock.alreadyStored' in upload,
        'a save whose content Steam already stores is counted before anything is sent or committed')
require('blocks == 0 && [0, 1, 29].contains(result)' in cloud,
        'only an answer with no blocks and no other refusal counts as already stored')
require('MadeiraConfig.flag("MADEIRA_STEAM_CLOUD_RESUME")' in owned
        and 'cloudCutOff' in owned[owned.index('func checkCloud('):owned.index('private func upload(_ appID: Int')],
        'a check cut off by a game start is not kept as a failure')

# ------------------------------------------------------------------ Swift
main = r'''
import Foundation
enum MadeiraConfig { static func flag(_ name: String, fallback: Bool = true) -> Bool { fallback } }
enum SteamAppInfo {
    struct SaveFile: Equatable { var root: String; var path: String; var pattern: String; var recursive: Bool; var platforms: [String] }
    struct RootOverride: Equatable { var root: String; var os: String; var useInstead: String; var addPath: String }
}
struct SteamCloudFile { var prefix: String; var name: String; var sha: Data; var timestamp: UInt64; var size: UInt64; var persistState: UInt32
    var path: String { prefix + name } }
struct SteamCloudListing { var changeNumber: UInt64 = 0; var files: [SteamCloudFile] = [] }

var failed = 0
func check(_ ok: Bool, _ label: String) { print((ok ? "PASS: " : "FAIL: ") + label); if !ok { failed += 1 } }

var reconnected = SteamCloudState()
reconnected.phase = .failed("storage unavailable")
reconnected.checked = Date()
reconnected.problem = "old provider error"
reconnected.conflicts = [SteamCloudEntry(path: "save.dat", kind: .cloudOnly)]
let savedConflicts = reconnected.conflicts
reconnected.retryFailedCheck()
check(reconnected.phase == .ready && reconnected.checked == nil && reconnected.problem == nil,
      "reconnected storage requires a fresh cloud audit instead of retaining its failed check")
check(reconnected.conflicts == savedConflicts, "reconnect preserves unresolved save decisions")
reconnected.phase = .uploading(done: 1, of: 2)
let uploading = reconnected
reconnected.retryFailedCheck()
check(reconnected == uploading, "reconnect does not disturb an active cloud transfer")

func sha(_ byte: UInt8) -> Data { Data(repeating: byte, count: 20) }
func hex(_ byte: UInt8) -> String { SteamCloudPlan.hex(sha(byte)) }
let path = "%WinAppDataLocalLow%Studio/Game/save.dat"
let key = path.lowercased()
func e(_ kind: SteamCloudEntry.Kind, cloud: UInt8? = nil, local: UInt8? = nil) -> SteamCloudEntry {
    var x = SteamCloudEntry(path: path, kind: kind)
    if let cloud { x.cloudSHA = sha(cloud) }
    if let local { x.localSHA = sha(local) }
    return x
}
func plan(_ x: SteamCloudEntry, _ known: String?) -> SteamCloudPlan {
    SteamCloudPlan.make(audit: SteamCloudAudit(entries: [x]), baseline: known.map { [key: $0] } ?? [:])
}
func only(_ p: SteamCloudPlan) -> String {
    p.download.count == 1 && p.upload.isEmpty && p.conflicts.isEmpty ? "download"
    : p.upload.count == 1 && p.download.isEmpty && p.conflicts.isEmpty ? "upload"
    : p.conflicts.count == 1 && p.download.isEmpty && p.upload.isEmpty ? "ask"
    : p.download.isEmpty && p.upload.isEmpty && p.conflicts.isEmpty ? "nothing" : "mixed"
}

// One-sided changes are copied; two-sided ones and no record wait for a choice.
check(only(plan(e(.differ, cloud: 1, local: 2), hex(1))) == "upload", "changed on this device only: uploaded")
check(only(plan(e(.differ, cloud: 2, local: 1), hex(1))) == "download", "changed in the cloud only: downloaded")
check(only(plan(e(.differ, cloud: 2, local: 3), hex(1))) == "ask", "changed on both sides: a choice")
check(only(plan(e(.differ, cloud: 2, local: 3), nil)) == "ask", "different with no record: a choice")
check(only(plan(e(.cloudOnly, cloud: 1), nil)) == "download", "new in the cloud: downloaded")
check(only(plan(e(.localOnly, local: 1), nil)) == "upload", "new on this device: uploaded")
check(only(plan(e(.localOnly, local: 1), hex(1))) == "nothing", "deleted in the cloud: not sent back")
check(only(plan(e(.localOnly, local: 2), hex(1))) == "upload", "deleted in the cloud and changed here since: sent up")
let same = plan(e(.same, cloud: 4, local: 4), SteamCloudPlan.missingMark + hex(1))
check(only(same) == "nothing" && same.settled[key] == hex(4), "identical on both sides: recorded, replacing any mark")

// Synced before, missing on this device now: a choice, and the record is marked.
let lost = plan(e(.cloudOnly, cloud: 1), hex(1))
check(only(lost) == "ask", "synced before and missing here: a choice, not ignored")
check(lost.settled[key] == SteamCloudPlan.missingMark + hex(1), "  and the record is marked missing")
check(only(plan(e(.cloudOnly, cloud: 1), SteamCloudPlan.missingMark + hex(1))) == "ask", "  still a choice while marked")
check(plan(e(.cloudOnly, cloud: 1), SteamCloudPlan.missingMark + hex(1)).settled.isEmpty, "  the mark is not rewritten")

// The reset-prefix case: the device lost the save, the game started fresh and wrote a
// new one, and the cloud still holds the synced progress. Without the mark this was a
// change on this device only, uploaded over the cloud's progress.
check(only(plan(e(.differ, cloud: 1, local: 9), hex(1))) == "upload", "(no mark: a fresh save would go up unasked)")
check(only(plan(e(.differ, cloud: 1, local: 9), SteamCloudPlan.missingMark + hex(1))) == "ask",
      "a save that reappears after it went missing: a choice, never uploaded unasked")
check(only(plan(e(.differ, cloud: 2, local: 9), SteamCloudPlan.missingMark + hex(1))) == "ask", "  also when the cloud moved on")

// No complete local hash is not evidence of a local edit. Do not transfer automatically.
check(only(plan(e(.differ, cloud: 1), hex(1))) == "ask", "unreadable local save with unchanged cloud: no automatic upload")
check(only(plan(e(.differ, cloud: 2), hex(1))) == "ask", "unreadable local save with changed cloud: no automatic download")
check(only(plan(e(.localOnly), nil)) == "nothing", "unreadable local-only save: no upload")

// The user chose to leave it missing.
let deleted = SteamCloudPlan.deletedMark + hex(1)
check(only(plan(e(.cloudOnly, cloud: 1), deleted)) == "nothing", "left missing by choice: not asked again")
check(only(plan(e(.cloudOnly, cloud: 2), deleted)) == "download", "  the cloud's copy changed since: downloaded (nothing here to lose)")
check(only(plan(e(.differ, cloud: 1, local: 9), deleted)) == "ask", "  a new save of that name later: a choice")

// The production comparison over a prefix laid out like a game that keeps its saves in
// <install>/savedata/<64-bit Steam ID>/ (ufs path "savedata/{64BitSteamID}").
let steamID: UInt64 = 76561198000000001
let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cloud-\(getpid())", isDirectory: true)
let drive = tmp.appendingPathComponent("drive_c", isDirectory: true)
let install = drive.appendingPathComponent("steamapps/common/Game", isDirectory: true)
let saves = install.appendingPathComponent("savedata/\(steamID)", isDirectory: true)
try! FileManager.default.createDirectory(at: saves, withIntermediateDirectories: true)
try! FileManager.default.createDirectory(at: drive.appendingPathComponent("users/player/AppData", isDirectory: true), withIntermediateDirectories: true)
let bytes = Data("progress".utf8)
try! bytes.write(to: saves.appendingPathComponent("data_0.sav"))
let paths = SteamCloudPaths(drive: drive, userFolder: drive.appendingPathComponent("users/player", isDirectory: true),
                            installFolder: install, remoteFolder: tmp.appendingPathComponent("remote", isDirectory: true),
                            steamID: steamID, overrides: [])
let ufs = [SteamAppInfo.SaveFile(root: "gameinstall", path: "savedata/{64BitSteamID}", pattern: "*", recursive: false, platforms: [])]
let name = "%GameInstall%savedata/\(steamID)/data_0.sav"
let local = try! SteamCloudAudit.run(listing: SteamCloudListing(), saveFiles: ufs, paths: paths)
check(local.entries.count == 1 && local.entries[0].kind == .localOnly, "a device-only save in a {64BitSteamID} folder is found")
check(local.entries.first?.path == name, "  its cloud name has the ID filled in (\(local.entries.first?.path ?? "-"))")
// Rules as some games write them: platform "all" (Psychonauts, Dark Souls PTDE), the
// placeholder in lower case (Sifu) and a path ending in "/." (100% Orange Juice).
for (label, rule) in [("platform \"all\"", SteamAppInfo.SaveFile(root: "gameinstall", path: "savedata/{64BitSteamID}", pattern: "*", recursive: false, platforms: ["all"])),
                      ("a lower-case {64bitsteamid}", SteamAppInfo.SaveFile(root: "gameinstall", path: "savedata/{64bitsteamid}", pattern: "*", recursive: false, platforms: [])),
                      ("a path ending in /.", SteamAppInfo.SaveFile(root: "gameinstall", path: "savedata/{64BitSteamID}/.", pattern: "*", recursive: false, platforms: ["windows"]))] {
    let found = try! SteamCloudAudit.run(listing: SteamCloudListing(), saveFiles: [rule], paths: paths)
    check(found.entries.count == 1 && found.entries.first?.path == name, "  a rule with \(label) finds it under the same name")
}
let macOnly = [SteamAppInfo.SaveFile(root: "gameinstall", path: "savedata/{64BitSteamID}", pattern: "*", recursive: false, platforms: ["macos"])]
check(try! SteamCloudAudit.run(listing: SteamCloudListing(), saveFiles: macOnly, paths: paths).entries.isEmpty, "  a macOS-only rule is still left out")
let listed = SteamCloudFile(prefix: "%GameInstall%savedata/\(steamID)/", name: "data_0.sav",
                            sha: SteamCloudAudit.sha1(of: saves.appendingPathComponent("data_0.sav"))!,
                            timestamp: 1, size: UInt64(bytes.count), persistState: 0)
let both = try! SteamCloudAudit.run(listing: SteamCloudListing(files: [listed]), saveFiles: ufs, paths: paths)
check(both.entries.count == 1 && both.entries[0].kind == .same, "  and once the cloud lists it under that name, the two are the same file")
// Directory/missing inputs must not become digests; the empty regular file is distinct.
check(SteamCloudAudit.sha1(of: saves) == nil, "directory input returns no digest")
check(SteamCloudAudit.sha1(of: saves.appendingPathComponent("absent")) == nil, "open error returns no digest")
let empty = saves.appendingPathComponent("empty.sav")
try! Data().write(to: empty)
check(SteamCloudAudit.sha1(of: empty) == Data(Insecure.SHA1.hash(data: Data())), "empty regular file still has its valid SHA-1")
let largeBytes = Data((0..<(2 * 1024 * 1024 + 37)).map { UInt8(truncatingIfNeeded: $0) })
let large = saves.appendingPathComponent("large.sav")
try! largeBytes.write(to: large)
check(SteamCloudAudit.sha1(of: large) == Data(Insecure.SHA1.hash(data: largeBytes)), "multi-chunk file hash includes the final short read")
// An external GameInstall folder must not follow a nested link outside its library.
let externalRoot = tmp.appendingPathComponent("external")
let externalInstall = externalRoot.appendingPathComponent("steamapps/common/External Game")
let outside = tmp.appendingPathComponent("outside")
try! FileManager.default.createDirectory(at: externalInstall, withIntermediateDirectories: true)
try! FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
try! bytes.write(to: outside.appendingPathComponent("save.dat"))
try! FileManager.default.createSymbolicLink(at: externalInstall.appendingPathComponent("saves"), withDestinationURL: outside)
var externalPaths = paths
externalPaths.installFolder = externalInstall
externalPaths.externalLibraryRoot = externalRoot
let externalListed = SteamCloudFile(prefix: "%GameInstall%saves/", name: "save.dat",
                                   sha: SteamCloudAudit.sha1(of: outside.appendingPathComponent("save.dat"))!,
                                   timestamp: 1, size: UInt64(bytes.count), persistState: 0)
do {
    _ = try SteamCloudAudit.run(listing: SteamCloudListing(files: [externalListed]), saveFiles: [], paths: externalPaths)
    check(false, "external cloud: linked ancestor must fail the audit")
} catch { check(true, "external cloud: linked ancestor fails before reading an outside save") }
let externalPattern = [SteamAppInfo.SaveFile(root: "GameInstall", path: "saves", pattern: "*", recursive: true, platforms: [])]
do {
    _ = try SteamCloudAudit.run(listing: SteamCloudListing(), saveFiles: externalPattern, paths: externalPaths)
    check(false, "external cloud: linked local-only save folder must fail the audit")
} catch { check(true, "external cloud: linked local-only save folder fails before enumeration") }
try! FileManager.default.removeItem(at: externalInstall.appendingPathComponent("saves"))
try! FileManager.default.createDirectory(at: externalInstall.appendingPathComponent("Saves"), withIntermediateDirectories: true)
try! bytes.write(to: externalInstall.appendingPathComponent("Saves/save.dat"))
let externalSafe = try! SteamCloudAudit.run(listing: SteamCloudListing(files: [externalListed]), saveFiles: [], paths: externalPaths)
check(externalSafe.entries.count == 1 && externalSafe.entries[0].kind == .same,
      "external cloud: ordinary SSD save uses case-insensitive resolution and compares normally")
try! FileManager.default.createSymbolicLink(at: externalInstall.appendingPathComponent("Saves/linked.dat"), withDestinationURL: outside.appendingPathComponent("save.dat"))
do {
    _ = try SteamCloudAudit.run(listing: SteamCloudListing(), saveFiles: externalPattern, paths: externalPaths)
    check(false, "external cloud: linked file must fail local-only enumeration")
} catch { check(true, "external cloud: linked file fails before being offered for upload") }
try! FileManager.default.createSymbolicLink(at: externalInstall.appendingPathComponent("dangling"), withDestinationURL: outside.appendingPathComponent("missing"))
do {
    _ = try externalPaths.resolve(base: externalInstall, parts: ["dangling", "new.sav"])
    check(false, "external cloud: a download must not create a file through a dangling link")
} catch { check(true, "external cloud: destination validation rejects dangling links") }
externalPaths.externalLibraryID = try! ExternalStorageIdentity.register(root: externalRoot)
try! FileManager.default.removeItem(at: externalRoot.appendingPathComponent(ExternalStorageIdentity.marker))
do {
    _ = try externalPaths.resolve(base: paths.userFolder, parts: ["Documents", "save.dat"])
    check(false, "external cloud: missing identity must fail even for an internal save")
} catch { check(true, "external cloud: missing identity prevents use of a replacement drive") }
externalPaths.externalLibraryID = nil
try! FileManager.default.moveItem(at: externalRoot, to: tmp.appendingPathComponent("unplugged"))
do {
    _ = try SteamCloudAudit.run(listing: SteamCloudListing(), saveFiles: [], paths: externalPaths)
    check(false, "external cloud: missing drive must not look like an empty library")
} catch { check(true, "external cloud: a disconnected drive fails an empty audit") }
try? FileManager.default.removeItem(at: tmp)

exit(failed == 0 ? 0 : 1)
'''

# Inject a read error after one successful chunk into a second copy of the
# production hash routine. Normal filesystem checks above use Foundation.FileHandle.
hash_code = compare[compare.index('    static func sha1('):compare.index('    private static func attributes(')]
fault_probe = r'''
final class FaultHandle {
    static var reads = 0
    init(forReadingFrom url: URL) throws {}
    func close() throws {}
    func read(upToCount count: Int) throws -> Data? {
        Self.reads += 1
        if Self.reads == 1 { return Data("partial save bytes".utf8) }
        throw CocoaError(.fileReadUnknown)
    }
}
enum ReadFailureProbe {
''' + hash_code.replace('FileHandle(forReadingFrom:', 'FaultHandle(forReadingFrom:') + r'''
}
'''
main = main.replace('exit(failed == 0 ? 0 : 1)', '''check(ReadFailureProbe.sha1(of: saves) == nil && FaultHandle.reads == 2,
      "read failure after a successful chunk discards the partial digest")
exit(failed == 0 ? 0 : 1)''')

# Linux has no CryptoKit: a small SHA-1 with the calls the production code makes (Insecure.SHA1: init, update(data:),
# finalize(), hash(data:)). On Apple platforms the real CryptoKit is imported instead.
CRYPTOKIT_SHIM = r"""
enum Insecure {
    struct SHA1 {
        private var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        private var pending = [UInt8]()
        private var length: UInt64 = 0
        init() {}
        private mutating func block(_ b: ArraySlice<UInt8>) {
            var w = [UInt32](repeating: 0, count: 80)
            let base = b.startIndex
            for i in 0..<16 { w[i] = (UInt32(b[base + 4*i]) << 24) | (UInt32(b[base + 4*i + 1]) << 16) | (UInt32(b[base + 4*i + 2]) << 8) | UInt32(b[base + 4*i + 3]) }
            for i in 16..<80 { let v = w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16]; w[i] = (v << 1) | (v >> 31) }
            var a = h[0], b2 = h[1], c = h[2], d = h[3], e = h[4]
            for i in 0..<80 {
                let f: UInt32, k: UInt32
                switch i {
                case 0..<20: f = (b2 & c) | (~b2 & d); k = 0x5A827999
                case 20..<40: f = b2 ^ c ^ d; k = 0x6ED9EBA1
                case 40..<60: f = (b2 & c) | (b2 & d) | (c & d); k = 0x8F1BBCDC
                default: f = b2 ^ c ^ d; k = 0xCA62C1D6
                }
                let t = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = (b2 << 30) | (b2 >> 2); b2 = a; a = t
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b2; h[2] = h[2] &+ c; h[3] = h[3] &+ d; h[4] = h[4] &+ e
        }
        mutating func update(data: Data) {
            length += UInt64(data.count)
            pending.append(contentsOf: data)
            while pending.count >= 64 { block(pending[0..<64]); pending.removeFirst(64) }
        }
        func finalize() -> [UInt8] {
            var copy = self
            var tail = copy.pending
            tail.append(0x80)
            while tail.count % 64 != 56 { tail.append(0) }
            let bits = copy.length * 8
            for i in (0..<8).reversed() { tail.append(UInt8((bits >> (UInt64(i) * 8)) & 0xff)) }
            var at = 0
            while at < tail.count { copy.block(tail[at..<at + 64]); at += 64 }
            return copy.h.flatMap { v in [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        }
        static func hash(data: Data) -> [UInt8] { var s = SHA1(); s.update(data: data); return s.finalize() }
    }
}
"""

with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / 'main.swift'
    src.write_text('import Foundation\n#if canImport(CryptoKit)\nimport CryptoKit\n#else\n' + CRYPTOKIT_SHIM + '#endif\n' + compare + '\n' + plan + '\n' + state + '\n' + fault_probe + '\n' + main.replace('import Foundation\n', '', 1))
    out = Path(tmp) / 'cloud'
    build = subprocess.run([SWIFTC, '-O', str(src), str(app / 'ExternalStorage.swift'), str(app / 'RegistryText.swift'), str(app / 'SteamKeyValues.swift'), '-o', str(out)], capture_output=True, text=True)
    if build.returncode != 0:
        print(build.stderr[-3000:])
        require(False, 'the production comparison and SteamCloudPlan compile on the host')
    else:
        run = subprocess.run([str(out)], capture_output=True, text=True)
        print(run.stdout, end='')
        if run.returncode != 0:
            failures += 1

print('\n%s' % ('ALL PASS' if failures == 0 else '%d FAILURE(S)' % failures))
sys.exit(0 if failures == 0 else 1)
