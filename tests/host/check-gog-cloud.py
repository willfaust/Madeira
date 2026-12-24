#!/usr/bin/env python3
"""GOG cloud saves (app/Madeira/SwiftGOG/GOGCloudSaves.swift) against a stand-in for GOG's save service on 127.0.0.1.

The stand-in follows what heroic-gogdl's saves.py sends and expects: a JSON list with the MD5 of each stored gzip, PUT with gzip,
Etag and X-Object-Meta-LocalLastModified, GET with or without Content-Encoding. Needs swiftc and zlib's header (Linux or macOS).
"""
import gzip, hashlib, http.server, json, os, shutil, subprocess, sys, tempfile, threading, urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
failures = 0


def check(ok, what):
    global failures
    print(("ok   " if ok else "FAIL ") + what)
    failures += not ok


class Cloud(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    objects, encoded, fail_put, log = {}, True, False, []

    def log_message(self, *a): pass

    def reply(self, status, body=b"", headers=()):
        self.send_response(status)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def key(self):
        if self.headers.get("Authorization") != "Bearer TOKEN": return None
        path = urllib.parse.unquote(self.path)
        return path[len("/v1/USER/42"):].lstrip("/") if path.startswith("/v1/USER/42") else None

    def do_GET(self):
        key = self.key()
        if key is None: return self.reply(403)
        if key == "":
            if not self.objects: return self.reply(404)
            rows = [{"name": n, "hash": o[1], "last_modified": "2026-12-01T10:00:00.123456+00:00", "bytes": len(o[0])} for n, o in self.objects.items()]
            return self.reply(200, json.dumps(rows).encode(), [("Content-Type", "application/json")])
        if key not in self.objects: return self.reply(404)
        body, _, when = self.objects[key]
        self.reply(200, body, [("X-Object-Meta-LocalLastModified", when)] + ([("Content-Encoding", "gzip")] if self.encoded else []))

    def do_PUT(self):
        body, key = self.rfile.read(int(self.headers["Content-Length"])), self.key()
        if key is None: return self.reply(403)
        if self.fail_put: return self.reply(500)
        good = hashlib.md5(body).hexdigest()
        assert self.headers["Etag"] == good and self.headers["Content-Encoding"] == "gzip" and "dont_sync_marker/true" in self.headers["User-Agent"]
        self.objects[key] = (body, good, self.headers["X-Object-Meta-LocalLastModified"])
        self.log.append(key)
        self.reply(200)


def put(name, data, when="2026-12-02T08:30:00+00:00", level=9):
    body = gzip.compress(data, level, mtime=0)
    Cloud.objects[name] = (body, hashlib.md5(body).hexdigest(), when)


DRIVER = r'''
import Foundation
func expect(_ ok: Bool, _ what: String) { if !ok { print("FAIL", what); exit(1) } }
func selftest() throws {
    let json = Data(#"{"content":{"Windows":{"cloudStorage":{"enabled":true,"locations":[{"name":"saves","location":"<?DOCUMENTS?>\\My Game\\Saves"},{"name":"../x","location":"<?INSTALL?>/a"}]}},"MacOS":{"cloudStorage":{"enabled":false,"locations":[]}}}}"#.utf8)
    expect(try GOGSaveLocation.parse(json, clientID: "42") == [GOGSaveLocation(name: "saves", path: "<?DOCUMENTS?>\\My Game\\Saves")], "locations")
    let off = Data(#"{"content":{"Windows":{"cloudStorage":{"enabled":false,"locations":[]}}}}"#.utf8)
    expect(try GOGSaveLocation.parse(off, clientID: "42") == nil, "disabled: no cloud saves")
    let bare = Data(#"{"content":{"Windows":{"cloudStorage":{"enabled":true,"locations":[]}}}}"#.utf8)
    expect(try GOGSaveLocation.parse(bare, clientID: "42")?.first?.name == "__default", "enabled without folders: Galaxy's own")
    expect((try? GOGSaveLocation.parse(Data("[]".utf8), clientID: "42")) == nil, "an unexpected reply throws")
    let drive = URL(fileURLWithPath: "/tmp/none/drive_c"), user = drive.appendingPathComponent("users/u")
    let paths = GOGSavePaths(drive: drive, userFolder: user, installFolder: drive.appendingPathComponent("GOG Games/G"))
    expect(paths.resolve("<?DOCUMENTS?>\\My Game\\Saves")?.path == "/tmp/none/drive_c/users/u/Documents/My Game/Saves", "Documents")
    expect(paths.resolve("<?APPLICATION_DATA_LOCAL_LOW?>/A/B")?.path == "/tmp/none/drive_c/users/u/AppData/LocalLow/A/B", "LocalLow")
    expect(paths.resolve("<?APPLICATION_DATA_ROAMING?>/A")?.path == "/tmp/none/drive_c/users/u/AppData/Roaming/A", "Roaming")
    expect(paths.resolve("<?INSTALL?>/saves")?.path == "/tmp/none/drive_c/GOG Games/G/saves", "install folder")
    for bad in ["<?DOCUMENTS?>", "<?INSTALL?>/a/..", "<?DOCUMENTS?>/../../../../../etc", "<?OTHER?>/x", "C:/x", "", "<?DOCUMENTS?>/C:/x"] {
        expect(paths.resolve(bad) == nil, "refused: \(bad)")
    }
    let raw = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7 >> 3) })
    expect(try GOGGzip.unpack(GOGGzip.pack(raw), limit: 1 << 20) == raw, "gzip round trip")
    expect(try GOGGzip.unpack(GOGGzip.pack(Data()), limit: 10) == Data(), "empty file")
    expect((try? GOGGzip.unpack(GOGGzip.pack(raw), limit: 1000)) == nil, "too large is refused")
    expect((try? GOGGzip.unpack(GOGGzip.pack(raw).dropLast(20), limit: 1 << 20)) == nil, "cut short is refused")
    for t in ["2026-12-01T10:00:00+00:00", "2026-12-01T10:00:00.123456+00:00", "2026-12-01T10:00:00Z", "2026-12-01T10:00:00", "2026-12-01T10:00:00.5"] {
        expect(GOGCloudFile.date(t).map { Int($0.timeIntervalSince1970) } == 1_796_119_200, "date \(t)")
    }
    expect(GOGCloudFile.text(Date(timeIntervalSince1970: 1_796_119_200)) == "2026-12-01T10:00:00+00:00", "date out")
    expect(GOGCloudHTTP.quoted("saves/a b/ü+.sav") == "saves/a%20b/%C3%BC%2B.sav", "names in an address")
    print("ok")
}
func run() async throws {
    let a = CommandLine.arguments
    if a[1] == "selftest" { try selftest(); return }
    // driver look|download|upload|denied PORT DEVICE BACKUP RECORD
    let folders = ["saves": URL(fileURLWithPath: a[3])], backup = URL(fileURLWithPath: a[4]), record = URL(fileURLWithPath: a[5])
    let cloud = GOGCloudHTTP(token: "TOKEN", userID: "USER", clientID: "42", host: "http://127.0.0.1:\(a[2])")
    let baseline = (try? Data(contentsOf: record)).flatMap { try? JSONDecoder().decode(EpicSaveBaseline.self, from: $0) }
    var view = try await GOGCloudSaves.look(folders: folders, baseline: baseline, transport: cloud)
    switch a[1] {
    case "look": print(GOGCloudSaves.decide(view)); if GOGCloudSaves.decide(view) != .inSync { return }
    case "download", "denied":
        let r = try await GOGCloudSaves.download(view, backup: backup, transport: cloud, validate: { if a[1] == "denied" { throw GOGCloudError.invalid("denied") } })
        view.device = try GOGCloudSaves.scan(folders); print(r.files, r.backedUp)
    case "upload":
        let r = try await GOGCloudSaves.upload(view, backup: backup, transport: cloud); view.cloud = r.cloud; print(r.files, r.backedUp)
    default: exit(2)
    }
    try JSONEncoder().encode(GOGCloudSaves.baseline(view)).write(to: record)
}
Task { do { try await run(); exit(0) } catch { print("ERROR: \(error)"); exit(1) } }
RunLoop.main.run()
'''


# Linux has no CryptoKit or Compression: SHA-1 and MD5 with the calls the production code makes. The rest is Epic's own format
# (its chunks and its encrypted manifests), which GOG saves never use.
SHIM = r'''
import Foundation
enum Insecure {
    static func blocks(_ data: Data, bigEndian: Bool) -> [[UInt32]] {
        var m = [UInt8](data); let bits = UInt64(m.count) * 8
        m.append(0x80); while m.count % 64 != 56 { m.append(0) }
        for i in 0..<8 { m.append(UInt8(truncatingIfNeeded: bits >> UInt64(bigEndian ? 56 - 8 * i : 8 * i))) }
        // plain typed loops: Swift 6.2 gives up on type-checking one nested expression here
        var out: [[UInt32]] = []
        for b in stride(from: 0, to: m.count, by: 64) {
            var words: [UInt32] = []
            for w in 0..<16 {
                var word: UInt32 = 0
                for i in 0..<4 {
                    let shift: UInt32 = UInt32(bigEndian ? 24 - 8 * i : 8 * i)
                    let byte: UInt32 = UInt32(m[b + w * 4 + i])
                    word |= byte << shift
                }
                words.append(word)
            }
            out.append(words)
        }
        return out
    }
    static func rol(_ x: UInt32, _ n: UInt32) -> UInt32 { x << n | x >> (32 - n) }
    struct SHA1 {
        var all = Data()
        mutating func update(data: Data) { all.append(data) }
        func finalize() -> [UInt8] { Self.hash(data: all) }
        static func hash(data: Data) -> [UInt8] {
            var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
            for block in blocks(data, bigEndian: true) {
                var w = block; for i in 16..<80 { w.append(rol(w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16], 1)) }
                var (a, b, c, d, e) = (h[0], h[1], h[2], h[3], h[4])
                for i in 0..<80 {
                    let f: UInt32, k: UInt32
                    if i < 20 { f = b & c | ~b & d; k = 0x5A827999 } else if i < 40 { f = b ^ c ^ d; k = 0x6ED9EBA1 }
                    else if i < 60 { f = b & c | b & d | c & d; k = 0x8F1BBCDC } else { f = b ^ c ^ d; k = 0xCA62C1D6 }
                    let t = rol(a, 5) &+ f &+ e &+ k &+ w[i]; (e, d, c, b, a) = (d, c, rol(b, 30), a, t)
                }
                h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d; h[4] &+= e
            }
            return h.flatMap { x in (0..<4).map { UInt8(truncatingIfNeeded: x >> UInt32(24 - 8 * $0)) } }
        }
    }
    enum MD5 {
        static let k: [UInt32] = (0..<64).map { UInt32(abs(sin(Double($0 + 1))) * 4294967296) }
        static let r: [UInt32] = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21]
        static func hash(data: Data) -> [UInt8] {
            var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476]
            for w in blocks(data, bigEndian: false) {
                var (a, b, c, d) = (h[0], h[1], h[2], h[3])
                for i in 0..<64 {
                    let f: UInt32, g: Int
                    switch i / 16 {
                    case 0: f = b & c | ~b & d; g = i
                    case 1: f = d & b | ~d & c; g = (5 * i + 1) % 16
                    case 2: f = b ^ c ^ d; g = (3 * i + 5) % 16
                    default: f = c ^ (b | ~d); g = 7 * i % 16
                    }
                    let t = b &+ rol(a &+ f &+ k[i] &+ w[g], r[i / 16 * 4 + i % 4]); (a, d, c, b) = (d, c, b, t)
                }
                h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
            }
            return h.flatMap { x in (0..<4).map { UInt8(truncatingIfNeeded: x >> UInt32(8 * $0)) } }
        }
    }
}
struct SymmetricKey { init(data: Data) {} }
enum AES { enum GCM {
    struct Nonce { init(data: Data) throws {} }
    struct SealedBox { init(nonce: Nonce, ciphertext: Data, tag: Data) throws {} }
    static func open(_ box: SealedBox, using key: SymmetricKey) throws -> Data { throw CocoaError(.featureUnsupported) }
} }
func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }
let COMPRESSION_ZLIB = 0
func compression_decode_buffer(_ d: UnsafeMutablePointer<UInt8>, _ n: Int, _ s: UnsafePointer<UInt8>, _ m: Int, _ x: Int?, _ a: Int) -> Int { 0 }
'''


def build(work):
    src = work / "src"; src.mkdir()
    net = "import Foundation\n#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n"
    for name in ("SwiftEpic/EpicFormats.swift", "SwiftEpic/EpicCloudSaves.swift", "SwiftGOG/GOGCloudSaves.swift"):
        text = (ROOT / "app/Madeira" / name).read_text(encoding="utf-8")
        if sys.platform != "darwin": text = text.replace("import CryptoKit\n", "").replace("import Compression\n", "")
        (src / Path(name).name).write_text(text if "FoundationNetworking" in text else text.replace("import Foundation\n", net, 1), encoding="utf-8")
    (src / "main.swift").write_text(DRIVER, encoding="utf-8")
    args = [shutil.which("swiftc") or str(Path.home() / "tools/swift/usr/bin/swiftc"), "-O", "-swift-version", "5", "-o", str(work / "driver")]
    if sys.platform != "darwin":
        (src / "Shim.swift").write_text(SHIM)
        mod = work / "zlibmod"; mod.mkdir()
        (mod / "module.modulemap").write_text('module zlib [system] {\n header "/usr/include/zlib.h"\n link "z"\n export *\n}\n')
        args += ["-I", str(mod)]
    r = subprocess.run(args + [str(p) for p in sorted(src.glob("*.swift"))], capture_output=True, text=True)
    if r.returncode: print(r.stdout[-3000:], r.stderr[-6000:]); sys.exit("FAIL: the Swift sources did not compile")


def main():
    work = Path(tempfile.mkdtemp(prefix="gog-cloud-check-"))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Cloud)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        build(work)
        dev, back, record = work / "device", work / "backup", work / "record.json"

        def run(what, device=dev):
            r = subprocess.run([str(work / "driver"), what, str(server.server_port), str(device), str(back), str(record)], capture_output=True, text=True, timeout=60)
            return r.returncode, r.stdout.strip()

        r = subprocess.run([str(work / "driver"), "selftest"], capture_output=True, text=True); print(r.stdout.strip())
        check(r.returncode == 0, "locations, folders, gzip and dates")
        check(run("look") == (0, "empty"), "nothing on either side (GOG answers 404)")
        dev.mkdir(); (dev / "sub dir").mkdir()
        files = {"slot1.sav": os.urandom(5000), "empty.bin": b"", "sub dir/ünï.dat": b"abc" * 50000, "packed.gz": gzip.compress(b"a save that is a gzip file")}
        for n, d in files.items(): (dev / n).write_bytes(d)
        check(run("look") == (0, "upload"), "saves only here: upload")
        check(run("upload") == (0, "4 0"), "uploaded")
        check(all(gzip.decompress(Cloud.objects["saves/" + n][0]) == d for n, d in files.items()), "the cloud holds every file, byte for byte")
        check(run("look") == (0, "inSync"), "in sync afterwards")
        record.unlink()
        check(run("look") == (0, "inSync"), "in sync without a record: packing a file gives the listed hash")
        # Another client packs the same save differently: only the record can tell.
        for encoded in (True, False):
            Cloud.encoded = encoded
            newer = b"newer save %d" % encoded; put("saves/slot1.sav", newer); put("saves/packed.gz", files["packed.gz"], level=1)
            old = (dev / "slot1.sav").read_bytes()
            check(run("look") == (0, "download"), f"only the cloud changed: download (Content-Encoding {encoded})")
            code, out = run("download")
            check(code == 0 and (dev / "slot1.sav").read_bytes() == newer and (dev / "packed.gz").read_bytes() == files["packed.gz"], "downloaded, gzip save kept as it is")
            check((back / "saves/slot1.sav").read_bytes() == old, "the replaced save was backed up")
            check(int((dev / "slot1.sav").stat().st_mtime) == 1796200200, "it has the save's own date")
            check(run("look") == (0, "inSync"), "in sync by the record")
        (dev / "slot1.sav").write_bytes(b"played on")
        Cloud.log.clear(); shutil.rmtree(back)
        check(run("look") == (0, "upload"), "only the device changed: upload")
        Cloud.fail_put = True
        code, out = run("upload"); Cloud.fail_put = False
        check(code == 1 and gzip.decompress(Cloud.objects["saves/slot1.sav"][0]) == newer, "an upload the service refuses is an error")
        check(run("upload") == (0, "1 1") and Cloud.log == ["saves/slot1.sav"], "only the changed file is sent")
        check((back / "saves/slot1.sav").read_bytes() == newer, "the cloud's copy was kept here first")
        put("saves/slot1.sav", b"from elsewhere"); (dev / "slot1.sav").write_bytes(b"and here")
        check(run("look") == (0, "conflict"), "both changed: ask")
        check(run("denied")[0] == 1 and (dev / "slot1.sav").read_bytes() == b"and here", "a session that started meanwhile: nothing is written")
        put("other/x.sav", b"x"); Cloud.objects["saves/gone.sav"] = (b"", "aadd86936a80ee8a369579c3926f1b3c", "")
        run("download")
        check(not (dev / "gone.sav").exists() and not list(work.rglob("x.sav")), "deleted files and other folders are left alone")
        before = (dev / "slot1.sav").read_bytes(); put("saves/a.sav", b"first"); put("saves/../../out.sav", b"bad")
        check(run("download")[0] == 1 and not (dev / "a.sav").exists() and not (work / "out.sav").exists() and not (work.parent / "out.sav").exists(), "a name that leaves the folder stops the download before anything is written")
        del Cloud.objects["saves/../../out.sav"]
        put("saves/a.sav", b"first"); body, _, when = Cloud.objects["saves/a.sav"]; cut = body[:-6]
        Cloud.encoded = False; Cloud.objects["saves/a.sav"] = (cut, hashlib.md5(cut).hexdigest(), when)
        check(run("download")[0] == 1 and not (dev / "a.sav").exists(), "a damaged cloud save stops the download")
        for p in dev.rglob("*"):
            if p.is_file(): p.unlink()
        check(run("look") == (0, "conflict"), "every save gone here: ask, never empty the cloud")
        print("PASS" if not failures else f"{failures} FAILED")
        sys.exit(1 if failures else 0)
    finally:
        server.shutdown(); shutil.rmtree(work, ignore_errors=True)


main()
