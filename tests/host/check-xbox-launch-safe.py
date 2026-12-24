#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""xbox-launch-safe: a game unlocked for a start that never came is locked again, a start that waited for JIT finds its
program, and this device's Xbox sign-in is renewed before it runs out.
Part 1 cuts the unlock and lock code out of the real XboxLibrary.swift, and what ContentView hands on after JIT, and
runs them on files (SKIP without swiftc). Part 2 cuts ensure_device and the sign-in out of the real lib.rs and runs
them with a small stand-in for Xodus (SKIP without cargo and the crates of build/xodus-ios).
Only read, not run: that launch and install call ensure_device."""
import json, os, pathlib, re, shutil, subprocess, sys, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
bad = 0
def check(what, ok):
    global bad
    print(("PASS: " if ok else "FAIL: ") + what); bad += not ok
def cut(text, head, end):
    a = text.index(head); return text[a:text.index(end, a) + len(end)]

swiftc = shutil.which("swiftc") or os.path.expanduser("~/.local/share/swiftly/bin/swiftc")
x = (root / "app/Madeira/XboxLibrary.swift").read_text(); view = (root / "app/Madeira/ContentView.swift").read_text()
ready = re.search(r"guard jitReadyForLaunch\(inLibrary: true, entry: entry\.id, then: \{.*?startLibraryEntry\((?:asStored\(entry\)|entry), epicReady: true, eaReady: true, xboxReady: ([^\n]*)\)\n", view, re.S).group(1)
a = x.index("    private var unlocked"); state = x[a:x.index("    nonisolated static var sessionRunning", a)]
flag = re.search(r"    static var launchSafe: Bool \{.*\n", x)
code = """import Foundation
enum SteamSignIn { static func flag(_ n: String, default d: Bool) -> Bool { CommandLine.arguments[1] == "1" } }
@MainActor final class LibraryModel { static let shared = LibraryModel(); var current: Int? }
struct LibraryEntry { var xboxProductID: String? }
struct Record { var folder: String }
nonisolated(unsafe) var slow = false
// Rust's two functions, on files: "game.exe" is there only while the game is unlocked.
func madeira_xodus_prepare_launch(_ dir: String, _ m: String, _ e: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32 {
    if slow { usleep(400_000) }
    FileManager.default.createFile(atPath: dir + "/game.exe", contents: Data([1])); if slow { usleep(400_000) }; return 0 }
func madeira_xodus_finish_launch(_ dir: String, _ e: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32 {
    (try? FileManager.default.removeItem(atPath: dir + "/game.exe")) == nil ? 0 : 1 }
func madeira_xodus_string_free(_ p: UnsafeMutablePointer<CChar>) {}
@MainActor final class XboxLibrary {
    static let shared = XboxLibrary()
    nonisolated(unsafe) static var sessionRunning = false
    static let downloadSafe = true
    static let drive = URL(fileURLWithPath: CommandLine.arguments[2])
    let installed = ["a": Record(folder: "A"), "b": Record(folder: "B")]
    func ensureInitializedAsync() async {}
""" + (flag.group(0) if flag else "") + state + cut(x, "    private func installFolder(", "\n    }\n") + cut(x, "    func unlockForLaunch(", "\n    }\n") \
    + (cut(x, "    func isUnlocked(", "\n    }\n") if "func isUnlocked(" in x else "") + cut(x, "    private func checkUnlockedSession(", "\n    }\n") \
    + cut(x, "    nonisolated static func relock(", "\n    }\n") + """
    /// The timer's next tick, 3 minutes later.
    func later() async { unlockedSince = Date().addingTimeInterval(-180); if let t = unlockTimer, t.isValid { t.fire() }; try? await Task.sleep(nanoseconds: 200_000_000) }
    func reset() { unlockTimer?.invalidate(); unlockTimer = nil }
}
@main struct T { @MainActor static func main() async throws {
    let x = XboxLibrary.shared, a = LibraryEntry(xboxProductID: "a"), b = LibraryEntry(xboxProductID: "b")
    func open(_ f: String) -> Bool { FileManager.default.fileExists(atPath: XboxLibrary.drive.path + "/\\(f)/game.exe") }
    func readyAfterJIT(_ entry: LibraryEntry) -> Bool { """ + ready + """ }
    var out: [Bool] = []
    // 1. A's start stops after the unlock (no JIT, say); then B is played and ended.
    try await x.unlockForLaunch(a); try await x.unlockForLaunch(b)
    out.append(open("B")); LibraryModel.shared.current = 1; await x.later(); out.append(open("B")); LibraryModel.shared.current = nil; await x.later()
    out.append(!open("A") && !open("B"))
    // 2. Play, nothing starts, Play again while the first one's time is up.
    try await x.unlockForLaunch(a); slow = true
    let again = Task { try await x.unlockForLaunch(a) }
    try? await Task.sleep(nanoseconds: 600_000_000); await x.later(); try await again.value; slow = false
    out.append(open("A"))
    // 3. JIT takes three minutes.
    await x.later(); let go = readyAfterJIT(a); if !go { try await x.unlockForLaunch(a) }
    out.append(open("A")); out.append(readyAfterJIT(a) && readyAfterJIT(LibraryEntry()))
    print(out.map { $0 ? "1" : "0" }.joined())
    exit(0)
} }
"""
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d)
    if not os.path.exists(swiftc): print("SKIP: part 1, no swiftc")
    else:
        (p / "t.swift").write_text(code)
        r = subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library", "-o", str(p / "t"), str(p / "t.swift")], capture_output=True, text=True)
        if r.returncode: check("the Swift code builds\n" + r.stderr[:3000], False)
        else:
            def run(on):
                f = p / ("drive" + on); (f / "A").mkdir(parents=True); (f / "B").mkdir()
                r = subprocess.run([str(p / "t"), on, str(f)], capture_output=True, text=True); return (r.stdout.strip() or "crash " + r.stderr[-300:]).ljust(6, "?")
            o = run("1")
            check("the game that is played is unlocked, also while it runs", o[:2] == "11")
            check("after it, the game whose start never came is locked too", o[2] == "1")
            check("an old start's timer does not lock the game during a new start", o[3] == "1")
            check("a start that waited three minutes for JIT finds its program", o[4] == "1")
            check("an unlocked game, and one that is not from Xbox, start without another unlock", o[5] == "1")
            if flag: check("0: as before", run("0")[2:5] == "000")

    lib = (root / "build/xodus-ios/src/lib.rs").read_text()
    def fn(head): return cut(lib, "\n" + head, "\n}\n")
    for f in ("madeira_xodus_prepare_launch", "madeira_xodus_install_game"):
        check("%s looks at the device's sign-in first (read, not run)" % f, "ensure_device(st)" in fn('pub extern "C" fn %s(' % f))
    c = p / "xsignin"; (c / "src").mkdir(parents=True)
    toml = (root / "build/xodus-ios/Cargo.toml").read_text()
    (c / "Cargo.toml").write_text('[package]\nname = "xsignin"\nversion = "0.0.0"\nedition = "2024"\n[dependencies]\n' + "".join(
        re.search(r"^%s\s*=.*$" % n, toml, re.M).group(0) + "\n" for n in ("tokio", "serde", "serde_json", "futures-util", "chrono")))
    shutil.copy(root / "build/xodus-ios/Cargo.lock", c / "Cargo.lock")
    (c / "src/main.rs").write_text(r"""
#![allow(dead_code, unused_imports, unused_variables)]
use std::{collections::HashMap, ffi::{CStr, CString, c_char}, sync::{Arc, Mutex, OnceLock}}; use tokio::runtime::Runtime;
use xodus::{models::{live::*, secrets::*, soap}, tokens::TokenManager};
static CALLS: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
mod xodus {
    pub mod models {
        pub mod soap { #[derive(Clone)] pub struct Timestamp { pub id: Option<String>, pub created: String, pub expires: String }
            pub struct Ref { pub address: String } pub struct Applies { pub endpoint_reference: Ref }
            pub struct RequestSecurityTokenResponse { pub token_type: String, pub applies_to: Applies }
            pub struct Collection { pub security_tokens: Vec<RequestSecurityTokenResponse> }
            pub enum BodyContent { RequestSecurityTokenResponseCollection(Collection), RequestSecurityTokenResponse(Box<RequestSecurityTokenResponse>), Other }
            pub struct PolicyReference; impl PolicyReference { pub fn token_broker() -> Self { Self } } }
        pub mod live { #[derive(serde::Deserialize)] pub struct DAProperty { pub username: String, pub puid: String, pub sts_inline_flow_token: String, pub da_token: String, pub da_start_time: String, pub da_expires: String }
            pub struct Pp { pub inline_auth_url: Option<String> } pub enum ExchangeUserTokenOutcome { Fault(Option<Pp>), Issued(super::soap::BodyContent) } }
        pub mod secrets { use super::soap::*; #[derive(Clone)] pub struct Device; pub struct User { pub puid: String, pub username: String }
            #[derive(Clone)] pub struct LegacyToken { pub key_name: Option<String>, pub token: String, pub binary_secret: Option<String>, pub tpm_key: Option<String>, pub lifetime: Timestamp }
            #[derive(Clone)] pub enum Token { Legacy(LegacyToken), Compact(String), DelegatedCompact(String) }
            // Xodus: unreachable!() for a kind it does not know.
            impl From<RequestSecurityTokenResponse> for Token { fn from(v: RequestSecurityTokenResponse) -> Self { match v.token_type.as_str() { "urn:passport:compact" => Token::Compact("c".into()), _ => unreachable!() } } } }
    }
    pub mod tokens { use super::models::{secrets::*, soap::Timestamp}; use std::sync::{Arc, Mutex};
        pub const PASSPORT_STS: &str = "http://Passport.NET/STS";
        #[derive(Clone, Default)] pub struct TokenManager { pub sts: Arc<Mutex<Option<Token>>>, pub device: Arc<Mutex<Option<Device>>> }
        impl TokenManager { pub fn with_memory() -> Self { Self::default() }
            pub fn get_device_sts_token(&self) -> Result<Token, String> { self.sts.lock().unwrap().clone().ok_or("none".into()) }
            pub fn get_user_sts_token(&self) -> Result<Token, String> { Err("none".into()) }
            pub fn get_device_license(&self) -> Result<Device, String> { self.device.lock().unwrap().clone().ok_or("none".into()) }
            pub fn save_device_license(&self, d: &Device) -> Result<(), String> { *self.device.lock().unwrap() = Some(d.clone()); Ok(()) }
            pub fn save_device_token(&self, a: String, t: Token) -> Result<(), String> { assert_eq!(a, PASSPORT_STS); *self.sts.lock().unwrap() = Some(t); Ok(()) }
            pub fn save_user_token(&self, _: String, _: Token) -> Result<(), String> { Ok(()) } pub fn save_user(&self, _: &User) -> Result<(), String> { Ok(()) } }
        // Xodus: only when there is none; it panics without a connection.
        pub mod device { use super::*; pub async fn ensure_device_credentials(_: &(), t: &TokenManager) { if t.get_device_sts_token().is_ok() { return }
            crate::CALLS.fetch_add(1, std::sync::atomic::Ordering::SeqCst); if std::env::var("OFFLINE").is_ok() { panic!("Failed to auth device") }
            let _ = t.save_device_token(PASSPORT_STS.into(), crate::token("new", 14 * 24)); } } }
    pub mod api { pub mod live { use super::super::models::{live::*, soap::*, secrets::*};
        pub async fn exchange_user_token(_: &(), _: LegacyToken, _: String, _: LegacyToken, _: Option<String>, _: Option<String>, _: &str, _: &[(String, Option<PolicyReference>)]) -> Result<ExchangeUserTokenOutcome, String> {
            Ok(ExchangeUserTokenOutcome::Issued(BodyContent::RequestSecurityTokenResponseCollection(Collection { security_tokens: vec![RequestSecurityTokenResponse { token_type: std::env::var("KIND").unwrap(), applies_to: Applies { endpoint_reference: Ref { address: "a".into() } } }] }))) } } }
}
fn token(name: &str, hours: i64) -> Token { Token::Legacy(LegacyToken { key_name: None, token: name.into(), binary_secret: None, tpm_key: None,
    lifetime: soap::Timestamp { id: None, created: String::new(), expires: (chrono::Utc::now() + chrono::Duration::hours(hours)).to_rfc3339_opts(chrono::SecondsFormat::Secs, true) } }) }
struct Backend; impl Backend { fn set(&self, _: &str, _: &[u8]) -> Result<(), String> { Ok(()) } }
struct XodusState { rt: Runtime, client: (), tokens: TokenManager, backend: Backend }
static STATE: OnceLock<XodusState> = OnceLock::new();
fn state() -> Result<&'static XodusState, String> { Ok(STATE.get_or_init(|| XodusState { rt: Runtime::new().unwrap(), client: (), tokens: TokenManager::default(), backend: Backend })) }
async fn xsts_safe(_: &(), _: LegacyToken, _: LegacyToken, _: &str) -> Result<(String, Option<serde_json::Value>), String> { Err("no".into()) }
const CLIENT_ID: &str = "c"; const USER_AUTH_SCOPE: &str = "s";
""" + "".join(fn(h) for h in ("fn ensure_device(", "fn guarded<T>(", "fn cstr_opt(", "fn set_err(", "fn to_c_string(", 'pub extern "C" fn madeira_xodus_exchange_da_token(')) + r"""
fn main() {
    let hours: i64 = std::env::args().nth(1).unwrap().parse().unwrap(); let st = state().unwrap();
    st.tokens.save_device_license(&Device).unwrap(); st.tokens.save_device_token(xodus::tokens::PASSPORT_STS.into(), token("old", hours)).unwrap();
    let mut out = String::new();
    if std::env::args().nth(2).is_some() {
        let j = CString::new(r#"{"username":"u","puid":"p","sts_inline_flow_token":"f","da_token":"t","da_start_time":"","da_expires":""}"#).unwrap();
        let (mut a, mut b): (*mut c_char, *mut c_char) = (std::ptr::null_mut(), std::ptr::null_mut());
        let rc = madeira_xodus_exchange_da_token(j.as_ptr(), 1, &mut a, &mut b); out = format!("{rc} {}", !b.is_null());
    } else {
        let r = ensure_device(st).is_ok(); let r2 = ensure_device(st).is_ok();
        if let Ok(Token::Legacy(t)) = st.tokens.get_device_sts_token() { out = format!("{} {} {}", r && r2, t.token, CALLS.load(std::sync::atomic::Ordering::SeqCst)); }
    }
    println!("{out}"); std::process::exit(0);
}
""")
    target = os.environ.get("MADEIRA_TEST_CARGO_TARGET", str(c / "target")); cargo = shutil.which("cargo")
    r = subprocess.run([cargo, "+1.98.0", "build", "--offline"], cwd=c, capture_output=True, text=True,
                       env=dict(os.environ, CARGO_TARGET_DIR=target, CARGO_BUILD_JOBS="2")) if cargo else None
    if not r or r.returncode:
        why = r.stderr.strip() if r else "no cargo"
        if "error[E" in why: check("the code from lib.rs builds\n" + why[-4000:], False)
        else: print("SKIP: part 2, the crates are not here: " + why[-300:])
    else:
        def run(*args, **env):
            e = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}; e.update(env)
            r = subprocess.run([target + "/debug/xsignin", *args], capture_output=True, text=True, env=e); return r.stdout.strip() if r.returncode == 0 else "crash %d" % r.returncode
        o = run("-1"); check("a device sign-in that has run out is renewed, once (%s)" % o, o == "true new 1")
        o = run("2"); check("one that runs out soon too (%s)" % o, o == "true new 1")
        o = run("100"); check("one that is still good stays (%s)" % o, o == "true old 0")
        o = run("-1", OFFLINE="1"); check("without a connection the old one is kept (%s)" % o, o.startswith("true old"))
        o = run("-1", MADEIRA_XBOX_LAUNCH_SAFE="0"); check("0: as before (%s)" % o, o == "true old 0")
        o = run("100", "signin", KIND="urn:passport:compact"); check("a sign-in works (%s)" % o, o == "0 false")
        o = run("100", "signin", KIND="urn:something:new"); check("an unknown kind of token gives a message, not a crash (%s)" % o, o == "-1 true")
print("FAIL" if bad else "PASS"); sys.exit(1 if bad else 0)
