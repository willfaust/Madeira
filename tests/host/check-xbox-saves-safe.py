#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""xbox-saves-safe: Xbox saves are written whole, come down whole, stay deleted, and stay apart per account.
Part 1 compiles the real XGameSave.cpp with a small stand-in for the Windows headers and for Xbox's cloud.
Part 2 cuts the real GSAVE_SYNC_CONTAINER answer out of lib.rs and runs it against a server on this machine
(needs cargo with the crates of build/xodus-ios already fetched; says SKIP without them)."""
import http.server, json, os, pathlib, re, shutil, subprocess, sys, tempfile, threading
root = pathlib.Path(__file__).resolve().parents[2]
bad = 0
def check(what, ok):
    global bad
    print(("PASS: " if ok else "FAIL: ") + what); bad += not ok

STUB = r"""#pragma once
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>
typedef int32_t HRESULT, LONG; typedef uint32_t ULONG, UINT32; typedef int64_t INT64; typedef uint64_t UINT64;
typedef uint8_t UINT8; typedef unsigned char BOOLEAN; typedef size_t SIZE_T; typedef intptr_t INT_PTR;
struct GUID { uint32_t a; uint16_t b, c; uint8_t d[8]; bool operator==( const GUID & ) const { return false; } };
typedef const GUID &REFIID;
struct IXGameSaveImpl3 {};
#define __uuidof( x ) GUID{}
#define IsEqualGUID( a, b ) false
#define WINAPI
#define override
#define _HRESULT_TYPEDEF_( x ) ((HRESULT)(x))
#define S_OK 0
#define FALSE 0
#define E_POINTER ((HRESULT)0x80004003)
#define E_NOINTERFACE ((HRESULT)0x80004002)
#define E_INVALIDARG ((HRESULT)0x80070057)
#define E_FAIL ((HRESULT)0x80004005)
#define E_NOT_SUFFICIENT_BUFFER ((HRESULT)0x8007007A)
#define FAILED( h ) ((h) < 0)
#define SUCCEEDED( h ) ((h) >= 0)
#define MAX_PATH 260
#define FIXME( ... ) ((void)0)
#define TRACE( ... ) ((void)0)
typedef struct XUser *XUserHandle;
typedef struct XGameSaveContainer *XGameSaveContainerHandle;
typedef struct XGameSaveProvider *XGameSaveProviderHandle;
typedef struct XGameSaveUpdate *XGameSaveUpdateHandle;
struct XGameSaveBlobInfo { const char *name; UINT32 size; };
struct XGameSaveBlob { XGameSaveBlobInfo info; UINT8 *data; };
struct XGameSaveContainerInfo { const char *name, *displayName; UINT32 blobCount; UINT64 totalSize; time_t lastModifiedTime; BOOLEAN needsSync; };
typedef BOOLEAN XGameSaveBlobInfoCallback( const XGameSaveBlobInfo *, void * );
typedef BOOLEAN XGameSaveContainerInfoCallback( const XGameSaveContainerInfo *, void * );
struct XAsyncBlock { HRESULT hr; void *context; void *provider; };
enum class XAsyncOp { Begin, DoWork, GetResult, Cancel, Cleanup };
struct XAsyncProviderData { XAsyncBlock *async; SIZE_T bufferSize; void *buffer; void *context; };
typedef HRESULT XAsyncProvider( XAsyncOp, const XAsyncProviderData * );
HRESULT XAsyncBegin( XAsyncBlock *, void *, const void *, const char *, XAsyncProvider * );
HRESULT XAsyncSchedule( XAsyncBlock *, UINT32 );
void XAsyncComplete( XAsyncBlock *, HRESULT, SIZE_T );
HRESULT XAsyncGetResult( XAsyncBlock *, const void *, SIZE_T, void *, SIZE_T * );
HRESULT XAsyncGetStatus( XAsyncBlock *, BOOLEAN );
inline const char *debugstr_guid( const GUID * ) { return ""; }
inline UINT32 GetEnvironmentVariableA( const char *n, char *b, size_t s ) {
    const char *v = getenv( n ); if (!v) return 0;
    if (strlen( v ) >= s) return (UINT32)strlen( v ) + 1;
    strcpy( b, v ); return (UINT32)strlen( v ); }
