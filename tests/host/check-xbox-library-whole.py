#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""xbox-library-whole: no games are lost from the Xbox list when Xbox answers only in part, or when the account changes
during a refresh. Part 1 cuts madeira_xodus_fetch_library out of the real lib.rs and runs it against a server on this
machine (SKIP without cargo and the crates of build/xodus-ios). Part 2 cuts refresh, sign-in and sign-out out of the
real XboxLibrary.swift (SKIP without swiftc)."""
import http.server, json, os, pathlib, re, shutil, subprocess, sys, tempfile, threading, urllib.parse
root = pathlib.Path(__file__).resolve().parents[2]
bad = 0
def check(what, ok):
    global bad
    print(("PASS: " if ok else "FAIL: ") + what); bad += not ok
def cut(text, head, end):
    a = text.index(head); return text[a:text.index(end, a) + len(end)]
lib = (root / "build/xodus-ios/src/lib.rs").read_text()
def fn(head): return cut(lib, "\n" + head, "\n}\n")
STUBS = r"""
#![allow(dead_code, unused_imports, unused_variables)]
use std::{collections::{HashMap, HashSet}, ffi::{CStr, CString, c_char}, sync::OnceLock}; use tokio::runtime::Runtime;
use futures_util::{StreamExt, stream}; use serde::{Deserialize, Serialize};
use xodus::models::{live::ExchangeUserTokenOutcome, secrets::*, soap};
mod uuid { pub struct Uuid; impl Uuid { pub fn new_v4() -> String { "u".into() } } } use uuid::Uuid;
mod xodus { pub mod models {
        pub mod soap { pub struct Tok; pub struct Collection { pub security_tokens: Vec<Tok> }
            pub enum BodyContent { RequestSecurityTokenResponseCollection(Collection), RequestSecurityTokenResponse(Box<Tok>) }
            pub struct PolicyReference; impl PolicyReference { pub fn token_broker() -> Self { Self } } }
        pub mod live { pub enum ExchangeUserTokenOutcome { Fault, Issued(super::soap::BodyContent) } }
        pub mod secrets { #[derive(Clone)] pub struct LegacyToken; #[derive(Clone)] pub enum Token { Legacy(LegacyToken), Compact(String), DelegatedCompact(String) }
            impl From<super::soap::Tok> for Token { fn from(_: super::soap::Tok) -> Self { if std::env::var("ODD_TOKEN").is_ok() { unreachable!() } Token::Compact("c".into()) } } }
        pub mod xbox { pub mod subscriptions { pub struct Sub { pub id: &'static str, pub name: &'static str } pub const GAMEPASS_SUBS: &[Sub] = &[]; } } }
    pub mod api { pub mod live { use super::super::models::{live::*, secrets::*, soap::*};
        pub async fn exchange_user_token(_: &reqwest::Client, _: LegacyToken, _: String, _: LegacyToken, _: Option<String>, _: Option<String>, _: &str, _: &[(String, Option<PolicyReference>)]) -> Result<ExchangeUserTokenOutcome, String> {
            Ok(ExchangeUserTokenOutcome::Issued(BodyContent::RequestSecurityTokenResponseCollection(Collection { security_tokens: vec![Tok] }))) } } } }
struct User { username: String }
struct Tokens; impl Tokens { fn get_device_sts_token(&self) -> Result<Token, String> { Ok(Token::Legacy(LegacyToken)) } fn get_user_sts_token(&self) -> Result<Token, String> { Ok(Token::Legacy(LegacyToken)) } fn get_user(&self) -> Result<User, String> { Err("".into()) } }
struct Backend; impl Backend { fn set(&self, _: &str, _: &[u8]) -> Result<(), String> { Ok(()) } }
struct XodusState { rt: Runtime, client: reqwest::Client, tokens: Tokens, backend: Backend }
static STATE: OnceLock<XodusState> = OnceLock::new();
fn state() -> Result<&'static XodusState, String> { Ok(STATE.get_or_init(|| XodusState { rt: Runtime::new().unwrap(), tokens: Tokens, backend: Backend,
    client: reqwest::Client::builder().proxy(reqwest::Proxy::http(std::env::var("CLOUD").unwrap()).unwrap()).build().unwrap() })) }
fn ensure_device(_: &XodusState) -> Result<(), String> { Ok(()) }
async fn xsts_safe(_: &reqwest::Client, _: LegacyToken, _: LegacyToken, _: &str) -> Result<(String, Option<serde_json::Value>), String> {
    Ok(("h".into(), Some(serde_json::json!({ "DisplayClaims": { "xui": [{ "gtg": "g", "xid": "1" }] } })))) }
