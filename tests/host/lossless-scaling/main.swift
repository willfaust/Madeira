// SPDX-License-Identifier: GPL-3.0-only
// Copyright 2026 thebcd69 (BCD)
// BCD Material: additional terms under GPL-3.0 section 7 apply; see LICENSE-BCD.md. Modified for Madeira in December 2026.
// Portions copyright 2026 The Porthole authors: code taken from https://github.com/tylerkaska112/Porthole (commit 99ec315:
// app/Tests/Licence/main.swift) under GPL-3.0-or-later and modified for BCD in November 2026. See THIRD-PARTY-NOTICES.md.
//
// The Swift half of tests/host/check-lossless-scaling.py: app/Madeira/LosslessScaling.swift compiled as it is and run on the host. No
// file of Lossless Scaling is here or needed: the DLL in this test is made up below.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
import Crypto
#endif

func L(_ text: String) -> String { text }
#if canImport(CryptoKit) || canImport(Crypto)
let realCrypto = true
#else
let realCrypto = false   // crypto_stand_in.swift: the rules are checked, not the cryptography
#endif
var failures = 0
func require(_ ok: @autoclosure () -> Bool, _ what: String) {
    if ok() { print("PASS: " + what) } else { print("FAIL: " + what); failures += 1 }
}

// ---- the receipt ---------------------------------------------------------------------------------------------------------------
let key = SymmetricKey(size: .bits256)
let other = SymmetricKey(size: .bits256)
let t0 = Date(timeIntervalSince1970: 1_800_000_000)
let day: TimeInterval = 86_400
let me = LosslessLicence.account(name: "SomeAccount")
let someoneElse = LosslessLicence.account(name: "another")

require(me == LosslessLicence.account(name: "someaccount") && me.count == 64 && !me.contains("some"), "the account is a SHA-256 of its name, whatever the case; the name is not in it")
let r = LosslessLicence.issue(account: me, now: t0, key: key)
require(LosslessLicence.status(of: r, now: t0, signedInAccount: me, key: key) == .valid(daysLeft: 7), "a fresh receipt is valid for the whole week")
require(LosslessLicence.status(of: r, now: t0.addingTimeInterval(day + 60), signedInAccount: me, key: key) == .valid(daysLeft: 6), "... for 6 more days after a day")
require({ if case .valid(let d) = LosslessLicence.status(of: r, now: t0.addingTimeInterval(6.5 * day), signedInAccount: me, key: key) { return d <= 1 } else { return false } }(),
        "... and on its last day")
require(LosslessLicence.status(of: r, now: t0.addingTimeInterval(7 * day + 60), signedInAccount: me, key: key) == .expired, "it runs out after the week")
require(LosslessLicence.status(of: r, now: t0, signedInAccount: someoneElse, key: key) == .otherAccount, "a receipt for another account does not count for this one")
require(LosslessLicence.status(of: r, now: t0, signedInAccount: nil, key: key) == .otherAccount, "nobody signed in: it does not count")

var edited = r; edited.verifiedAt = t0.addingTimeInterval(5 * day)
require(LosslessLicence.status(of: edited, now: t0.addingTimeInterval(5 * day), signedInAccount: me, key: key) == .tampered, "a changed date does not verify")
edited = r; edited.account = someoneElse
require(LosslessLicence.status(of: edited, now: t0, signedInAccount: someoneElse, key: key) == .tampered, "a changed account does not verify")
require(LosslessLicence.status(of: r, now: t0, signedInAccount: me, key: other) == .tampered, "a receipt made with another device's key does not verify")
var wrongApp = r; wrongApp.appID = 440
require(LosslessLicence.status(of: wrongApp, now: t0, signedInAccount: me, key: key) == .tampered, "a receipt for another app does not verify")
require(LosslessLicence.appID == 993090 && LosslessLicence.graceDays == 7, "the app is Lossless Scaling (993090) and the week is seven days")

let used = LosslessLicence.seen(r, now: t0.addingTimeInterval(5 * day), key: key)
require(used.lastSeen == t0.addingTimeInterval(5 * day)
        && LosslessLicence.status(of: used, now: t0.addingTimeInterval(5 * day), signedInAccount: me, key: key) == .valid(daysLeft: 2), "using it moves lastSeen forward and stays valid")