bool MadeiraIsXboxSignedIn();
bool MadeiraQueryXodusIpc( const std::string &, std::string & );
"""
MAIN = r"""
#include "System/XGameSave.cpp"
#include <csignal>
#include <sys/resource.h>
// Xbox's cloud
struct Atom { std::string rel, data; int64_t ts; bool fails; };
static std::vector<Atom> cloud; static std::vector<std::string> sent;
static std::string b64( const std::string &s ) { return Base64Encode( (const UINT8 *)s.data(), s.size() ); }
bool MadeiraIsXboxSignedIn() { return true; }
bool MadeiraQueryXodusIpc( const std::string &cmd, std::string &out )
{
    out.clear();
    if (cmd.rfind( "GSAVE_LIST ", 0 ) == 0)
    {
        for (size_t i = 0; i < cloud.size(); ++i)
            out += (i ? " " : "") + b64( cloud[i].rel ) + "|" + b64( std::to_string( i ) ) + "|" + std::to_string( cloud[i].ts );
        return true;
    }
    if (cmd.rfind( "GSAVE_GET ", 0 ) == 0)
    {
        std::vector<UINT8> id; Base64Decode( cmd.substr( cmd.rfind( ' ' ) + 1 ), id );
        const Atom &a = cloud[atoi( std::string( id.begin(), id.end() ).c_str() )];
        if (a.fails) return false;
        out = b64( a.data ); return true;
    }
    sent.push_back( cmd ); return true;
}
// The queue: work runs when the test says so
static std::vector<XAsyncBlock *> pending;
HRESULT XAsyncBegin( XAsyncBlock *a, void *c, const void *, const char *, XAsyncProvider *p ) { a->context = c; a->provider = (void *)p; a->hr = 0x8000000A; return S_OK; }
HRESULT XAsyncSchedule( XAsyncBlock *a, UINT32 ) { pending.push_back( a ); return S_OK; }
void XAsyncComplete( XAsyncBlock *a, HRESULT hr, SIZE_T ) { a->hr = hr; }
HRESULT XAsyncGetResult( XAsyncBlock *, const void *, SIZE_T, void *, SIZE_T * ) { return S_OK; }
HRESULT XAsyncGetStatus( XAsyncBlock *a, BOOLEAN ) { return a->hr; }
static void pump() { for (auto *a : pending) { XAsyncProviderData d{ a, 0, nullptr, a->context };
    auto *p = (XAsyncProvider *)a->provider; p( XAsyncOp::DoWork, &d ); p( XAsyncOp::Cleanup, &d ); } pending.clear(); }

static auto &G = x_gamesave_impl_instance;
static int bad = 0; static bool quiet = false;
static void check( const char *what, bool ok ) { printf( "%s: %s\n", ok ? "PASS" : "FAIL", what ); bad += !ok; }
static int64_t now() { return time( nullptr ); }
static XGameSaveProviderHandle open( const char *scid ) { XGameSaveProviderHandle p; G.XGameSaveInitializeProvider( nullptr, scid, 0, &p ); return p; }
static std::string read( const fs::path &p ) { std::ifstream in( p, std::ios::binary ); return std::string( std::istreambuf_iterator<char>( in ), {} ); }
static void put( const fs::path &p, const std::string &s, int64_t secs ) { fs::create_directories( p.parent_path() );
    { std::ofstream( p, std::ios::binary ) << s; }
    timespec t[2] = { { secs, 0 }, { secs, 0 } }; utimensat( AT_FDCWD, p.c_str(), t, 0 ); }
static HRESULT save( XGameSaveProviderHandle p, const char *c, const char *blob, const std::string &data, XAsyncBlock *async = nullptr, bool del = false )
{
    XGameSaveContainerHandle h; XGameSaveUpdateHandle u;
    G.XGameSaveCreateContainer( p, c, &h ); G.XGameSaveCreateUpdate( h, c, &u );
    if (del) G.XGameSaveSubmitBlobDelete( u, blob ); else G.XGameSaveSubmitBlobWrite( u, blob, (UINT8 *)data.data(), data.size() );
    HRESULT hr = async ? G.XGameSaveSubmitUpdateAsync( u, async ) : G.XGameSaveSubmitUpdate( u );
    G.XGameSaveCloseUpdate( u ); G.XGameSaveCloseContainer( h ); return hr;
}
static int64_t modified = 0;
static BOOLEAN info( const XGameSaveContainerInfo *i, void * ) { modified = i->lastModifiedTime; return 1; }