const LICENSING_HOSTING_APP: &str = "a";
"""
a = lib.index("#[derive(Serialize)]\n#[serde(rename_all = \"camelCase\")]\nstruct LibraryResponseJson")
library = lib[a:lib.index("\nasync fn resolve_content_id(")].replace("https://", "http://").replace('format!("http:{uri}")', 'format!("https:{uri}")')
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d); c = p / "xlibrary"; (c / "src").mkdir(parents=True)
    toml = (root / "build/xodus-ios/Cargo.toml").read_text()
    (c / "Cargo.toml").write_text('[package]\nname = "xlibrary"\nversion = "0.0.0"\nedition = "2024"\n[dependencies]\n' + "".join(
        re.search(r"^%s\s*=.*$" % n, toml, re.M).group(0) + "\n" for n in ("tokio", "serde", "serde_json", "futures-util", "chrono", "reqwest")))
    shutil.copy(root / "build/xodus-ios/Cargo.lock", c / "Cargo.lock")
    (c / "src/main.rs").write_text(STUBS + "".join(fn(h) for h in ("fn guarded<T>(", "fn cstr_opt(", "fn set_err(", "fn to_c_string(")) + library + r"""
fn main() {
    let (mut out, mut err): (*mut c_char, *mut c_char) = (std::ptr::null_mut(), std::ptr::null_mut());
    let rc = madeira_xodus_fetch_library(c"US".as_ptr(), &mut out, &mut err);
    if !out.is_null() { println!("{}", unsafe { CStr::from_ptr(out) }.to_string_lossy()); } else { println!("{{\"error\": {rc}}}"); }
    std::process::exit(0);
}
""")
    target = os.environ.get("MADEIRA_TEST_CARGO_TARGET", str(c / "target")); cargo = shutil.which("cargo")
    r = subprocess.run([cargo, "+1.98.0", "build", "--offline"], cwd=c, capture_output=True, text=True,
                       env=dict(os.environ, CARGO_TARGET_DIR=target, CARGO_BUILD_JOBS="2")) if cargo else None
    if not r or r.returncode:
        why = r.stderr.strip() if r else "no cargo"
        if "error[E" in why or "error: " in why and "offline" not in why: check("the code from lib.rs builds\n" + why[-4000:], False)
        else: print("SKIP: part 1, the crates are not here: " + why[-300:])
    else:
        ids = ["GAME%08d" % i for i in range(45)]; plan = {}; asked = []; lock = threading.Lock()
        class Cloud(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def say(self, code, body):
                body = body if isinstance(body, bytes) else json.dumps(body).encode()
                self.send_response(code); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            def do_POST(self): self.rfile.read(int(self.headers.get("Content-Length", 0))); self.do_GET()
            def do_GET(self):
                u = urllib.parse.urlsplit(self.path); host = u.hostname.split(".")[0]
                key = host; wanted = urllib.parse.parse_qs(u.query).get("bigIds", [""])[0].split(",")
                if host == "displaycatalog": key = "part" if ids[0] in wanted else "rest"
                with lock: asked.append(key); left = plan.get(key, [])[:1]; plan[key] = plan.get(key, [])[1:]
                if left and left[0]: return self.say(*left[0])
                if host == "beige": return self.say(200, {"items": [{"productId": i} for i in ids]})
                if host == "collections": return self.say(200, {"items": []})
                if host == "displaycatalog": return self.say(200, {"Products": [{"ProductId": i, "ProductKind": "Game", "LocalizedProperties": [{"ProductTitle": i}]} for i in wanted]})
                self.say(404, {})
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Cloud); threading.Thread(target=srv.serve_forever, daemon=True).start()
        def run(answers, **env):
            plan.clear(); plan.update(answers); asked.clear()
            e = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_") and "proxy" not in k.lower()}; e.update(env, CLOUD="http://127.0.0.1:%d" % srv.server_port)
            r = subprocess.run([target + "/debug/xlibrary"], capture_output=True, text=True, env=e, timeout=60)
            o = json.loads(r.stdout or '{"error": "crash %d"}' % r.returncode); return len({i["productId"] for i in o.get("items", [])}), o.get("incomplete"), o
        n, inc, _ = run({}); check("a normal refresh: every game, one request each (%d games)" % n, n == 45 and not inc and asked.count("part") == 1)
        n, inc, _ = run({"part": [(503, b"busy")]}); check("a server error in one part is tried again (%d of 45 games)" % n, n == 45 and not inc)
        n, inc, _ = run({"part": [(429, {}), (200, b"<html>")]}); check("too many requests, then a page that is no list: tried again (%d of 45)" % n, n == 45 and not inc)
        n, inc, _ = run({"part": [(503, {})] * 9}); check("a part that keeps failing is reported (%d of 45, incomplete=%s)" % (n, inc), n in (25, 40) and inc is True)
        n, inc, _ = run({"beige": [(500, {})]}); check("so is a failed list of the player's games (incomplete=%s)" % inc, inc is True)
        n, inc, _ = run({"beige": [(403, {})]}); check("a refusal is not (incomplete=%s)" % inc, not inc)
        n, inc, _ = run({"part": [(503, {})] * 9}, MADEIRA_XBOX_LIBRARY_WHOLE="0"); check("0: one try, as before", n in (25, 40) and asked.count("part") == 1)
        o = run({}, ODD_TOKEN="1")[2]; check("an unknown kind of token gives an error, not a crash (%s)" % o.get("error"), o.get("error") == -1)
        srv.shutdown()

    swiftc = shutil.which("swiftc") or os.path.expanduser("~/.local/share/swiftly/bin/swiftc")
    if not os.path.exists(swiftc): print("SKIP: part 2, no swiftc"); print("FAIL" if bad else "PASS"); sys.exit(bool(bad))
    x = (root / "app/Madeira/XboxLibrary.swift").read_text()
    def member(head): return cut(x, head, "\n    }\n")
    flags = "".join(m.group(0) for m in re.finditer(r"    static var (?:libraryWhole|launchSafe|mpSlash|initBackground|enabled): Bool \{.*\n|    private var session = 0\n", x))
    code = """import Foundation
