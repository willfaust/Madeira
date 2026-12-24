#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""xbox-install-safe: an Xbox download or start ends when the disk is full, goes on with the files that are there,
can be cancelled at any time, and finds the game's program.
Part 1 cuts install, launch and relock out of the real lib.rs and runs them with a small stand-in for the package
(needs cargo with the crates of build/xodus-ios already fetched; says SKIP without them).
Part 2 cuts cancel and the end of a download out of the real XboxLibrary.swift (SKIP without swiftc)."""
import json, os, pathlib, re, resource, shutil, signal, subprocess, sys, tempfile, time
root = pathlib.Path(__file__).resolve().parents[2]
bad = 0
def check(what, ok):
    global bad
    print(("PASS: " if ok else "FAIL: ") + what); bad += not ok

RUST = r"""
#![allow(dead_code, unused_imports, unused_variables)]
use std::collections::HashMap; use std::ffi::{CStr, CString, c_char, c_void}; use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock}; use std::sync::atomic::Ordering;
use futures_util::{StreamExt, TryStreamExt, stream}; use serde::{Deserialize, Serialize};
use tokio::fs::OpenOptions; use tokio::io::{AsyncReadExt, AsyncWriteExt}; use tokio::runtime::Runtime;
pub type MadeiraXodusProgressCallback = extern "C" fn(*mut c_void, u64, u64, *const c_char);
struct XodusState { rt: Runtime, client: (), tokens: () }
static STATE: OnceLock<XodusState> = OnceLock::new();
fn state() -> Result<&'static XodusState, String> { Ok(STATE.get_or_init(|| XodusState { rt: Runtime::new().unwrap(), client: (), tokens: () })) }
// Some versions renew the device's sign-in first; that is not what is looked at here.
fn ensure_device(_: &XodusState) -> Result<(), String> { Ok(()) }
fn package() -> Vec<(String, Vec<u8>, bool)> {
    let xml = std::env::var("CONFIG").unwrap_or_default();
    let config = if std::env::var("UTF16").is_ok() { [0xFF, 0xFE].into_iter().chain(xml.encode_utf16().flat_map(|u| u.to_le_bytes())).collect() } else { xml.into_bytes() };
    let mut exe = b"MZ".to_vec(); exe.resize(3_000_001, 7);
    let mut p = vec![("Bin\\Game.exe".to_string(), exe, true), ("data.bin".into(), vec![5; 9_000_000], false),
        ("gamelaunchhelper.exe".into(), [b"MZ".to_vec(), vec![1; 100]].concat(), false)];
    if !config.is_empty() { p.push(("MicrosoftGame.Config".into(), config, false)); }
    p
}
struct SegmentFile { offset: u64, length: u64, data_hashs: Vec<()>, keep_encrypted: bool }
fn segments() -> HashMap<String, SegmentFile> { package().into_iter().enumerate().map(|(i, (n, d, k))|
    (n, SegmentFile { offset: i as u64, length: d.len() as u64, data_hashs: vec![], keep_encrypted: k })).collect() }
mod streaming {
    pub struct HttpRead; impl HttpRead { pub async fn open(_: (), _: &str, _: Option<fn(u64, u64)>) -> Result<Self, String> { Ok(HttpRead) } pub fn len(&self) -> u64 { 77 } }
    pub struct PrefixCacheFile; impl PrefixCacheFile { pub async fn new(_: HttpRead, _: u64, p: std::path::PathBuf) -> Result<Self, String> { std::fs::write(p, b"header").map_err(|e| e.to_string())?; Ok(Self) } }
}
struct XvdFile;
// Like Xodus: a write that fails is tried again 30 seconds later, without end.
async fn put<W: tokio::io::AsyncWrite + Unpin>(out: &mut W, page: &[u8]) { while out.write_all(page).await.is_err() { tokio::time::sleep(std::time::Duration::from_secs(30)).await; } }
impl XvdFile {
    async fn parse<F>(_: &mut F) -> Result<Self, String> { Ok(XvdFile) }
    fn content_id(&self) -> String { "content".into() }
    async fn parse_user_package_files<F>(&self, _: &mut F) -> Result<HashMap<String, SegmentFile>, String> { Ok(HashMap::new()) }
    async fn parse_segment_metadata<F>(&self, _: &mut F, _: &SegmentFile) -> Result<HashMap<String, SegmentFile>, String> { Ok(HashMap::new()) }
    async fn parse_ntfs_segment_metadata<F>(&self, _: &mut F, _: bool) -> Result<HashMap<String, SegmentFile>, String> { Ok(segments()) }
    async fn download_file_http<W: tokio::io::AsyncWrite + Unpin>(&self, _: &(), _: &str, out: &mut W, s: &SegmentFile, _: [u8; 32], mut p: impl FnMut(u64, u64)) -> Result<(), String> {
        let (name, mut data, keep) = package().swap_remove(s.offset as usize);
        eprintln!("GET {name}");
        if keep { data.resize(data.len().next_multiple_of(4096), 0); data.iter_mut().for_each(|b| *b ^= 0x5a); }
        for (i, page) in data.chunks(4096).enumerate() { put(out, page).await; p((i as u64 + 1) * 4096, s.length); }
        Ok(())
    }
    async fn mount_mem_fd<W: tokio::io::AsyncWrite + Unpin>(&self, i: &mut tokio::fs::File, out: &mut W, s: &SegmentFile, _: [u8; 32], _: impl FnMut(u64, u64)) -> Result<(), String> {
        let mut left = s.length as usize; let mut page = vec![0u8; 4096];
        while left > 0 { i.read_exact(&mut page).await.map_err(|e| e.to_string())?; page.iter_mut().for_each(|b| *b ^= 0x5a); let n = left.min(4096); put(out, &page[..n]).await; left -= n; }
        Ok(())
    }
}
struct PackageFile { file_name: String, cdn_root_paths: Vec<String>, relative_url: String }
struct Package { package_files: Vec<PackageFile> }
async fn resolve_content_id(_: &(), _: &str, _: &str) -> Result<String, String> {
    if std::env::var("SLOW").is_ok() { tokio::time::sleep(std::time::Duration::from_secs(8)).await; } Ok("content".into()) }