int main( int argc, char **argv )
{
    fs::path base = fs::path( getenv( "LOCALAPPDATA" ) ) / "Madeira" / "XboxSaves";
    int64_t t = now();
    if (argc > 1) { // switched off
        cloud = { { "c/a", "cloud", t - 1000, false } };
        auto p = open( "off" ); G.XGameSaveDeleteContainer( p, "c" ); open( "off" );
        check( "0: a deleted save comes back, as before", read( base / "off/c/a" ) == "cloud" );
        setenv( "MADEIRA_XBOX_XUID", "2", 1 );
        check( "0: one folder for all accounts, as before", open( "off" )->rootDir == base / "off" );
        return bad != 0;
    }
    // 1. A full disk: files can't grow past 200 kB.
    auto p = open( "full" );
    save( p, "c", "a", "old save" ); sent.clear();
    signal( SIGXFSZ, SIG_IGN );
    rlimit whole, small; getrlimit( RLIMIT_FSIZE, &whole ); small = whole; small.rlim_cur = 200000; setrlimit( RLIMIT_FSIZE, &small );
    HRESULT hr = save( p, "c", "a", std::string( 1000000, 'x' ) );
    setrlimit( RLIMIT_FSIZE, &whole );
    check( "full disk: the game is told that the save failed", FAILED( hr ) );
    check( "full disk: the save from before is still there", read( base / "full/c/a" ) == "old save" );
    check( "full disk: no broken save goes up to Xbox", sent.empty() );
    check( "with space again the save works", save( p, "c", "a", "new" ) == S_OK && read( base / "full/c/a" ) == "new" && sent.size() == 1 );

    // 2. A container is one save.
    put( base / "mix/c/a", "device a", t - 100 ); put( base / "mix/c/b", "device b", t - 5000 );
    cloud = { { "c/a", "PC a", t - 1000, false }, { "c/b", "PC b", t - 1000, false } };
    open( "mix" );
    check( "a newer save on this device is not mixed with files from the PC", read( base / "mix/c/a" ) + "+" + read( base / "mix/c/b" ) == "device a+device b" );
    put( base / "half/c/a", "device a", t - 5000 ); put( base / "half/c/b", "device b", t - 5000 );
    cloud[1].fails = true; open( "half" );
    check( "one file that can't be fetched leaves the whole save as it was", read( base / "half/c/a" ) + "+" + read( base / "half/c/b" ) == "device a+device b" );
    cloud[1].fails = false; open( "half" );
    check( "the next start brings the whole newer save", read( base / "half/c/a" ) + "+" + read( base / "half/c/b" ) == "PC a+PC b" );
    check( "the replaced save is kept as a backup", read( base / "half/.madeira_backup/c/b" ) == "device b" );
    cloud = { { "c/a", "PC a2", t - 500, false }, { "c/b", "PC b2", t - 500, false } }; open( "half" );
    check( "progress the PC sent later, but made before that start, comes down too", read( base / "half/c/a" ) + "+" + read( base / "half/c/b" ) == "PC a2+PC b2" );

    // 3. Deleted saves
    cloud = { { "c/a", "cloud a", t - 1000, false }, { "c/b", "cloud b", t - 1000, false }, { "d/a", "cloud d", t - 1000, false } };
    p = open( "gone" ); G.XGameSaveDeleteContainer( p, "d" ); save( p, "c", "b", "", nullptr, true ); p = open( "gone" );
    check( "a deleted save stays deleted at the next start", !fs::exists( base / "gone/d/a" ) );
    check( "a deleted file of a save stays deleted", !fs::exists( base / "gone/c/b" ) && read( base / "gone/c/a" ) == "cloud a" );
    cloud[2].ts = now() + 100; open( "gone" );
    check( "a save made on the PC after that does come", read( base / "gone/d/a" ) == "cloud d" );
    check( "an empty name does not delete every save", FAILED( G.XGameSaveDeleteContainer( p, "" ) ) && fs::exists( base / "gone/c/a" ) );

    // 4. Two accounts
    cloud.clear(); setenv( "MADEIRA_XBOX_XUID", "111", 1 ); p = open( "two" ); save( p, "c", "a", "first player" ); sent.clear();
    setenv( "MADEIRA_XBOX_XUID", "222", 1 ); auto q = open( "two" );
    check( "another account does not see the first one's saves", !fs::exists( q->rootDir / "c/a" ) );
    save( q, "c", "b", "second player" );
    check( "the first player's save does not go up for the second", sent.size() == 1 && sent[0].find( b64( "first player" ) ) == std::string::npos );
    setenv( "MADEIRA_XBOX_XUID", "111", 1 );
    check( "the first account still has its save, in the same folder", open( "two" )->rootDir == base / "two" && read( base / "two/c/a" ) == "first player" );

    // 5. The rest
    sent.clear(); XAsyncBlock async{};
    hr = save( p, "c", "a", "async", &async );
    check( "an asynchronous save does not send on the game's own thread", hr == S_OK && sent.empty() && read( base / "two/c/a" ) == "async" );
    pump();
    check( "it is sent from the queue", async.hr == S_OK && sent.size() == 1 && sent[0].find( b64( "async" ) ) != std::string::npos );
    check( "a missing container is not 'over quota'", G.XGameSaveGetContainerInfo( p, "none", nullptr, info ) == (HRESULT)0x8083000A );
    G.XGameSaveGetContainerInfo( p, "c", nullptr, info );
    check( "a container says when it was saved", modified >= t - 1 && modified <= now() + 1 );
    return bad != 0;
}
"""
cxx = shutil.which("clang++") or shutil.which("g++")
with tempfile.TemporaryDirectory() as d:
    p = pathlib.Path(d); (p / "System").mkdir()
    if not cxx: print("SKIP: no C++ compiler")
    else:
        shutil.copy(root / "build/xgameruntime/src/src/System/XGameSave.cpp", p / "System/XGameSave.cpp")
        # The standard headers come first: the stand-in takes the word "override" away.
        heads = "".join("#include <%s>\n" % h for h in "algorithm atomic chrono filesystem fstream map mutex set string vector iterator fcntl.h sys/stat.h".split())
        (p / "private.h").write_text(heads + STUB); (p / "main.cpp").write_text('#include "private.h"\n' + MAIN)
        r = subprocess.run([cxx, "-std=c++20", "-O1", "-w", "-I", str(p), "-o", str(p / "t"), str(p / "main.cpp"), "-lpthread"], capture_output=True, text=True)
        if r.returncode: check("XGameSave.cpp builds\n" + r.stderr[:3000], False)
        else:
            for off in (False, True):
                env = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_")}
                env.update(LOCALAPPDATA=str(p / ("off" if off else "on")), MADEIRA_XBOX_XUID="1", MADEIRA_XBOX_SAVES_SAFE="0" if off else "1")
                r = subprocess.run([str(p / "t")] + ["off"] * off, capture_output=True, text=True, env=env)
                print(r.stdout, end=""); bad += r.returncode != 0
                if r.returncode < 0: print("FAIL: crashed", r.returncode)

    # Part 2: the bridge
    lib = (root / "build/xodus-ios/src/lib.rs").read_text()
    head = '} else if let Some(rest) = trimmed.strip_prefix("GSAVE_SYNC_CONTAINER ") {'
    a = lib.index(head) + len(head); body = lib[a:lib.index("\n        } else {\n            \"ERR unknown command", a)]
    a = lib.index("fn encode_ts_path("); enc = lib[a:lib.index("\n}\n", a) + 3]
    toml = (root / "build/xodus-ios/Cargo.toml").read_text()
    deps = "".join(m.group(0) + "\n" for n in ("reqwest", "tokio", "serde_json", "chrono", "base64") for m in [re.search(r"^%s\s*=.*$" % n, toml, re.M)] if m)
    c = p / "bridge"; (c / "src").mkdir(parents=True)
    (c / "Cargo.toml").write_text('[package]\nname = "bridge"\nversion = "0.0.0"\nedition = "2024"\n[dependencies]\nuuid = { version = "1", features = ["v4"] }\n' + deps)
    shutil.copy(root / "build/xodus-ios/Cargo.lock", c / "Cargo.lock")
    (c / "src/main.rs").write_text("use uuid::Uuid;\n" + enc + """