enum SteamSignIn { static func flag(_ n: String, default d: Bool) -> Bool { n != "MADEIRA_XBOX_LIBRARY_WHOLE" || CommandLine.arguments[1] == "1" } }
enum Level { case error }
final class LogStore: Sendable { static let shared = LogStore(); func log(_ s: String, level: Level? = nil) {} }
nonisolated(unsafe) var account = "A", signedInRust = true, answers: [String] = []
func madeira_xodus_sign_out() { signedInRust = false }
func madeira_xodus_string_free(_ p: UnsafeMutablePointer<CChar>) { free(p) }
/// The list of the account that is signed in when the request starts; it takes half a second.
func madeira_xodus_fetch_library(_ m: String, _ o: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>, _ e: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32 {
    let a = answers.isEmpty ? "{\\"items\\":[" + ["1", "2"].map { "{\\"productId\\":\\"" + account + $0 + "\\",\\"title\\":\\"t\\",\\"isGamePass\\":false}" }.joined(separator: ",") + "]}" : answers.removeFirst()
    usleep(500_000); o.pointee = strdup(a); return 0 }
""" + cut(x, "struct XboxOwnedGame", "\n}\n") + cut(x, "private struct XboxLibraryPayload", "\n}\n") + """
@MainActor final class XboxLibrary {
    static let cacheURL = URL(fileURLWithPath: "/nonexistent/x")
    var signedIn = false, accountName: String?, subscriptionName: String?, owned: [XboxOwnedGame] = [], refreshing = false, libraryUpdated: Date?, error: String?
    var sessionBackedOff = false, loggedBackoffOnce = false, xodusReady = true, saved: [String] = []
    func ensureInitialized() {}; func ensureInitializedAsync() async {}
    func syncAuthState() { signedIn = signedInRust; accountName = signedInRust ? account : nil }
    func saveCache() { saved = owned.map(\\.productId) }
""" + flags + member("    func completeSignIn() async {") + member("    func signOut() {") + member("    func refreshLibrary(interactive: Bool) async {") + """
}
@main struct T { @MainActor static func main() async {
    func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    func ids(_ x: XboxLibrary) -> String { x.owned.map(\\.productId).sorted().joined(separator: "+") + (x.owned.isEmpty ? "none" : "") }
    var out: [String] = []
    var x = XboxLibrary(); var t = Task { await x.refreshLibrary(interactive: true) }; await wait(0.2); x.signOut(); await t.value; await wait(0.8)
    out += [ids(x), x.saved.isEmpty ? "none" : "cached"]
    signedInRust = true; account = "A"; x = XboxLibrary(); t = Task { await x.refreshLibrary(interactive: true) }; await wait(0.2); x.signOut()
    account = "B"; signedInRust = true; await x.completeSignIn(); await t.value; await wait(1.2); out.append(ids(x))
    func game(_ i: String) -> String { "{\\"productId\\":\\"" + i + "\\",\\"title\\":\\"t\\",\\"isGamePass\\":true}" }
    x = XboxLibrary(); answers = ["{\\"subscription\\":\\"Pass\\",\\"items\\":[" + game("1") + "," + game("2") + "]}", "{\\"incomplete\\":true,\\"items\\":[" + game("2") + "]}", "{\\"incomplete\\":false,\\"items\\":[" + game("2") + "]}"]
    await x.refreshLibrary(interactive: true); await x.refreshLibrary(interactive: true); out += [ids(x), x.subscriptionName ?? "none"]
    await x.refreshLibrary(interactive: true); out.append(ids(x))
    print(out.joined(separator: " ")); exit(0)
} }
"""
    (p / "t.swift").write_text(code)
    r = subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library", "-o", str(p / "t"), str(p / "t.swift")], capture_output=True, text=True)
    if r.returncode: check("the code from XboxLibrary.swift builds\n" + r.stderr[:3000], False)
    else:
        def run(on): return subprocess.run([str(p / "t"), on], capture_output=True, text=True).stdout.split() + ["?"] * 6
        o = run("1")
        check("signing out during a refresh leaves the list empty (%s, cache: %s)" % (o[0], o[1]), o[:2] == ["none", "none"])
        check("another account that signs in during a refresh gets its own list (%s)" % o[2], o[2] == "B1+B2")
        check("a list with a missing part keeps the games from before (%s, %s)" % (o[3], o[4]), o[3:5] == ["1+2", "Pass"])
        check("a whole list replaces them (%s)" % o[5], o[5] == "2")
        o = run("0"); check("0: as before", o[2] == "A1+A2" and o[3] == "2")
print("FAIL" if bad else "PASS"); sys.exit(1 if bad else 0)