require(LosslessLicence.status(of: used, now: t0.addingTimeInterval(2 * day), signedInAccount: me, key: key) == .tampered, "a clock set back by days after a use is noticed")
require(LosslessLicence.status(of: used, now: t0.addingTimeInterval(5 * day - 3600), signedInAccount: me, key: key) == .valid(daysLeft: 3), "a small step back (time zone, correction) is not")
require(LosslessLicence.seen(used, now: t0, key: key).lastSeen == used.lastSeen, "seen never moves lastSeen back")
var future = LosslessLicence.issue(account: me, now: t0.addingTimeInterval(30 * day), key: key)
require(LosslessLicence.status(of: future, now: t0, signedInAccount: me, key: key) == .tampered, "a licence 'verified' in the future is refused")
require({ let d = try! JSONEncoder().encode(r); let back = try! JSONDecoder().decode(LosslessLicence.Receipt.self, from: d)
          return back == r && LosslessLicence.status(of: back, now: t0, signedInAccount: me, key: key) == .valid(daysLeft: 7) }(), "a receipt survives being saved and read")

// ---- the sealed file -------------------------------------------------------------------------------------------------------------
let plain = Data((0..<4096).map { UInt8($0 & 0xff) })
let secret = SymmetricKey(size: .bits256)
let sealed = try! LosslessLicence.seal(plain, deviceSecret: secret, account: me)
require(sealed.count > plain.count && sealed.range(of: plain.prefix(64)) == nil, "the sealed file does not contain the file")
require((try? LosslessLicence.open(sealed, deviceSecret: secret, account: me)) == plain, "it opens for the same device and account")
require((try? LosslessLicence.open(sealed, deviceSecret: secret, account: someoneElse)) == nil, "it does not open for another account")
require((try? LosslessLicence.open(sealed, deviceSecret: SymmetricKey(size: .bits256), account: me)) == nil, "it does not open on another device")
var broken = sealed; broken[broken.count / 2] ^= 0x01
require((try? LosslessLicence.open(broken, deviceSecret: secret, account: me)) == nil, "a changed byte is noticed")
require((try! LosslessLicence.seal(plain, deviceSecret: secret, account: me)) != sealed, "sealing twice gives different bytes (a new nonce each time)")
if realCrypto { require(LosslessLicence.sha256(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "sha256 is the usual one") }

// ---- the shaders in a DLL (a made-up one: a PE file whose .rsrc section holds RCDATA resources) ----------------------------------
/// A PE file with one section, .rsrc, holding the given RCDATA resources (and one of another type), laid out as a linker does.
func makeDLL(_ resources: [Int: Data], sectionVA: Int = 0x3000) -> Data {
    var rsrc = Data()
    func u16(_ v: Int) -> Data { var le = UInt16(v).littleEndian; return withUnsafeBytes(of: &le) { Data($0) } }
    func u32(_ v: Int) -> Data { var le = UInt32(truncatingIfNeeded: v).littleEndian; return withUnsafeBytes(of: &le) { Data($0) } }
    func dirHeader(ids: Int) -> Data { u32(0) + u32(0) + u16(0) + u16(0) + u16(0) + u16(ids) }
    let ids = resources.keys.sorted()
    // root: two types (3 = an icon, to be passed over; 10 = RCDATA)
    let rootSize = 16 + 2 * 8
    let iconDirAt = rootSize, iconDirSize = 16 + 8                    // one icon, id 1
    let iconLangAt = iconDirAt + iconDirSize, iconLangSize = 16 + 8
    let typeDirAt = iconLangAt + iconLangSize, typeDirSize = 16 + ids.count * 8
    let langDirsAt = typeDirAt + typeDirSize, langDirSize = 16 + 8
    let dataEntriesAt = langDirsAt + ids.count * langDirSize
    let iconEntryAt = dataEntriesAt + ids.count * 16
    var blobAt = iconEntryAt + 16 + 64                                  // the icon's 64 bytes sit before the blobs
    rsrc += dirHeader(ids: 2) + u32(3) + u32(0x8000_0000 | iconDirAt) + u32(10) + u32(0x8000_0000 | typeDirAt)
    rsrc += dirHeader(ids: 1) + u32(1) + u32(0x8000_0000 | iconLangAt)
    rsrc += dirHeader(ids: 1) + u32(1033) + u32(iconEntryAt)
    rsrc += dirHeader(ids: ids.count)
    for (i, id) in ids.enumerated() { rsrc += u32(id) + u32(0x8000_0000 | (langDirsAt + i * langDirSize)) }
    for i in ids.indices { rsrc += dirHeader(ids: 1) + u32(1033) + u32(dataEntriesAt + i * 16) }
    var blobs = Data()
    for id in ids {
        let blob = resources[id]!
        rsrc += u32(sectionVA + blobAt) + u32(blob.count) + u32(0) + u32(0)
        blobs += blob
        blobAt += blob.count
    }
    rsrc += u32(sectionVA + iconEntryAt + 16) + u32(64) + u32(0) + u32(0)
    rsrc += Data("DXBC".utf8) + Data(repeating: 0x49, count: 60)        // an icon that happens to start like a shader: not RCDATA, never taken
    rsrc += blobs
    var file = Data([0x4d, 0x5a]) + Data(repeating: 0, count: 0x3a) + u32(0x80) + Data(repeating: 0, count: 0x40)
    let optSize = 0xf0
    file += u32(0x4550) + u16(0x8664) + u16(1) + u32(0) + u32(0) + u32(0) + u16(optSize) + u16(0x2022)
    file += Data(repeating: 0, count: optSize)
    let rawAt = 0x400
    file += Data(".rsrc\0\0\0".utf8) + u32(rsrc.count) + u32(sectionVA) + u32(rsrc.count) + u32(rawAt) + Data(repeating: 0, count: 16)
    file += Data(repeating: 0, count: rawAt - file.count)
    return file + rsrc
}
/// A compute shader as the compiler writes it, as far as the thread group: a customdata block and a declaration come before it.
func shader(_ id: Int, size: Int = 96, group: Int? = nil) -> Data {
    let g = group ?? LosslessShaders.group(id)
    func u32(_ v: Int) -> Data { var le = UInt32(truncatingIfNeeded: v).littleEndian; return withUnsafeBytes(of: &le) { Data($0) } }
    var code = [0x50050, 0, 53, 4, 7, 7, 0x0100_086a, 155 | 4 << 24, g, g, 1, 0x0100_003e]
    code[1] = code.count
    let pad = max(0, size - 36 - 8 - code.count * 4)
    let chunk = Data("SHEX".utf8) + u32(code.count * 4 + pad) + code.reduce(Data()) { $0 + u32($1) } + Data(repeating: UInt8(id & 0xff), count: pad)
    return Data("DXBC".utf8) + Data(repeating: UInt8(id & 0xff), count: 16) + u32(1) + u32(36 + chunk.count) + u32(1) + u32(36) + chunk
}

var resources: [Int: Data] = [:]
for id in 101...302 { resources[id] = shader(id, size: 64 + id) }     // as the real file: 202 compute shaders, the frame generation's among them
resources[400] = Data("not a shader, but long enough to be one".utf8) + Data(repeating: 0, count: 40)
let dll = makeDLL(resources)

require(Set(LosslessShaders.required) == Set(255...302) && LosslessShaders.required.count == 48, "the frame generation's shaders are the 48 ids 255 to 302")
let got = LosslessShaders.extract(from: dll)
require(Set(got.keys) == Set(255...302), "from a DLL with 202 shaders only the frame generation's 48 are read: none of ids 101 to 254 (the upscalers' among them)")
require((255...302).allSatisfy { got[$0] == resources[$0] }, "each one byte for byte")
require(LosslessShaders.extract(from: dll, wanted: [147, 400, 9999]).keys.sorted() == [147], "a resource is taken only when asked for by id and only when it is a DXBC blob")
require(LosslessShaders.extract(from: Data(repeating: 0x41, count: 4096)).isEmpty && LosslessShaders.extract(from: Data()).isEmpty, "garbage gives no shaders")
require(LosslessShaders.extract(from: Data([0x4d, 0x5a] + [UInt8](repeating: 0, count: 200))).isEmpty, "a PE header with no resources gives no shaders")
require(LosslessShaders.extract(from: dll.prefix(dll.count - 2000)).count < 48, "a file cut short gives fewer shaders, and nothing is read past its end")
for cut in stride(from: 0, to: dll.count, by: 37) { _ = LosslessShaders.extract(from: dll.prefix(cut)) }
var noise = dll
for i in stride(from: 0x400, to: min(noise.count, 0x400 + 4000), by: 3) { noise[i] = noise[i] &+ 0x91 }
_ = LosslessShaders.extract(from: noise)
require(true, "cut-off and damaged files are read without a crash")
let embedded = Data(repeating: 7, count: 13) + dll
require(Set(LosslessShaders.extract(from: embedded.suffix(from: 13)).keys) == Set(255...302), "a slice of a larger buffer reads the same")

let box = LosslessShaders.container(from: dll)
require(box != nil, "the container is made when every needed shader is there")
if let box {
    func u32(_ o: Int) -> Int { (0..<4).reduce(0) { $0 | Int(box[box.startIndex + o + $1]) << (8 * $1) } }
    require(box.prefix(4) == Data("LSFG".utf8) && u32(4) == 1 && u32(8) == 48, "its head: LSFG, version 1, 48 shaders")
    var o = 12, ids: [Int] = [], ok = true
    while o + 8 <= box.count {
        let id = u32(o), n = u32(o + 4)
        ok = ok && box.subdata(in: (o + 8)..<(o + 8 + n)) == resources[id]
        ids.append(id); o += 8 + n
    }
    require(ok && ids == Array(255...302) && o == box.count, "then (id, size, bytes) for 255 to 302 in order, and nothing after")
    require(box.range(of: resources[147]!) == nil && box.range(of: resources[101]!) == nil && box.count < dll.count / 2, "no other resource of the DLL is in it")
}
var missing = resources; missing[280] = nil
require(LosslessShaders.container(from: makeDLL(missing)) == nil, "a DLL without one of the needed shaders (another version) gives no container")
var notShader = resources; notShader[300] = Data(repeating: 0x20, count: 200)
require(LosslessShaders.container(from: makeDLL(notShader)) == nil, "... and so does one where a needed resource is not a shader")

// ---- whether the file is one the passes were written for (Madeira: Lossless Scaling 3.3 brought LSFG 4) ------------------------------
require([255, 256, 279, 302, 280, 267].map(LosslessShaders.group) == [64, 16, 32, 32, 8, 8], "the thread groups the engine's dispatches count on")
require(LosslessShaders.threadGroup(shader(255)) == [64, 64, 1] && LosslessShaders.threadGroup(Data("DXBC".utf8)) == nil && LosslessShaders.threadGroup(Data()) == nil,
        "a shader's thread group is read past the declarations before it; garbage has none")
for cut in 0..<shader(255).count { _ = LosslessShaders.threadGroup(shader(255).prefix(cut)) }
require(LosslessShaders.fit(dll) == .yes, "a file with the 48 shaders and their thread groups fits")
var newer = resources; newer[300] = shader(300, group: 16); for id in 401...432 { newer[id] = shader(id) }
require(LosslessShaders.fit(makeDLL(newer)) == .unsure, "the same numbers with another shader behind one of them: not sure, so an older version is tried")
require(LosslessShaders.fit(makeDLL(missing)) == .no && LosslessShaders.fit(Data()) == .no, "a needed shader missing: no")
var withFour = resources; for id in 401...432 { withFour[id] = shader(id) }
require(LosslessShaders.fit(makeDLL(withFour)) == .yes, "a file that holds LSFG 4's shaders (401 to 432) beside the 3.1 ones fits")
require(LosslessShaders.branches.first == "public" && LosslessShaders.branches.contains("legacy_3.1"), "the current version is tried first, then the ones Steam keeps")

// ---- a game's line and the control file -----------------------------------------------------------------------------------------
typealias LS = LosslessScaling
require([nil, "", "0", "4", "x"].allSatisfy { LS.generated($0) == nil }, "no line, 0, 4 or a word: off")
require(LS.generated("1") == 1 && LS.generated(" 3 ") == 3, "1 to 3: that many frames added")
require(LS.flow(nil) == 1 && LS.flow("2") == 2 && LS.flow("9") == 4 && LS.flow("0.2") == 1 && LS.flow("x") == 1 && LS.flow("nan") == 1, "the flow divisor: 1 to 4, 1 without a line")
require(LS.Control() == LS.Control(enabled: false, generated: 1, flow: 1, performance: true), "a control starts off, one frame, the lighter passes")
require(LS.Control(enabled: true, generated: 2, flow: 2, performance: false).text(hz: 120)
        == "enabled=1\ngenerated=2\nflow=2.0\nforce=0\nperformance=0\nmeasure=0\nhz=120\n", "the control file's text, as the engine reads it")
require(LS.Control(enabled: true, generated: 9, flow: 40).text(hz: 60).contains("generated=3\nflow=4.0\n"), "numbers out of range are brought in")
require(LS.windowsControlPath == #"C:\ProgramData\Madeira\lsfg.ctl"# && LS.windowsShaderPath == #"C:\ProgramData\Madeira\lsfg.bin"# && LS.folder == "ProgramData/Madeira",
        "the files are in Madeira's own folder of the prefix")
require([1, 1.33, 2, 4, 1.5, 3.2].map(LS.flowStep) == [1, 1.33, 2, 4, 1.33, 4] && LS.flowSteps == [1, 1.33, 2, 4], "the menu's four steps")
let st = LS.parse(status: "state=generating\ngame=41.2\ngenerated=40.9\ncost=1.90\nsize=1408x648\nflow=704x324\nscreen=120\n")
require(st["state"] == "generating" && st["flow"] == "704x324", "the status file's lines")
let on = LS.Control(enabled: true)
require(LS.words(control: on, status: st) == "Making 40.9 extra frames a second. The game draws 41.2.", "generating, in words")
require(LS.words(control: LS.Control(), status: st) == "", "off says nothing whatever the engine said last")
require(LS.words(control: on, status: ["state": "error", "message": "the shader file is not there"]) == "Not possible here: the shader file is not there", "an error says why")
require(LS.words(control: on, status: [:]).hasPrefix("Waiting for the game to draw"), "nothing from the engine yet")
require(LS.words(control: on, status: ["state": "running"]).contains("cannot show more"), "a game as fast as the screen")
require(LS.Setup().words.hasPrefix("Sign in to Steam first") && LS.Setup(signedIn: true).words == "Not set up yet.", "signed out; signed in with nothing stored")
require(LS.Setup(signedIn: true, owned: false).words.contains("does not own"), "Steam said no")
require(LS.Setup(signedIn: true, installed: true, status: .valid(daysLeft: 5)).usable && !LS.Setup(signedIn: true, installed: true, status: .expired).usable
        && !LS.Setup(signedIn: true, installed: false, status: .valid(daysLeft: 5)).usable && !LS.Setup(signedIn: true, installed: true, status: .otherAccount).usable,
        "usable only with the file and a valid receipt")
require(LS.Setup(signedIn: true, installed: true, status: .valid(daysLeft: 5)).words.hasSuffix(": 5."), "ready, with the days")
require(LosslessLicence.renewalDue(.expired) && LosslessLicence.renewalDue(.valid(daysLeft: 4)) && !LosslessLicence.renewalDue(.valid(daysLeft: 5))
        && !LosslessLicence.renewalDue(.otherAccount) && !LosslessLicence.renewalDue(.tampered) && !LosslessLicence.renewalDue(nil),
        "looked up again by itself with four days left or none, never for another account's or a changed receipt")

print(failures == 0 ? "ALL PASS" : "FAILED: \(failures)")
exit(failures == 0 ? 0 : 1)