async fn get_xbl_auth_and_xuid(_: &reqwest::Client, _: &(), _: &()) -> Result<(String, String), String> { Ok(("1".into(), "h".into())) }
async fn sync(client: reqwest::Client, rest: &str) -> String { let (tokens, backend) = ((), ());
""" + body.replace("https://titlestorage.xboxlive.com", "http://127.0.0.1:PORT").replace('PORT/', '{port}/').replace("let mut parts = rest.split_whitespace();", 'let port = std::env::var("PORT").unwrap(); let mut parts = rest.split_whitespace();', 1) + """
}
#[tokio::main]
async fn main() { let a: Vec<String> = std::env::args().collect(); print!("{}", sync(reqwest::Client::new(), &a[1]).await); }
""")
    cargo = shutil.which("cargo")
    env = dict(os.environ, CARGO_TARGET_DIR=os.environ.get("MADEIRA_TEST_CARGO_TARGET", str(c / "target")), CARGO_BUILD_JOBS="2")
    r = subprocess.run([cargo, "+1.98.0", "build", "--offline"], cwd=c, capture_output=True, text=True, env=env) if cargo else None
    if not r or r.returncode:
        why = r.stderr.strip()[-3000:] if r else "no cargo"
        if r and "error[E" in why: check("the bridge code builds\n" + why, False)
        else: print("SKIP: bridge part, the crates are not here: " + why[-300:])
    else:
        seen, answer = [], {}
        class Cloud(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def say(self, code, body=b"{}"):
                self.send_response(code); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            def do_GET(self): self.say(*answer["list"])
            def do_DELETE(self): self.say(200)
            def do_PUT(self):
                seen.append((self.path, self.rfile.read(int(self.headers.get("Content-Length", 0))))); self.say(200)
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Cloud); threading.Thread(target=srv.serve_forever, daemon=True).start()
        import base64, time
        b = lambda s: base64.b64encode(s.encode()).decode(); exe = pathlib.Path(env["CARGO_TARGET_DIR"]) / "debug/bridge"
        iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
        def run(code, blobs, ts, off=False):
            seen.clear(); answer["list"] = (code, blobs if isinstance(blobs, bytes) else json.dumps({"blobs": blobs}).encode())
            e = dict(env, PORT=str(srv.server_port), MADEIRA_XBOX_SAVES_SAFE="0" if off else "1", NO_PROXY="*", no_proxy="*")
            out = subprocess.run([str(exe), "scid %s %d %s=%s" % (b("c"), ts, b("a"), b("data"))], capture_output=True, text=True, env=e).stdout
            body = [json.loads(x) for path, x in seen if "savedgame" in path]
            return out.strip(), body[0] if body else None
        now = int(time.time()); newer = [{"fileName": "c,savedgame", "clientFileTime": iso(now + 500)}]
        for code in (503, 429):
            out, up = run(code, newer, now - 60)
            check("Xbox's list answers %d: nothing is replaced (%s)" % (code, out), up is None and out.startswith("ERR"))
        out, up = run(200, b"<html>", now - 60); check("a list that can't be read: nothing is replaced", up is None and out.startswith("ERR"))
        out, up = run(200, newer, now - 60); check("a newer save on Xbox stays", up is None and out == "ERR conflict")
        out, up = run(404, [], now - 60); check("the first save of a game goes up", out == "OK" and up is not None)
        out, up = run(200, [], now - 60); check("it carries the time the game saved, not the end of the upload", up and up["clientFileTime"] == iso(now - 60))
        out, up = run(200, [], now + 9000); check("a clock that is ahead does not lock later saves out", up and up["clientFileTime"] <= iso(time.time() + 1))
        out, up = run(503, newer, now - 60, off=True); check("0: goes up without a list, as before", out == "OK" and up is not None)
        srv.shutdown()
print("FAIL" if bad else "PASS"); sys.exit(1 if bad else 0)