async fn fetch_package_details(_: &(), _: &(), _: &str) -> Result<Package, String> { Ok(Package { package_files: vec![PackageFile { file_name: "g.msixvc".into(), cdn_root_paths: vec!["http://x".into()], relative_url: "/g".into() }] }) }
struct Key; impl Key { fn unpack(&self, _: &()) -> Result<&'static [u8; 32], String> { Ok(&[0; 32]) } }
struct Licence { content_keys: HashMap<String, Key> }
async fn fetch_splicense(_: &(), _: &(), _: &str, _: &str) -> Result<((), Licence), String> { Ok(((), Licence { content_keys: HashMap::from([("k".into(), Key)]) })) }
"""
MAIN = r"""
fn main() {
    let a: Vec<String> = std::env::args().collect(); let c = |s: &str| CString::new(s).unwrap();
    let (dir, m) = (c(&a[2]), c("US")); let mut err: *mut c_char = std::ptr::null_mut(); let mut out: *mut c_char = std::ptr::null_mut();
    static mut FLAG: i32 = 0;
    if let Ok(ms) = std::env::var("CANCEL_AFTER") { let ms = ms.parse().unwrap(); std::thread::spawn(move || { std::thread::sleep(std::time::Duration::from_millis(ms)); unsafe { std::ptr::write_volatile(&raw mut FLAG, 1) } }); }
    let rc = match a[1].as_str() {
        "install" => madeira_xodus_install_game(c("p").as_ptr(), dir.as_ptr(), m.as_ptr(), None, std::ptr::null_mut(), &raw const FLAG, &mut out, &mut err),
        "launch" => madeira_xodus_prepare_launch(dir.as_ptr(), m.as_ptr(), &mut err),
        _ => madeira_xodus_finish_launch(dir.as_ptr(), &mut err) };
    let s = |p: *mut c_char| if p.is_null() { String::new() } else { unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned() };
    println!("{}", serde_json::json!({ "rc": rc, "out": s(out), "err": s(err) }));
    std::process::exit(0);
}
"""
lib = (root / "build/xodus-ios/src/lib.rs").read_text()
def rust_fn(head):
    a = lib.index("\n" + head) + 1; return lib[a:lib.index("\n}\n", a) + 3]
a = lib.index("#[derive(Serialize)]\n#[serde(rename_all = \"camelCase\")]\nstruct InstallManifestJson")
region = lib[a:lib.index("\nfn encode_ipc_message(")]
toml = (root / "build/xodus-ios/Cargo.toml").read_text()
deps = "".join(re.search(r"^%s\s*=.*$" % n, toml, re.M).group(0) + "\n" for n in ("tokio", "serde", "serde_json", "futures-util"))
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d); c = p / "xinstall"; (c / "src").mkdir(parents=True)
    (c / "Cargo.toml").write_text('[package]\nname = "xinstall"\nversion = "0.0.0"\nedition = "2024"\n[dependencies]\n' + deps)
    shutil.copy(root / "build/xodus-ios/Cargo.lock", c / "Cargo.lock")
    (c / "src/main.rs").write_text(RUST + "".join(rust_fn(h) for h in ("fn guarded<T>(", "fn cstr_opt(", "fn set_err(", "fn to_c_string(")) + region + MAIN)
    target = os.environ.get("MADEIRA_TEST_CARGO_TARGET", str(c / "target")); cargo = shutil.which("cargo")
    r = subprocess.run([cargo, "+1.98.0", "build", "--offline"], cwd=c, capture_output=True, text=True,
                       env=dict(os.environ, CARGO_TARGET_DIR=target, CARGO_BUILD_JOBS="2")) if cargo else None
    if not r or r.returncode:
        why = r.stderr.strip() if r else "no cargo"
        if "error[E" in why: check("the code from lib.rs builds\n" + why[-4000:], False)
        else: print("SKIP: part 1, the crates are not here: " + why[-300:])
    else:
        XML = '<?xml version="1.0"?><Game configVersion="1"><ExecutableList><Executable Name="bin\\game.exe" Id="Game"/></ExecutableList></Game>'
        def run(what, folder, wait=30, limit=0, **env):
            def small():
                signal.signal(signal.SIGXFSZ, signal.SIG_IGN); resource.setrlimit(resource.RLIMIT_FSIZE, (limit, resource.RLIM_INFINITY))
            e = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}; e.update(CONFIG=XML); e.update(env)
            t = time.time()
            try: r = subprocess.run([target + "/debug/xinstall", what, str(folder)], capture_output=True, text=True, env=e, timeout=wait, preexec_fn=small if limit else None)
            except subprocess.TimeoutExpired: return {"rc": "never ends", "out": "", "err": "", "got": [], "t": wait}
            o = json.loads(r.stdout or '{"rc": "crashed", "out": "", "err": ""}'); o["got"] = re.findall("^GET (.*)$", r.stderr, re.M); o["t"] = time.time() - t; return o
        prog = lambda o: json.loads(o["out"])["launchExe"] if o["out"] else o["err"]
        g = p / "g1"; o = run("install", g)
        check("the program comes from MicrosoftGame.Config, spelled as on disk (%s)" % prog(o), prog(o) == "Bin/Game.exe")
        o = run("install", p / "g2", UTF16="1"); check("also from a UTF-16 config (%s)" % prog(o), prog(o) == "Bin/Game.exe")

        # Everything is there, only the marker says that the download was stopped.
        def stopped(f): (f / ".xodus-partial").write_text("/g 77"); os.utime(f / ".xodus-partial", (1, 1))
        stopped(g); o = run("install", g); check("a stopped download fetches nothing twice (again: %s)" % o["got"], o["got"] == [])
        (g / "data.bin").write_bytes(b"short"); stopped(g); o = run("install", g); check("a file of the wrong size is fetched again", "data.bin" in o["got"] and len(o["got"]) == 1 + ("Bin\\Game.exe" in o["got"]))

        f = p / "g3"; f.mkdir(); os.symlink("/dev/full", f / "data.bin.xodus-part")
        o = run("install", f, 8); check("a disk that fills up ends the download with a message (%s %s)" % (o["rc"], o["err"]), o["rc"] == -1 and "free space" in o["err"])
        o = run("install", f, 5, MADEIRA_XBOX_DOWNLOAD_SAFE="0"); check("0: as before, it waits without end", o["rc"] == "never ends")

        f = p / "g4"; (f / ".xodus-keep-encrypted.json").mkdir(parents=True)
        o = run("install", f); left = (f / ".xodus-partial").exists(); shutil.rmtree(f / ".xodus-keep-encrypted.json")
        stopped(f) if left else None; o2 = run("install", f)
        check("a failure in the last step does not start the download from zero (again: %s)" % o2["got"], o["rc"] == -1 and o2["rc"] == 0 and o2["got"] == [])

        o = run("install", p / "g5", SLOW="1", CANCEL_AFTER="300"); check("Cancel works while the download is prepared (%.1f s)" % o["t"], o["rc"] == -1 and o["t"] < 3)

        plain = g / "Bin/Game.exe"
        o = run("launch", g, 8, limit=1_000_000); check("Play with a full disk ends with a message (%s %s)" % (o["rc"], o["err"]), o["rc"] == -1 and o["err"] != "")
        check("and leaves nothing unlocked", not plain.exists() and pathlib.Path(str(plain) + ".xodusenc").exists())
        o = run("launch", g); ok = o["rc"] == 0 and plain.exists() and plain.stat().st_size == 3_000_001 and plain.read_bytes()[:2] == b"MZ"
        o = run("finish", g); check("a normal start unlocks the program, and its end locks it again", ok and o["rc"] == 1 and not plain.exists())

    # Part 2
    swiftc = shutil.which("swiftc") or os.path.expanduser("~/.local/share/swiftly/bin/swiftc")
    if not os.path.exists(swiftc): print("SKIP: part 2, no swiftc"); print("FAIL" if bad else "PASS"); sys.exit(bool(bad))
    x = (root / "app/Madeira/XboxLibrary.swift").read_text()
    def swift_fn(head): i = x.index(head); return x[i:x.index("\n    }\n", i) + 7]
    i = x.index("            cancelFlag.deallocate()"); end = x[i:x.index("            self.pumpQueue()\n        }", i)]
    code = """import Foundation
enum SteamSignIn { static func flag(_ n: String, default d: Bool) -> Bool { CommandLine.arguments[1] == "1" } }
struct G { var title = "Game" }
struct XboxManifestPayload { var title = "", launchExe = "g.exe", installBytes = 1 }
struct XboxInstalledGame { var productId, title, folder, launchExe: String; var installBytes: Int64 }
enum XboxProgramPick { static func program(in f: URL, picked: String) -> String { picked } }
enum SteamDownloadBackground { enum Outcome { case completed, failed(String), paused } }
struct Background { func downloadEnded(appID: Int, name: String, outcome: SteamDownloadBackground.Outcome, queueEmpty: Bool) {} }
@MainActor final class LibraryModel { static let shared = LibraryModel(); var saved = 0; func xboxEntry(_ r: XboxInstalledGame) -> Int { 1 }; func save(_ e: Int) { saved += 1 } }
@MainActor final class XboxLibrary {
    struct Download { enum State: Equatable { case queued, active, paused, failed(String) }; var state: State }
    static var downloadSafe: Bool { SteamSignIn.flag("", default: true) }
    static let drive = URL(fileURLWithPath: CommandLine.arguments[2]); static let installRoot = "XboxGames"
    static func safeName(_ s: String) -> String { s }
    var downloads: [String: Download] = ["p": Download(state: .active)], queue: [String] = [], installed: [String: XboxInstalledGame] = [:]
    var active: (id: String, task: Task<Void, Never>, cancelFlag: UnsafeMutablePointer<Int32>)?
    let background = Background()
    func game(_ id: String) -> G? { G() }
    func saveInstalled() {}
""" + swift_fn("    func pause(_ productId: String) {") + swift_fn("    func cancel(_ productId: String) {") + """
    /// The download as Rust does it: it writes on until it sees the flag; "late": it is just done.
    func start(late: Bool) {
        let nextId = "p", game = G(), folderRel = "XboxGames/Game", destURL = Self.drive.appendingPathComponent(folderRel)
        let cancelFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1); cancelFlag.initialize(to: 0)
        try? FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
        let task = Task {
            let result: Result<XboxManifestPayload, Error> = await Task.detached {
                try? await Task.sleep(nanoseconds: 300_000_000)
                try? FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
                try? Data([1]).write(to: destURL.appendingPathComponent(".xodus-streaming-tmp.msixvc"))
                return late ? .success(XboxManifestPayload()) : .failure(CocoaError(.userCancelled))
            }.value
""" + end + """        }
        active = (nextId, task, cancelFlag)
    }
}
@main struct T { @MainActor static func main() async {
    var out: [String] = []; let dir = XboxLibrary.drive.appendingPathComponent("XboxGames/Game").path
    for late in [false, true] {
        let l = XboxLibrary(); l.start(late: late); l.cancel("p")
        try? await Task.sleep(nanoseconds: 900_000_000)
        out.append(FileManager.default.fileExists(atPath: dir) ? "files" : "clean"); out.append("\\(l.installed.count)")
        try? FileManager.default.removeItem(atPath: dir)
    }
    let l = XboxLibrary(); l.start(late: false); l.cancel("p"); l.downloads["p"] = .init(state: .queued)
    try? await Task.sleep(nanoseconds: 900_000_000); out.append(FileManager.default.fileExists(atPath: dir) ? "files" : "clean")
    print(out.joined(separator: " "))
} }
"""
    (p / "t.swift").write_text(code)
    r = subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library", "-o", str(p / "t"), str(p / "t.swift")], capture_output=True, text=True)
    if r.returncode: check("the code from XboxLibrary.swift builds\n" + r.stderr[:3000], False)
    else:
        o = subprocess.run([str(p / "t"), "1", str(p / "drive")], capture_output=True, text=True).stdout.split() + ["?"] * 5
        check("Cancel removes the folder after the download has stopped (%s)" % o[0], o[0] == "clean")
        check("a download that ends just after Cancel does not add the game (%s, %s installed)" % (o[2], o[3]), o[2:4] == ["clean", "0"])
        check("a download started again right after Cancel keeps its files", o[4] == "files")
print("FAIL" if bad else "PASS"); sys.exit(1 if bad else 0)
