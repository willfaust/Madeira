// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 Madeira contributors
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString, c_char, c_void};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use base64::Engine as _;
use futures_util::{StreamExt, TryStreamExt, stream};
use msixvc::streaming;
use msixvc::xvd::{SegmentFile, XvdFile};
use serde::{Deserialize, Serialize};
use tokio::fs::OpenOptions;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream, UnixListener, UnixStream};
use tokio::runtime::Runtime;
use uuid::Uuid;
use xodus::XBOX_LIVE_PACKAGES_PC;
use xodus::api::displaycatalog::find_products_by_id;
use xodus::licensing::splicense::SPLicense;
use xodus::models::live::{DAProperty, ExchangeUserTokenOutcome};
use xodus::models::packagespc::{PackageDetails, PackageResponse};
use xodus::models::secrets::{LegacyToken, Token, User};
use xodus::models::soap;
use xodus::models::xgameruntime::xuser::{MSATokenRequest, MSATokenResponse};
use xodus::proto::xodus::XodusMessageType;
use xodus::tokens::TokenManager;
use xodus::tokens::backend::MemoryBackend;
use xodus::tokens::store::{TokenBackend, TokenStoreError};

/// Xbox sign-in token (XSTS) for one relying party, without Xodus's panics.
/// xodus::api::xbox::run does the same three steps but panics (expect / panic!("TODO")) when Xbox
/// or Microsoft says no, and a panic inside our extern "C" functions aborts the app: that was the
/// 0.2.234 "crashes after Xbox sign-in / refresh" (crash reports: panic_nounwind under
/// xodus::api::xbox::run <- madeira_xodus_fetch_library). Here every refusal comes back as an Err
/// whose text is a plain message for the player plus the code ([xbox-auth] ...), never a token or
/// account detail. Steps 2 and 3 use xodus's own request structs and endpoints, so the requests
/// are the same as before. (camhawk, Dec 23)
const XERR_NO_PROFILE: u64 = 2148916233;
const XERR_COUNTRY: u64 = 2148916235;
const XERR_ADULT_VERIFY: u64 = 2148916236;
const XERR_AGE_VERIFY: u64 = 2148916237;
const XERR_CHILD: u64 = 2148916238;

fn xerr_player_text(xerr: u64) -> &'static str {
    // Meanings: Microsoft Q&A "What kind of XErr is displayed during XSTS authentication?"
    // (learn.microsoft.com/answers/questions/583869).
    match xerr {
        XERR_NO_PROFILE => "This Microsoft account has no Xbox profile yet. Sign in once at xbox.com to make one, then refresh.",
        XERR_COUNTRY => "Xbox isn't available for this account's country or region.",
        XERR_ADULT_VERIFY | XERR_AGE_VERIFY => "Xbox needs an age check on this account. Sign in at xbox.com and finish it, then refresh.",
        XERR_CHILD => "This is a child account. An adult has to add it to a Microsoft family group first.",
        _ => "Xbox refused the sign-in.",
    }
}

async fn xsts_safe(
    client: &reqwest::Client,
    dev: LegacyToken,
    usr: LegacyToken,
    relying_party: &str,
) -> Result<(String, Option<serde_json::Value>), String> {
    xsts_safe_for(client, dev, usr, relying_party, None).await
}

/// As above; with `device`, the token also names the device it was asked from (mcd2-xbox-online).
async fn xsts_safe_for(
    client: &reqwest::Client,
    dev: LegacyToken,
    usr: LegacyToken,
    relying_party: &str,
    device: Option<String>,
) -> Result<(String, Option<serde_json::Value>), String> {
    let client = client.clone();
    let rp = relying_party.to_string();
    // Own task: exchange_user_token still has unwraps inside Xodus; a panic there becomes an Err.
    let joined = tokio::spawn(async move { xsts_steps(&client, dev, usr, &rp, device).await }).await;
    match joined {
        Ok(r) => r,
        Err(e) => Err(format!(
            "Xbox sign-in failed. Sign out of Xbox in Madeira and sign in again. [xbox-auth] rp={relying_party} stage=panic {}",
            if e.is_panic() { "panic" } else { "cancelled" }
        )),
    }
}

async fn xsts_steps(
    client: &reqwest::Client,
    dev: LegacyToken,
    usr: LegacyToken,
    rp: &str,
    device: Option<String>,
) -> Result<(String, Option<serde_json::Value>), String> {
    let again = "Your Xbox sign-in ran out or was cancelled. Sign out of Xbox in Madeira and sign in again.";
    // 1. Microsoft account -> Xbox user ticket (same call as xodus::api::xbox::run).
    let outcome = xodus::api::live::exchange_user_token(
        client,
        usr,
        "USERNAME".to_string(),
        dev,
        None,
        Some("Silent".to_string()),
        "000000004424da1f",
        &[(
            "scope=service::user.auth.xboxlive.com::mbi_ssl&api-version=2.0&clientid=000000004424da1f&ssoappgroup=none".to_owned(),
            Some(soap::PolicyReference::token_broker()),
        )],
    )
    .await
    .map_err(|_| format!("Couldn't reach Microsoft sign-in. Check the connection and refresh. [xbox-auth] rp={rp} stage=msa net"))?;
    let ticket: Token = match outcome {
        ExchangeUserTokenOutcome::Fault(pp) => {
            let code = pp.and_then(|p| p.req_status).unwrap_or_else(|| "none".into());
            let code: String = code.chars().filter(|c| c.is_ascii_alphanumeric()).take(16).collect();
            return Err(format!("{again} [xbox-auth] rp={rp} stage=msa fault={code}"));
        }
        ExchangeUserTokenOutcome::Issued(soap::BodyContent::RequestSecurityTokenResponseCollection(mut c)) => {
            if c.security_tokens.is_empty() {
                return Err(format!("{again} [xbox-auth] rp={rp} stage=msa empty"));
            }
            c.security_tokens.remove(0).into()
        }
        ExchangeUserTokenOutcome::Issued(soap::BodyContent::RequestSecurityTokenResponse(t)) => (*t).into(),
        _ => return Err(format!("{again} [xbox-auth] rp={rp} stage=msa other")),
    };
    let ticket = match ticket {
        Token::Compact(t) => t,
        Token::DelegatedCompact(t) => format!("d={t}"),
        Token::Legacy(_) => return Err(format!("{again} [xbox-auth] rp={rp} stage=msa legacy")),
    };

    // 2. Xbox user token.
    let body = xodus::models::xbox::UserAuthRequest {
        relying_party: "http://auth.xboxlive.com".to_string(),
        token_type: "JWT".to_string(),
        properties: xodus::models::xbox::UserAuthProperties {
            auth_method: "RPS".to_string(),
            site_name: "user.auth.xboxlive.com".to_string(),
            rps_ticket: ticket,
        },
    };
    let user = xbox_auth_post(client, "https://user.auth.xboxlive.com/user/authenticate", &body, rp, "user").await?;

    // 3. XSTS for the relying party.
    let body = xodus::models::xbox::XstsRequest {
        relying_party: Some(rp.to_string()),
        token_type: Some("JWT".to_string()),
        properties: xodus::models::xbox::XstsPropertyBag {
            user_tokens: Some(vec![user.token]),
            sandbox_id: Some("RETAIL".to_string()),
            delegation_token: None,
            service_token: None,
        },
    };
    let body = xsts_request_json(&body, device);
    let xsts = xbox_auth_post(client, "https://xsts.auth.xboxlive.com/xsts/authorize", &body, rp, "xsts").await?;
    let claims = serde_json::to_value(&xsts).ok();
    let Some(uhs) = xsts.user_hash() else {
        return Err(format!("Xbox refused the sign-in. [xbox-auth] rp={rp} stage=xsts no-xui"));
    };
    Ok((format!("XBL3.0 x={uhs};{}", xsts.token), claims))
}

/// The XSTS request as JSON, with the device's token beside the player's when there is one (xodus's struct has no place for it).
fn xsts_request_json(body: &xodus::models::xbox::XstsRequest, device: Option<String>) -> serde_json::Value {
    let mut json = serde_json::to_value(body).unwrap_or_default();
    if let Some(device) = device
        && let Some(properties) = json.get_mut("Properties").and_then(|p| p.as_object_mut())
    {
        properties.insert("DeviceToken".to_string(), device.into());
    }
    json
}

/// mcd2-xbox-online: Xbox's own token for this device, asked for the way every Xbox sign-in library for Windows does it: a fresh
/// key, a fresh id, and a request signed with that key. PlayFab refuses a player whose token names no device. Kept for the
/// app's run until an hour before Xbox's own end time. What Xbox expects was learnt from OpenXbox/xal-rs (MIT, whose signer
/// this uses) and mcd2-crossover. Never logged.
async fn xbox_device_token(client: &reqwest::Client) -> Option<String> {
    use xodus::xal::extensions::SigningReqwestBuilder;
    static KEPT: tokio::sync::Mutex<Option<(String, i64)>> = tokio::sync::Mutex::const_new(None);
    let mut kept = KEPT.lock().await;
    if let Some((token, until)) = kept.as_ref()
        && chrono::Utc::now().timestamp() < *until
    {
        return Some(token.clone());
    }
    let mut signer = xodus::xal::RequestSigner::new();
    let body = serde_json::json!({
        "RelyingParty": "http://auth.xboxlive.com",
        "TokenType": "JWT",
        "Properties": {
            "AuthMethod": "ProofOfPossession",
            "Id": format!("{{{}}}", Uuid::new_v4()),
            "DeviceType": "Win32",
            "SerialNumber": format!("{{{}}}", Uuid::new_v4()),
            "Version": "10.0.19041",
            "ProofKey": signer.get_proof_key(),
        },
    });
    let request = client
        .post("https://device.auth.xboxlive.com/device/authenticate")
        .header("x-xbl-contract-version", "1")
        .json(&body)
        .sign(&mut signer, None)
        .await;
    let Ok(request) = request else {
        eprintln!("[xbox-online] device token: could not sign the request");
        return None;
    };
    let answer = match request.timeout(std::time::Duration::from_secs(20)).send().await {
        Ok(answer) => answer,
        Err(_) => {
            eprintln!("[xbox-online] device token: Xbox could not be reached");
            return None;
        }
    };
    let status = answer.status().as_u16();
    let json = answer.json::<serde_json::Value>().await.unwrap_or_default();
    let Some(token) = device_token_from(status, &json) else {
        eprintln!("[xbox-online] device token: refused http={status}");
        return None;
    };
    let end = json
        .get("NotAfter")
        .and_then(|v| v.as_str())
        .and_then(|v| chrono::DateTime::parse_from_rfc3339(v).ok())
        .map_or(0, |v| v.timestamp());
    eprintln!("[xbox-online] device token: ok");
    *kept = Some((token.clone(), end - 3600));
    Some(token)
}

fn device_token_from(status: u16, json: &serde_json::Value) -> Option<String> {
    let token = json.get("Token")?.as_str()?;
    (status == 200 && !token.is_empty()).then(|| token.to_string())
}

async fn xbox_auth_post<B: Serialize>(
    client: &reqwest::Client,
    url: &str,
    body: &B,
    rp: &str,
    stage: &str,
) -> Result<xodus::models::xbox::XstsResponse, String> {
    let resp = client
        .post(url)
        .header("Content-Type", "application/json")
        .header("x-xbl-contract-version", "1")
        .json(body)
        .send()
        .await
        .map_err(|_| format!("Couldn't reach Xbox. Check the connection and refresh. [xbox-auth] rp={rp} stage={stage} net"))?;
    let status = resp.status();
    if !status.is_success() {
        let content_type = resp
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("none")
            .to_string();
        let body_bytes = resp.bytes().await.unwrap_or_default();
        // Xbox puts the reason in the JSON body as XErr (no account data in it).
        let xerr = serde_json::from_slice::<serde_json::Value>(&body_bytes)
            .ok()
            .and_then(|v| v.get("XErr").and_then(|x| x.as_u64()));
        let code = xerr.map(|x| x.to_string()).unwrap_or_else(|| "none".into());
        if xerr.is_none() && status.as_u16() == 400 {
            let raw_preview: String = String::from_utf8_lossy(&body_bytes)
                .chars()
                .map(|c| if c.is_control() { ' ' } else { c })
                .take(200)
                .collect();
            let preview = if raw_preview.trim().is_empty() {
                "<empty>".to_string()
            } else {
                raw_preview.trim().to_string()
            };
            eprintln!("[xbox-auth] rp={rp} stage={stage} http=400 xerr=none ct={content_type} body={preview}");
            let text = "Xbox sign-in isn't answering right now. Try again in a bit.";
            return Err(format!(
                "{text} [xbox-auth] rp={rp} stage={stage} http=400 xerr=none ct={content_type} body={preview}"
            ));
        }
        let text = match (xerr, status.as_u16()) {
            (Some(x), _) => xerr_player_text(x),
            (None, 401) | (None, 403) => "Xbox refused the sign-in. Sign out of Xbox in Madeira and sign in again.",
            (None, 400) => "Xbox refused the sign-in request.",
            _ => "Xbox sign-in isn't answering right now. Try again in a bit.",
        };
        return Err(format!("{text} [xbox-auth] rp={rp} stage={stage} http={} xerr={code}", status.as_u16()));
    }
    resp.json::<xodus::models::xbox::XstsResponse>()
        .await
        .map_err(|_| format!("Xbox sign-in sent an answer Madeira can't read. [xbox-auth] rp={rp} stage={stage} parse"))
}

const CLIENT_ID: &str = "000000004424da1f";
const USER_AUTH_SCOPE: &str = "scope=service::user.auth.xboxlive.com::MBI_SSL&api-version=2.0";
const LICENSING_HOSTING_APP: &str = "{d6d5a677-0872-4ab0-9442-bb792fce85c5}";
const XML_MAGIC: u32 = 0x58445358;

pub type MadeiraXodusProgressCallback = extern "C" fn(
    context: *mut c_void,
    done_bytes: u64,
    total_bytes: u64,
    status: *const c_char,
);

struct FileTokenBackend {
    path: PathBuf,
    map: Mutex<HashMap<String, String>>,
}

impl FileTokenBackend {
    fn new(path: PathBuf) -> Self {
        let map = std::fs::read(&path)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<HashMap<String, String>>(&bytes).ok())
            .unwrap_or_default();
        Self {
            path,
            map: Mutex::new(map),
        }
    }

    fn flush(&self, map: &HashMap<String, String>) -> Result<(), TokenStoreError> {
        if let Some(parent) = self.path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let tmp = self.path.with_extension("json.tmp");
        let bytes = serde_json::to_vec(map)?;
        std::fs::write(&tmp, bytes)?;
        std::fs::rename(&tmp, &self.path)?;
        Ok(())
    }
}

impl TokenBackend for FileTokenBackend {
    fn get(&self, key: &str) -> Result<Option<Vec<u8>>, TokenStoreError> {
        let guard = self.map.lock().unwrap();
        match guard.get(key) {
            Some(b64) => {
                let decoded = base64::engine::general_purpose::STANDARD
                    .decode(b64)
                    .map_err(|e| TokenStoreError::Io(std::io::Error::other(e.to_string())))?;
                Ok(Some(decoded))
            }
            None => Ok(None),
        }
    }

    fn set(&self, key: &str, value: &[u8]) -> Result<(), TokenStoreError> {
        let mut guard = self.map.lock().unwrap();
        guard.insert(
            key.to_string(),
            base64::engine::general_purpose::STANDARD.encode(value),
        );
        self.flush(&guard)
    }

    fn remove(&self, key: &str) -> Result<(), TokenStoreError> {
        let mut guard = self.map.lock().unwrap();
        guard.remove(key);
        self.flush(&guard)
    }
}

struct XodusState {
    rt: Runtime,
    client: reqwest::Client,
    tokens: TokenManager,
    backend: Arc<FileTokenBackend>,
    tcp_port: u16,
    ipc_key: String,
    initialized: AtomicBool,
}

static STATE: OnceLock<XodusState> = OnceLock::new();

/// Gets this device's Xbox credentials if they are missing (first sign-in, or after a sign-out).
/// Xodus panics when the network or the server fails here, and a panic that leaves an
/// `extern "C"` function closes the app: it is caught and reported instead.
fn ensure_device(st: &XodusState) -> Result<(), String> {
    use futures_util::FutureExt as _;
    static LOCK: Mutex<()> = Mutex::new(());
    let _one_at_a_time = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let ensure = |tokens: &TokenManager| {
        st.rt
            .block_on(
                std::panic::AssertUnwindSafe(xodus::tokens::device::ensure_device_credentials(
                    &st.client, tokens,
                ))
                .catch_unwind(),
            )
            .map_err(|_| "Could not reach Xbox to set up this device. Check your connection and try again.".to_string())
    };
    // (xbox-launch-safe) Xodus gets this device's sign-in only when there is none, so one that has run out
    // stayed and Xbox refused everything until a sign-out. A new one is fetched aside, with the device's own
    // licence, and takes the old one's place once it is here. Off: env.MADEIRA_XBOX_LAUNCH_SAFE = 0
    // (XboxLibrary hands it on).
    if std::env::var("MADEIRA_XBOX_LAUNCH_SAFE").map_or(true, |v| v != "0")
        && let Ok(Token::Legacy(old)) = st.tokens.get_device_sts_token()
        && chrono::DateTime::parse_from_rfc3339(&old.lifetime.expires)
            .is_ok_and(|t| t < chrono::Utc::now() + chrono::Duration::hours(12))
        && let Ok(device) = st.tokens.get_device_license()
    {
        let fresh = TokenManager::with_memory();
        if fresh.save_device_license(&device).is_ok()
            && ensure(&fresh).is_ok()
            && let Ok(token) = fresh.get_device_sts_token()
        {
            let _ = st.tokens.save_device_token(xodus::tokens::PASSPORT_STS.to_string(), token);
        }
    }
    ensure(&st.tokens)
}

/// Runs Xodus code for an `extern "C"` function. Xodus panics on an answer it does not know, and a
/// panic that leaves such a function closes the app: here it becomes an error with a message.
fn guarded<T>(st: &XodusState, work: impl Future<Output = Result<T, String>>) -> Result<T, String> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| st.rt.block_on(work))).unwrap_or_else(|_| {
        Err("Xbox sent an answer that Madeira doesn't understand. Sign in to Xbox again, then try once more.".to_string())
    })
}

fn cstr_opt(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .ok()
        .map(|s| s.to_string())
}

fn set_err(out: *mut *mut c_char, msg: impl AsRef<str>) {
    if out.is_null() {
        return;
    }
    let clean = msg.as_ref().replace('\0', " ");
    if let Ok(c) = CString::new(clean) {
        unsafe { *out = c.into_raw() };
    }
}

fn to_c_string(s: impl AsRef<str>) -> *mut c_char {
    let clean = s.as_ref().replace('\0', " ");
    CString::new(clean)
        .map(|c| c.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

fn state() -> Result<&'static XodusState, String> {
    STATE
        .get()
        .ok_or_else(|| "Xodus has not been initialized".to_string())
}

#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_string_free(s: *mut c_char) {
    if !s.is_null() {
        unsafe {
            let _ = CString::from_raw(s);
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_init(
    home_dir: *const c_char,
    runtime_dir: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    // xbox-init-background: the app now runs this off the main thread at launch, and a sign-in or
    // Play tapped meanwhile may call it again from the main thread. One caller at a time; a later
    // caller waits here, then sees the state the first one made and returns 0.
    static INIT_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _init_guard = INIT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(home) = cstr_opt(home_dir) {
        // SAFETY: called once during app startup before spawning worker threads.
        unsafe { std::env::set_var("HOME", home) };
    }

    if let Some(existing) = STATE.get() {
        if existing.initialized.load(Ordering::SeqCst) {
            return 0;
        }
    }

    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            set_err(error, format!("Failed to create Tokio runtime: {e}"));
            return -1;
        }
    };

    if let Err(e) = xodus::secrets::init_secrets() {
        set_err(error, format!("Failed to initialize token store: {e}"));
        return -1;
    }

    let client = reqwest::Client::builder()
        .user_agent("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36")
        .build()
        .unwrap_or_else(|_| reqwest::Client::new());

    let token_path = cstr_opt(runtime_dir)
        .map(|d| PathBuf::from(d).join("xodus-tokens.json"))
        .unwrap_or_else(|| {
            let home = cstr_opt(home_dir).unwrap_or_else(|| ".".to_string());
            PathBuf::from(home).join("xodus-tokens.json")
        });
    let backend = Arc::new(FileTokenBackend::new(token_path));
    let tokens = TokenManager::new(backend.clone(), Arc::new(MemoryBackend::default()));

    if let Some(dir) = cstr_opt(runtime_dir) {
        let sock_path = format!("{dir}/xodus.sock");
        let _ = std::fs::remove_file(&sock_path);
        let svc_client = client.clone();
        let svc_tokens = tokens.clone();
        rt.spawn(async move {
            if let Ok(listener) = UnixListener::bind(&sock_path) {
                loop {
                    if let Ok((stream, _)) = listener.accept().await {
                        let c = svc_client.clone();
                        let t = svc_tokens.clone();
                        tokio::spawn(async move {
                            handle_service_connection(stream, c, t).await;
                        });
                    }
                }
            }
        });
    }

    // camhawk (Madeira): the bridge answers only callers that send this
    // per-run key (passed to the game's Wine process in MADEIRA_XBOX_IPC_KEY),
    // so other apps on the device cannot ask it for the player's Xbox tokens.
    let ipc_key = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
    let tcp_port = rt.block_on(async {
        if let Ok(listener) = TcpListener::bind("127.0.0.1:0").await {
            let port = listener.local_addr().map(|a| a.port()).unwrap_or(0);
            let tcp_client = client.clone();
            let tcp_tokens = tokens.clone();
            let tcp_backend = backend.clone();
            let tcp_key = ipc_key.clone();
            tokio::spawn(async move {
                loop {
                    if let Ok((stream, _)) = listener.accept().await {
                        let c = tcp_client.clone();
                        let t = tcp_tokens.clone();
                        let b = tcp_backend.clone();
                        let k = tcp_key.clone();
                        tokio::spawn(async move {
                            handle_tcp_bridge(stream, c, t, b, k).await;
                        });
                    }
                }
            });
            port
        } else {
            0
        }
    });

    let _ = STATE.set(XodusState {
        rt,
        client,
        tokens,
        backend,
        tcp_port,
        ipc_key,
        initialized: AtomicBool::new(true),
    });

    0
}

#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_is_signed_in() -> i32 {
    let Ok(st) = state() else { return 0 };
    if st.tokens.get_user().is_ok() && st.tokens.get_user_sts_token().is_ok() {
        1
    } else {
        0
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_tcp_port() -> u16 {
    state().map(|st| st.tcp_port).unwrap_or(0)
}

/// camhawk (Madeira): per-run key the token bridge requires. Free with madeira_xodus_string_free.
#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_ipc_key() -> *mut c_char {
    match state() {
        Ok(st) if st.tcp_port != 0 => to_c_string(st.ipc_key.clone()),
        _ => std::ptr::null_mut(),
    }
}

#[derive(Serialize)]
struct AccountJson {
    puid: String,
    username: String,
    gamertag: Option<String>,
    xuid: Option<String>,
}

#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_account_json() -> *mut c_char {
    let Ok(st) = state() else {
        return std::ptr::null_mut();
    };
    let Ok(user) = st.tokens.get_user() else {
        return std::ptr::null_mut();
    };
    let gamertag = st
        .backend
        .get("xbox-gamertag")
        .ok()
        .flatten()
        .and_then(|b| String::from_utf8(b).ok())
        .filter(|s| !s.is_empty());
    let xuid = st
        .backend
        .get("xbox-xuid")
        .ok()
        .flatten()
        .and_then(|b| String::from_utf8(b).ok())
        .filter(|s| !s.is_empty());
    let payload = AccountJson {
        puid: user.puid,
        username: user.username,
        gamertag,
        xuid,
    };
    serde_json::to_string(&payload)
        .map(to_c_string)
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_sign_out() {
    if let Ok(st) = state() {
        let _ = st.tokens.remove_persistent();
        let _ = st.backend.remove("xbox-gamertag");
        let _ = st.backend.remove("xbox-xuid");
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_login_url(market: *const c_char) -> *mut c_char {
    let mkt = cstr_opt(market).unwrap_or_else(|| "en-US".to_string());
    let url = format!(
        "https://login.live.com/ppsecure/InlineLogin.srf?id=80604&scid=3&mkt={mkt}&Platform=Windows10&clientid={CLIENT_ID}&hosted=1"
    );
    to_c_string(url)
}

#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_exchange_da_token(
    da_json: *const c_char,
    finish: i32,
    inline_auth_url: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let st = match state() {
        Ok(s) => s,
        Err(e) => {
            set_err(error, e);
            return -1;
        }
    };

    let Some(json_str) = cstr_opt(da_json) else {
        set_err(error, "Empty DAProperty JSON");
        return -1;
    };

    let prop: DAProperty = match serde_json::from_str(&json_str) {
        Ok(p) => p,
        Err(e) => {
            set_err(error, format!("Invalid login payload: {e}"));
            return -1;
        }
    };

    if let Err(e) = ensure_device(st) {
        set_err(error, e);
        return -1;
    }
    let device_token = match st.tokens.get_device_sts_token() {
        Ok(Token::Legacy(t)) => t,
        _ => {
            set_err(error, "Missing device STS token");
            return -1;
        }
    };

    let username = prop.username.clone();
    let puid = prop.puid.clone();
    let inline_ft = prop.sts_inline_flow_token.clone();
    let user_token = xodus::models::secrets::LegacyToken {
        key_name: None,
        token: prop.da_token,
        binary_secret: None,
        tpm_key: None,
        lifetime: soap::Timestamp {
            id: None,
            created: prop.da_start_time,
            expires: prop.da_expires,
        },
    };

    let mut scopes = vec![(
        USER_AUTH_SCOPE.to_string(),
        Some(soap::PolicyReference::token_broker()),
    )];
    if finish != 0 {
        scopes.push(("http://Passport.NET/tb".to_string(), None));
    }

    let outcome = guarded(st, async {
        Ok(xodus::api::live::exchange_user_token(
            &st.client,
            user_token,
            username.clone(),
            device_token,
            Some(inline_ft),
            None,
            CLIENT_ID,
            &scopes,
        )
        .await)
    });
    let outcome = match outcome {
        Ok(o) => o,
        Err(e) => {
            set_err(error, e);
            return -1;
        }
    };

    match outcome {
        Ok(ExchangeUserTokenOutcome::Fault(Some(pp))) => {
            if let Some(url) = pp.inline_auth_url {
                if !inline_auth_url.is_null() {
                    unsafe { *inline_auth_url = to_c_string(url) };
                }
                return 1;
            }
            set_err(error, "Account sign-in fault without inline auth URL");
            -1
        }
        Ok(ExchangeUserTokenOutcome::Fault(None)) => {
            set_err(error, "Account sign-in returned a fault");
            -1
        }
        Ok(ExchangeUserTokenOutcome::Issued(body)) => {
            let issued_tokens = match body {
                soap::BodyContent::RequestSecurityTokenResponseCollection(col) => {
                    col.security_tokens
                }
                soap::BodyContent::RequestSecurityTokenResponse(tok) => vec![*tok],
                _ => vec![],
            };
            for tok in issued_tokens {
                let address = tok.applies_to.endpoint_reference.address.clone();
                // Xodus panics on a kind of token that it does not know.
                let Ok(converted) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| Token::from(tok))) else {
                    set_err(error, "Xbox sent an answer that Madeira doesn't understand. Try to sign in again.");
                    return -1;
                };
                let key = if let Token::Legacy(ref legacy) = converted {
                    legacy.key_name.clone().unwrap_or(address)
                } else {
                    address
                };
                if let Err(e) = st.tokens.save_user_token(key, converted) {
                    set_err(error, format!("Failed to save user token: {e}"));
                    return -1;
                }
            }
            if let Err(e) = st.tokens.save_user(&User { puid, username }) {
                set_err(error, format!("Failed to save user profile: {e}"));
                return -1;
            }
            // Fetch Xbox Gamertag & XUID right after login so UI shows Gamertag instead of email.
            if let (Ok(Token::Legacy(dev_tok)), Ok(Token::Legacy(usr_tok))) =
                (st.tokens.get_device_sts_token(), st.tokens.get_user_sts_token())
            {
                let xsts_live = st.rt.block_on(async {
                    xsts_safe(&st.client, dev_tok, usr_tok, "http://xboxlive.com").await
                });
                if let Ok((_, Some(val))) = xsts_live {
                    if let Some(xui) = val.get("DisplayClaims").and_then(|d| d.get("xui")).and_then(|x| x.as_array()).and_then(|a| a.first()) {
                        if let Some(gtg) = xui.get("gtg").and_then(|v| v.as_str()) {
                            let _ = st.backend.set("xbox-gamertag", gtg.as_bytes());
                        }
                        if let Some(xid) = xui.get("xid").and_then(|v| v.as_str()) {
                            let _ = st.backend.set("xbox-xuid", xid.as_bytes());
                        }
                    }
                }
            }
            0
        }
        Err(e) => {
            set_err(error, format!("Token exchange failed: {e}"));
            -1
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct LibraryResponseJson {
    subscription: Option<String>,
    items: Vec<LibraryItemJson>,
    /// Optional token refusals ([xbox-auth] codes) for the app log; the list still loads.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    notices: Vec<String>,
    /// (xbox-library-whole) A part of the list could not be fetched just now: games may be missing.
    incomplete: bool,
}

/// No connection, too many requests or a server error: the same request can work later. A refusal is not that.
fn passing_failure(answer: &reqwest::Result<reqwest::Response>) -> bool {
    answer.as_ref().map_or(true, |r| r.status().as_u16() == 429 || r.status().is_server_error())
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct LibraryItemJson {
    product_id: String,
    title: String,
    cover: Option<String>,
    wide: Option<String>,
    is_game_pass: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CollectionsResponse {
    #[serde(default)]
    items: Vec<CollectionItem>,
    continuation_token: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CollectionItem {
    product_id: Option<String>,
    product_type: Option<String>,
    status: Option<String>,
    sharing_source: Option<String>,
    is_trial: Option<bool>,
    end_date: Option<String>,
    satisfied_by_product_id: Option<String>,
}

#[derive(Deserialize)]
struct SiglEntry {
    id: Option<String>,
}

#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_fetch_library(
    market: *const c_char,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let st = match state() {
        Ok(s) => s,
        Err(e) => {
            set_err(error, e);
            return -1;
        }
    };

    let mkt = cstr_opt(market).unwrap_or_else(|| "US".to_string());

    if let Err(e) = ensure_device(st) {
        set_err(error, e);
        return -1;
    }
    let dev_token = match st.tokens.get_device_sts_token() {
        Ok(Token::Legacy(t)) => t,
        _ => {
            set_err(error, "Missing device STS token");
            return -1;
        }
    };
    let user_token = match st.tokens.get_user_sts_token() {
        Ok(Token::Legacy(t)) => t,
        _ => {
            set_err(error, "Not signed in to Xbox");
            return -1;
        }
    };

    let result: Result<LibraryResponseJson, String> = guarded(st, async {
        let (live_auth_header, live_claims) = xsts_safe(
            &st.client,
            dev_token.clone(),
            user_token.clone(),
            "http://xboxlive.com",
        )
        .await?;
        let mut xuid = String::new();
        if let Some(val) = live_claims {
            if let Some(xui) = val.get("DisplayClaims").and_then(|d| d.get("xui")).and_then(|x| x.as_array()).and_then(|a| a.first()) {
                if let Some(gtg) = xui.get("gtg").and_then(|v| v.as_str()) {
                    let _ = st.backend.set("xbox-gamertag", gtg.as_bytes());
                }
                if let Some(xid) = xui.get("xid").and_then(|v| v.as_str()) {
                    xuid = xid.to_string();
                    let _ = st.backend.set("xbox-xuid", xid.as_bytes());
                }
            }
        }

        if live_auth_header.is_empty() {
            return Err("Xbox sign-in token is empty. Sign out of Xbox in Madeira and sign in again. [xbox-auth] rp=http://xboxlive.com stage=xsts empty".to_string());
        }

        // Optional: collections/licensing uses http://licensing.xboxlive.com (http://mp.microsoft.com is rejected by XSTS with HTTP 400).
        let mut notices: Vec<String> = Vec::new();
        let mut incomplete = false;
        let mp_auth_header = match xsts_safe(
            &st.client,
            dev_token.clone(),
            user_token.clone(),
            "http://licensing.xboxlive.com",
        )
        .await
        {
            Ok((h, _)) if !h.is_empty() => h,
            Ok(_) => String::new(),
            Err(e) => {
                notices.push(e);
                String::new()
            }
        };
        // xbox-mp-rp-slash (236) kept as the fallback: if licensing.xboxlive.com is refused, ask for
        // "http://mp.microsoft.com/" (documented for Purchase). Off: env.MADEIRA_XBOX_MP_RP_SLASH = 0 = no fallback.
        let mp_auth_header = if mp_auth_header.is_empty()
            && std::env::var("MADEIRA_XBOX_MP_RP_SLASH").map_or(true, |v| v != "0")
        {
            match xsts_safe(&st.client, dev_token.clone(), user_token.clone(), "http://mp.microsoft.com/").await {
                Ok((h, _)) => h,
                Err(e) => {
                    notices.push(e);
                    String::new()
                }
            }
        } else {
            mp_auth_header
        };

        let mut owned_ids = HashSet::<String>::new();
        let mut gp_ids = HashSet::<String>::new();
        let mut subscription_name: Option<String> = None;
        let mut has_pc_gamepass = false;
        let mut license_sources_ok = false;

        let match_gp_sub = |pid: &str| -> Option<(&'static str, bool)> {
            if pid.eq_ignore_ascii_case("CFQ7TTC10QFD") {
                return Some(("Xbox Game Pass", true));
            }
            xodus::models::xbox::subscriptions::GAMEPASS_SUBS
                .iter()
                .find(|sub| sub.id.eq_ignore_ascii_case(pid))
                .map(|sub| {
                    // CFQ7TTC0K6L8 is legacy Console-only; all other tiers include PC games.
                    let pc_eligible = !sub.id.eq_ignore_ascii_case("CFQ7TTC0K6L8");
                    (sub.name, pc_eligible)
                })
        };

        #[derive(Clone)]
        struct EntitlementRow {
            parent: Option<String>,
            is_pass: bool,
        }

        let mut entitlement_rows: HashMap<String, EntitlementRow> = HashMap::new();
        let mut rejected_entitlements: HashSet<String> = HashSet::new();
        let now_utc = chrono::Utc::now();

        let mut record_collection_item = |item: CollectionItem| {
            let Some(pid) = item.product_id.map(|s| s.to_ascii_uppercase()) else {
                return;
            };
            if pid.is_empty() {
                return;
            }
            let is_pass = item
                .product_type
                .as_deref()
                .map(|t| t.eq_ignore_ascii_case("Pass"))
                .unwrap_or(false);
            let status_ok = item
                .status
                .as_deref()
                .map(|s| s.eq_ignore_ascii_case("Active"))
                .unwrap_or(true);
            let sharing_ok = item
                .sharing_source
                .as_deref()
                .map(|s| s.eq_ignore_ascii_case("None"))
                .unwrap_or(true);
            let trial_ok = item.is_trial.map(|t| !t).unwrap_or(true);
            let date_ok = item
                .end_date
                .as_deref()
                .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                .map(|dt| dt.with_timezone(&chrono::Utc) > now_utc)
                .unwrap_or(item.end_date.is_none());

            let active = status_ok && sharing_ok && trial_ok && date_ok;
            let parent = item
                .satisfied_by_product_id
                .map(|s| s.to_ascii_uppercase())
                .filter(|s| s.len() == 12 && s.bytes().all(|b| b.is_ascii_alphanumeric()));

            if !active {
                entitlement_rows.remove(&pid);
                rejected_entitlements.insert(pid);
                return;
            }
            if !rejected_entitlements.contains(&pid) {
                entitlement_rows.entry(pid).or_insert(EntitlementRow { parent, is_pass });
            }
        };

        let mut record_pid = |pid: String, is_sub_hint: bool| {
            if let Some((name, pc_eligible)) = match_gp_sub(&pid) {
                if subscription_name.is_none() || pc_eligible {
                    subscription_name = Some(name.to_string());
                }
                if pc_eligible {
                    has_pc_gamepass = true;
                }
            } else if is_sub_hint && !pid.is_empty() {
                // Unknown Game Pass / subscription SKU returned by Subscription/Pass query
                if subscription_name.is_none() {
                    subscription_name = Some("Xbox Game Pass".to_string());
                }
                has_pc_gamepass = true;
            } else if !pid.is_empty() {
                owned_ids.insert(pid);
            }
        };

        // 1a. Xbox PC App / PCGAFD MyGames (replaces legacy inventory.xboxlive.com;
        // requires Authorization: t=<MSA compact token> and x-ms-authorization-social: XBL3.0 ...).
        let pcgafd_auth_header: Option<String> = {
            let client_c = st.client.clone();
            let dev_c = dev_token.clone();
            let usr_c = user_token.clone();
            let username_c = st
                .tokens
                .get_user()
                .map(|u| u.username)
                .unwrap_or_else(|_| "USERNAME".to_string());
            let scope = format!(
                "scope=service::www.microsoft.com::mbi_ssl&uaid={}&clientid={LICENSING_HOSTING_APP}",
                Uuid::new_v4().to_string().to_uppercase()
            );
            match tokio::spawn(async move {
                xodus::api::live::exchange_user_token(
                    &client_c,
                    usr_c,
                    username_c,
                    dev_c,
                    None,
                    Some("Silent".to_string()),
                    LICENSING_HOSTING_APP,
                    &[(scope, Some(soap::PolicyReference::token_broker()))],
                )
                .await
            })
            .await
            {
                Ok(Ok(ExchangeUserTokenOutcome::Issued(
                    soap::BodyContent::RequestSecurityTokenResponseCollection(mut col),
                ))) if !col.security_tokens.is_empty() => match Token::from(col.security_tokens.remove(0)) {
                    Token::Compact(c) => Some(format!("t={c}")),
                    Token::DelegatedCompact(c) => Some(format!("d={c}")),
                    Token::Legacy(_) => None,
                },
                Ok(Ok(ExchangeUserTokenOutcome::Issued(
                    soap::BodyContent::RequestSecurityTokenResponse(tok),
                ))) => match Token::from(*tok) {
                    Token::Compact(c) => Some(format!("t={c}")),
                    Token::DelegatedCompact(c) => Some(format!("d={c}")),
                    Token::Legacy(_) => None,
                },
                _ => None,
            }
        };

        if let Some(auth_t) = pcgafd_auth_header {
            let url = format!(
                "https://beige.xboxservices.com/pcgafd/mygames?market={mkt}&language=en-US&appVersion=2605.1001.14.0"
            );
            let answer = st
                .client
                .get(&url)
                .header("Authorization", &auth_t)
                .header("x-ms-authorization-social", &live_auth_header)
                .send()
                .await;
            incomplete |= passing_failure(&answer);
            if let Ok(resp) = answer {
                let status = resp.status();
                if status.is_success() {
                    license_sources_ok = true;
                    if let Ok(json) = resp.json::<serde_json::Value>().await {
                        let arrays: Vec<&Vec<serde_json::Value>> = if let Some(arr) = json.as_array() {
                            vec![arr]
                        } else {
                            ["items", "games", "products", "data", "gameSummaries", "titles"]
                                .iter()
                                .filter_map(|k| json.get(*k).and_then(|v| v.as_array()))
                                .collect()
                        };
                        for arr in arrays {
                            for item in arr {
                                let is_pass = item
                                    .get("productType")
                                    .or_else(|| item.get("ProductType"))
                                    .and_then(|v| v.as_str())
                                    .map(|t| t.eq_ignore_ascii_case("Pass"))
                                    .unwrap_or(false);
                                if let Some(pid) = item
                                    .get("productId")
                                    .or_else(|| item.get("ProductId"))
                                    .or_else(|| item.get("bigId"))
                                    .or_else(|| item.get("storeId"))
                                    .or_else(|| item.get("id"))
                                    .and_then(|v| v.as_str())
                                {
                                    record_pid(pid.to_string(), is_pass);
                                } else if let Some(pid) = item.as_str() {
                                    record_pid(pid.to_string(), false);
                                }
                            }
                        }
                    }
                } else {
                    eprintln!("[xbox-library] pcgafd/mygames HTTP {status}");
                    notices.push(format!("[xbox-library] pcgafd/mygames HTTP {}", status.as_u16()));
                }
            }
        }

        // 1b. Collections v8.0 publisherQuery (owned licensed PC games & active Game Pass subscriptions; requires http://mp.microsoft.com XSTS)
        if !xuid.is_empty() && !mp_auth_header.is_empty() {
            let mut cont_token: Option<String> = None;
            for _page in 0..20 {
                let mut body = serde_json::json!({
                    "beneficiaries": [{ "identityType": "xuid", "identityValue": xuid }],
                    "productTypes": ["Game", "Pass", "Application", "Durable"],
                    "validityType": "Valid",
                    "includeDuplicates": false
                });
                if let Some(tok) = &cont_token {
                    body["continuationToken"] = serde_json::Value::String(tok.clone());
                }
                let answer = st
                    .client
                    .post("https://collections.mp.microsoft.com/v8.0/collections/publisherQuery")
                    .header("Authorization", &mp_auth_header)
                    .header("Content-Type", "application/json")
                    .json(&body)
                    .send()
                    .await;
                incomplete |= passing_failure(&answer);
                let Ok(resp) = answer else {
                    break;
                };
                let status = resp.status();
                if !status.is_success() {
                    eprintln!("[xbox-library] collections v8 publisherQuery HTTP {status}");
                    notices.push(format!("[xbox-library] collections-v8 HTTP {}", status.as_u16()));
                    break;
                }
                license_sources_ok = true;
                let Ok(parsed) = resp.json::<CollectionsResponse>().await else {
                    break;
                };
                for item in parsed.items {
                    record_collection_item(item);
                }
                cont_token = parsed.continuation_token.filter(|s| !s.is_empty());
                if cont_token.is_none() {
                    break;
                }
            }
        }

        // 1c. Collections v7.0 b2bLicense fallback (requires http://mp.microsoft.com XSTS)
        if !mp_auth_header.is_empty() {
            let answer = st
                .client
                .post("https://collections.mp.microsoft.com/v7.0/collections/b2bLicense")
                .header("Authorization", &mp_auth_header)
                .header("Content-Type", "application/json")
                .body(r#"{"validityType":"Valid","productTypes":["Game","Pass","Application"]}"#)
                .send()
                .await;
            incomplete |= passing_failure(&answer);
            if let Ok(resp) = answer {
                if resp.status().is_success() {
                    license_sources_ok = true;
                    if let Ok(parsed) = resp.json::<CollectionsResponse>().await {
                        for item in parsed.items {
                            record_collection_item(item);
                        }
                    }
                } else {
                    eprintln!("[xbox-library] collections v7 b2bLicense HTTP {}", resp.status());
                    notices.push(format!("[xbox-library] collections-v7 HTTP {}", resp.status().as_u16()));
                }
            }
        }

        // 1d. TitleHub PC title history — only used as a fallback if license APIs didn't respond,
        // so users don't see expired/unlicensed past-played games when they have no active license.
        if !license_sources_ok && !xuid.is_empty() {
            let url = format!(
                "https://titlehub.xboxlive.com/users/xuid({xuid})/titles/titlehistory/decoration/ProductId"
            );
            if let Ok(resp) = st
                .client
                .get(&url)
                .header("Authorization", &live_auth_header)
                .header("x-xbl-contract-version", "2")
                .header("Accept-Language", "en-US")
                .send()
                .await
            {
                let status = resp.status();
                if status.is_success() {
                    if let Ok(json) = resp.json::<serde_json::Value>().await {
                        if let Some(titles) = json.get("titles").and_then(|v| v.as_array()) {
                            for t in titles {
                                let is_pc = t
                                    .get("devices")
                                    .and_then(|v| v.as_array())
                                    .map(|devs| {
                                        devs.iter().any(|d| {
                                            matches!(d.as_str(), Some("PC") | Some("Win32"))
                                        })
                                    })
                                    .unwrap_or(false);
                                if is_pc {
                                    if let Some(pid) = t.get("productId").and_then(|v| v.as_str()) {
                                        record_pid(pid.to_string(), false);
                                    }
                                }
                            }
                        }
                    }
                } else {
                    eprintln!("[xbox-library] titlehub HTTP {status}");
                    notices.push(format!("[xbox-library] titlehub HTTP {}", status.as_u16()));
                }
            }
        }

        // Walk satisfiedByProductId parent chains (Nexus Entitlements::access model)
        let row_ids: Vec<String> = entitlement_rows.keys().cloned().collect();
        for pid in row_ids {
            let mut current = pid.as_str();
            let mut visited = HashSet::new();
            let mut via_subscription = false;
            let mut resolved = false;
            for depth in 0..16 {
                if rejected_entitlements.contains(current) || !visited.insert(current) {
                    break;
                }
                if let Some((name, pc_eligible)) = match_gp_sub(current) {
                    via_subscription = true;
                    if subscription_name.is_none() || pc_eligible {
                        subscription_name = Some(name.to_string());
                    }
                    if pc_eligible {
                        has_pc_gamepass = true;
                    }
                }
                let Some(row) = entitlement_rows.get(current) else {
                    if depth > 0 && via_subscription {
                        resolved = true;
                    }
                    break;
                };
                if row.is_pass {
                    via_subscription = true;
                    if subscription_name.is_none() {
                        subscription_name = Some("Xbox Game Pass".to_string());
                    }
                    has_pc_gamepass = true;
                }
                match row.parent.as_deref() {
                    Some(parent) => current = parent,
                    None if depth == 0 && (match_gp_sub(current).is_some() || row.is_pass) => break,
                    None => {
                        resolved = true;
                        break;
                    }
                }
            }
            if resolved {
                if via_subscription {
                    if !owned_ids.contains(&pid) {
                        gp_ids.insert(pid);
                    }
                } else {
                    gp_ids.remove(&pid);
                    owned_ids.insert(pid);
                }
            }
        }

        // 2. Game Pass PC catalog — fetched in full if the account has a PC-eligible Game Pass subscription
        if has_pc_gamepass {
            let sigl_url = format!(
                "https://catalog.gamepass.com/sigls/v2?id=fdd9e2a7-0fee-49f6-ad69-4354098401ff&language=en-US&market={mkt}"
            );
            let answer = st.client.get(&sigl_url).send().await;
            incomplete |= passing_failure(&answer);
            if let Ok(resp) = answer {
                if resp.status().is_success() {
                    if let Ok(entries) = resp.json::<Vec<SiglEntry>>().await {
                        for entry in entries {
                            if let Some(id) = entry.id {
                                if !owned_ids.contains(&id) {
                                    gp_ids.insert(id);
                                }
                            }
                        }
                    }
                }
            }
        }

        let mut all_ids: Vec<(String, bool)> = owned_ids.into_iter().map(|id| (id, false)).collect();
        for id in gp_ids {
            all_ids.push((id, true));
        }

        let mut seen_ids: HashSet<String> = all_ids
            .iter()
            .map(|(id, _)| id.to_ascii_uppercase())
            .collect();

        async fn fetch_catalog_chunk(
            client: reqwest::Client,
            mkt: String,
            chunk: Vec<(String, bool)>,
        ) -> (Vec<LibraryItemJson>, Vec<String>, bool) {
            let big_ids: Vec<&str> = chunk.iter().map(|(id, _)| id.as_str()).collect();
            let gp_map: HashMap<&str, bool> =
                chunk.iter().map(|(id, gp)| (id.as_str(), *gp)).collect();
            let url = format!(
                "https://displaycatalog.mp.microsoft.com/v7.0/products?bigIds={}&market={mkt}&languages=en,neutral",
                big_ids.join(",")
            );
            // One request is 20 games: it is tried three times before they are left out.
            let mut json = None;
            for attempt in 1..=3u64 {
                let answer = client.get(&url).send().await;
                let again = passing_failure(&answer);
                if !again && let Ok(resp) = answer {
                    let refused = resp.status().is_client_error();
                    let body = resp.bytes().await.unwrap_or_default();
                    json = serde_json::from_slice::<serde_json::Value>(&body).ok();
                    if refused && json.is_none() {
                        return (Vec::new(), Vec::new(), false);
                    }
                    if json.is_some() {
                        break;
                    }
                }
                if std::env::var("MADEIRA_XBOX_LIBRARY_WHOLE").is_ok_and(|v| v == "0") {
                    break; // env.MADEIRA_XBOX_LIBRARY_WHOLE = 0 (XboxLibrary hands it on)
                }
                if attempt < 3 {
                    tokio::time::sleep(std::time::Duration::from_secs(attempt)).await;
                }
            }
            let Some(json) = json else {
                return (Vec::new(), Vec::new(), true);
            };
            let Some(products) = json.get("Products").and_then(|v| v.as_array()) else {
                return (Vec::new(), Vec::new(), false);
            };
            let mut chunk_out = Vec::new();
            let mut bundle_children = Vec::new();

            for prod in products {
                let Some(pid) = prod.get("ProductId").and_then(|v| v.as_str()) else {
                    continue;
                };
                let is_gp = *gp_map.get(pid).unwrap_or(&false);

                // Collect child BigIds from non-trial/demo/preorder BundledSkus on owned items
                if !is_gp {
                    if let Some(skus) = prod
                        .get("DisplaySkuAvailabilities")
                        .and_then(|v| v.as_array())
                    {
                        for sku in skus {
                            let sku_obj = sku.get("Sku");
                            let props = sku_obj.and_then(|s| s.get("Properties"));
                            let sku_type = sku_obj
                                .and_then(|s| s.get("SkuType"))
                                .and_then(|v| v.as_str())
                                .unwrap_or("");
                            let is_trial_or_preorder = sku_type.eq_ignore_ascii_case("trial")
                                || sku_type.eq_ignore_ascii_case("demo")
                                || props.is_some_and(|p| {
                                    ["IsTrial", "IsDemo", "IsPreOrder"]
                                        .iter()
                                        .any(|k| p.get(*k).and_then(|v| v.as_bool()) == Some(true))
                                });
                            if is_trial_or_preorder {
                                continue;
                            }
                            if let Some(bundled) = props
                                .and_then(|p| p.get("BundledSkus"))
                                .and_then(|v| v.as_array())
                            {
                                for entry in bundled {
                                    if let Some(child_id) =
                                        entry.get("BigId").and_then(|v| v.as_str())
                                    {
                                        let upper = child_id.to_ascii_uppercase();
                                        if upper.len() == 12
                                            && upper.bytes().all(|b| b.is_ascii_alphanumeric())
                                        {
                                            bundle_children.push(upper);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                // Only include Games (or Bundles that have a direct PC package); skip add-ons/consumables/subscriptions
                let kind = prod
                    .get("ProductKind")
                    .or_else(|| prod.get("ProductType"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("Game");
                if !kind.eq_ignore_ascii_case("Game") && !kind.eq_ignore_ascii_case("Bundle") {
                    continue;
                }

                // Verify there is a real Windows.Desktop + MSIXVC + x64 package (Nexus has_direct_pc_package)
                {
                    let mut saw_any_package = false;
                    let mut has_pc_msixvc = false;
                    if let Some(skus) = prod
                        .get("DisplaySkuAvailabilities")
                        .and_then(|v| v.as_array())
                    {
                        for sku in skus {
                            let sku_obj = sku.get("Sku");
                            let props = sku_obj.and_then(|s| s.get("Properties"));
                            let sku_type = sku_obj
                                .and_then(|s| s.get("SkuType"))
                                .and_then(|v| v.as_str())
                                .unwrap_or("");
                            let is_trial_or_preorder = sku_type.eq_ignore_ascii_case("trial")
                                || sku_type.eq_ignore_ascii_case("demo")
                                || props.is_some_and(|p| {
                                    ["IsTrial", "IsDemo", "IsPreOrder"]
                                        .iter()
                                        .any(|k| p.get(*k).and_then(|v| v.as_bool()) == Some(true))
                                });
                            if is_trial_or_preorder {
                                continue;
                            }
                            if let Some(pkgs) = props
                                .and_then(|p| p.get("Packages"))
                                .and_then(|p| p.as_array())
                            {
                                for pkg in pkgs {
                                    saw_any_package = true;
                                    let is_msixvc = pkg
                                        .get("PackageFormat")
                                        .and_then(|v| v.as_str())
                                        .map(|s| s.eq_ignore_ascii_case("MSIXVC"))
                                        .unwrap_or(false);
                                    let has_content_id = pkg
                                        .get("ContentId")
                                        .and_then(|v| v.as_str())
                                        .map(|id| {
                                            id.len() == 36
                                                && id != "00000000-0000-0000-0000-000000000000"
                                        })
                                        .unwrap_or(false);
                                    let arch_ok = pkg
                                        .get("Architectures")
                                        .and_then(|a| a.as_array())
                                        .map(|a| a.iter().any(|x| x.as_str() == Some("x64")))
                                        .unwrap_or(false);
                                    let desktop_ok = pkg
                                        .get("PlatformDependencies")
                                        .and_then(|p| p.as_array())
                                        .map(|plats| {
                                            plats.iter().any(|plat| {
                                                plat.get("PlatformName").and_then(|v| v.as_str())
                                                    == Some("Windows.Desktop")
                                            })
                                        })
                                        .unwrap_or(false);
                                    if is_msixvc && has_content_id && arch_ok && desktop_ok {
                                        has_pc_msixvc = true;
                                    }
                                }
                            }
                        }
                    }
                    if (!is_gp && saw_any_package && !has_pc_msixvc)
                        || (kind.eq_ignore_ascii_case("Bundle") && !has_pc_msixvc)
                    {
                        continue;
                    }
                }

                let localized = prod
                    .get("LocalizedProperties")
                    .and_then(|v| v.as_array())
                    .and_then(|a| a.first());
                let title = localized
                    .and_then(|l| l.get("ProductTitle"))
                    .and_then(|v| v.as_str())
                    .unwrap_or(pid)
                    .to_string();

                let mut cover: Option<String> = None;
                let mut wide: Option<String> = None;
                if let Some(images) = localized
                    .and_then(|l| l.get("Images"))
                    .and_then(|v| v.as_array())
                {
                    for img in images {
                        let purpose = img
                            .get("ImagePurpose")
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        let Some(uri) = img.get("Uri").and_then(|v| v.as_str()) else {
                            continue;
                        };
                        let full_uri = if uri.starts_with("//") {
                            format!("https:{uri}")
                        } else {
                            uri.to_string()
                        };
                        if cover.is_none()
                            && (purpose == "BoxArt" || purpose == "Poster" || purpose == "Tile")
                        {
                            cover = Some(full_uri.clone());
                        }
                        if wide.is_none()
                            && (purpose == "SuperHeroArt"
                                || purpose == "BrandedKeyArt"
                                || purpose == "TitledHeroArt")
                        {
                            wide = Some(full_uri);
                        }
                    }
                }

                chunk_out.push(LibraryItemJson {
                    product_id: pid.to_string(),
                    title,
                    cover,
                    wide,
                    is_game_pass: is_gp,
                });
            }
            (chunk_out, bundle_children, false)
        }

        let mut out = Vec::new();
        let mut pending_bundle_children: Vec<(String, bool)> = Vec::new();
        let chunks: Vec<Vec<(String, bool)>> = all_ids.chunks(20).map(|c| c.to_vec()).collect();
        let mut fetches = stream::iter(
            chunks
                .into_iter()
                .map(|chunk| fetch_catalog_chunk(st.client.clone(), mkt.clone(), chunk)),
        )
        .buffer_unordered(8);

        while let Some((mut items, children, failed)) = fetches.next().await {
            incomplete |= failed;
            out.append(&mut items);
            for child in children {
                if seen_ids.insert(child.clone()) {
                    pending_bundle_children.push((child, false));
                }
            }
        }

        // One-hop bundle expansion for owned bundles/editions
        if !pending_bundle_children.is_empty() {
            let child_chunks: Vec<Vec<(String, bool)>> = pending_bundle_children
                .chunks(20)
                .map(|c| c.to_vec())
                .collect();
            let mut child_fetches = stream::iter(
                child_chunks
                    .into_iter()
                    .map(|chunk| fetch_catalog_chunk(st.client.clone(), mkt.clone(), chunk)),
            )
            .buffer_unordered(8);
            while let Some((mut items, _, failed)) = child_fetches.next().await {
                incomplete |= failed;
                out.append(&mut items);
            }
        }

        Ok(LibraryResponseJson {
            subscription: subscription_name,
            items: out,
            notices,
            incomplete,
        })
    });

    match result {
        Ok(items) => match serde_json::to_string(&items) {
            Ok(json) => {
                if !out_json.is_null() {
                    unsafe { *out_json = to_c_string(json) };
                }
                0
            }
            Err(e) => {
                set_err(error, format!("Failed to serialize library: {e}"));
                -1
            }
        },
        Err(e) => {
            set_err(error, e);
            -1
        }
    }
}

async fn resolve_content_id(
    client: &reqwest::Client,
    product: &str,
    market: &str,
) -> Result<String, String> {
    let catalog = find_products_by_id(
        client,
        product.to_string(),
        market.to_string(),
        vec!["en".to_string(), "neutral".to_string()],
    )
    .await
    .map_err(|e| format!("DisplayCatalog lookup failed: {e}"))?;

    for availability in &catalog.product.display_sku_availabilities {
        for package in &availability.sku.properties.packages {
            if package
                .platform_dependencies
                .iter()
                .any(|dep| dep.platform_name == "Windows.Desktop")
            {
                if let Some(cid) = &package.content_id {
                    return Ok(cid.clone());
                }
            }
        }
    }

    Err("No Windows.Desktop package found for this title".to_string())
}

async fn fetch_package_details(
    client: &reqwest::Client,
    tokens: &TokenManager,
    content_id: &str,
) -> Result<PackageDetails, String> {
    let dev_token = match tokens.get_device_sts_token() {
        Ok(Token::Legacy(t)) => t,
        _ => return Err("Missing device STS token".to_string()),
    };
    let user_token = match tokens.get_user_sts_token() {
        Ok(Token::Legacy(t)) => t,
        _ => return Err("Not signed in to Xbox".to_string()),
    };

    let (update_hdr, _) = xsts_safe(client, dev_token, user_token, "http://update.xboxlive.com").await?;
    let resp = client
        .get(format!("{XBOX_LIVE_PACKAGES_PC}/GetBasePackage/{content_id}"))
        .header("x-xbl-contract-version", "3")
        .header("Authorization", update_hdr)
        .send()
        .await
        .map_err(|e| format!("GetBasePackage failed: {e}"))?;

    if !resp.status().is_success() {
        return Err(format!("GetBasePackage returned HTTP {}", resp.status()));
    }

    let pkg: PackageResponse = resp
        .json()
        .await
        .map_err(|e| format!("Invalid PackageResponse: {e}"))?;

    match pkg {
        PackageResponse::Found(details) => Ok(details),
        PackageResponse::NotFound { .. } => Err("Package not found on Xbox Live".to_string()),
    }
}

/// The two sign-in tickets Microsoft's licensing service takes, this device's and the player's, and the player's ticket number.
async fn licensing_tickets(
    client: &reqwest::Client,
    tokens: &TokenManager,
) -> Result<(String, String, String), String> {
    let dev_token = match tokens.get_device_sts_token() {
        Ok(Token::Legacy(t)) => t,
        _ => return Err("Missing device STS token".to_string()),
    };
    let user = tokens
        .get_user()
        .map_err(|_| "Not signed in to Xbox".to_string())?;
    let user_token = match tokens.get_user_sts_token() {
        Ok(Token::Legacy(t)) => t,
        _ => return Err("Missing user STS token".to_string()),
    };

    let scope = format!(
        "scope=service::www.microsoft.com::mbi_ssl&uaid={}&clientid={LICENSING_HOSTING_APP}",
        Uuid::new_v4().to_string().to_uppercase()
    );

    let ms_device_token = xodus::api::live::exchange_device_token(
        client,
        dev_token.clone(),
        LICENSING_HOSTING_APP,
        &scope,
        Some(soap::PolicyReference::token_broker()),
    )
    .await
    .map_err(|e| format!("Device license exchange failed: {e}"))?;

    let ms_user_outcome = xodus::api::live::exchange_user_token(
        client,
        user_token,
        user.username,
        dev_token,
        None,
        Some("Silent".to_string()),
        LICENSING_HOSTING_APP,
        &[(scope, Some(soap::PolicyReference::token_broker()))],
    )
    .await
    .map_err(|e| format!("User license exchange failed: {e}"))?;

    let ms_device_token = match Token::from(ms_device_token) {
        Token::Compact(c) | Token::DelegatedCompact(c) => c,
        Token::Legacy(_) => return Err("Unsupported device token".to_string()),
    };

    let ms_user_token = match ms_user_outcome {
        ExchangeUserTokenOutcome::Fault(_) => return Err("License token exchange fault".to_string()),
        ExchangeUserTokenOutcome::Issued(
            soap::BodyContent::RequestSecurityTokenResponseCollection(mut col),
        ) if !col.security_tokens.is_empty() => Token::from(col.security_tokens.remove(0)),
        ExchangeUserTokenOutcome::Issued(soap::BodyContent::RequestSecurityTokenResponse(tok)) => {
            Token::from(*tok)
        }
        _ => return Err("Unexpected license token response".to_string()),
    };

    let ms_user_token = match ms_user_token {
        Token::Compact(c) | Token::DelegatedCompact(c) => c,
        Token::Legacy(_) => return Err("Unsupported user license token".to_string()),
    };
    Ok((ms_device_token, ms_user_token, user.puid))
}

async fn fetch_splicense(
    client: &reqwest::Client,
    tokens: &TokenManager,
    content_id: &str,
    market: &str,
) -> Result<(xodus::licensing::splicense::DeviceKey, SPLicense), String> {
    let (ms_device_token, ms_user_token, puid) = licensing_tickets(client, tokens).await?;

    let (_content, game_license) = xodus::licensing::content::get_license_content(
        client,
        ms_device_token,
        ms_user_token,
        puid,
        content_id.to_string(),
        market.to_string(),
    )
    .await
    .map_err(|e| format!("Failed to acquire content license: {e}"))?;

    let game_splicense = SPLicense::parse_base64(&game_license.splicense_block)
        .map_err(|e| format!("Invalid game SPLicense: {e}"))?;
    let dev_license = tokens
        .get_device_license()
        .map_err(|_| "Missing device license".to_string())?;
    let device_splicense = SPLicense::parse_base64(&dev_license.splicense)
        .map_err(|e| format!("Invalid device SPLicense: {e}"))?;
    let key = device_splicense
        .encrypted_device_key
        .ok_or_else(|| "Missing encrypted device key".to_string())?
        .derive_device_key();

    Ok((key, game_splicense))
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct InstallManifestJson {
    title: String,
    launch_exe: String,
    install_bytes: u64,
}

/// (xbox-downloads) Off: env.MADEIRA_XBOX_DOWNLOAD_SAFE = 0 (XboxLibrary hands it on).
fn download_safe() -> bool {
    std::env::var("MADEIRA_XBOX_DOWNLOAD_SAFE").map_or(true, |v| v != "0")
}

/// A file that is being written. Xodus tries a failed write again every 30 seconds without end, and what
/// tokio could not write before that is lost. So the first error is reported here, and the write then never
/// comes back: `or_write_error` drops it.
struct ReportingFile {
    file: tokio::fs::File,
    errors: tokio::sync::mpsc::UnboundedSender<std::io::Error>,
}

impl tokio::io::AsyncWrite for ReportingFile {
    fn poll_write(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        match std::pin::Pin::new(&mut self.file).poll_write(cx, buf) {
            std::task::Poll::Ready(Err(e)) if download_safe() => {
                let _ = self.errors.send(e);
                std::task::Poll::Pending
            }
            other => other,
        }
    }
    fn poll_flush(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.file).poll_flush(cx)
    }
    fn poll_shutdown(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.file).poll_shutdown(cx)
    }
}

fn write_error_text(e: &std::io::Error) -> String {
    if e.kind() == std::io::ErrorKind::StorageFull {
        "Not enough free space on this device. Free some up, then try again.".to_string()
    } else {
        format!("Could not write the game's files: {e}")
    }
}

/// `work`, or the first error of a `ReportingFile` it writes to.
async fn or_write_error<T>(
    work: impl Future<Output = T>,
    mut errors: tokio::sync::mpsc::UnboundedReceiver<std::io::Error>,
) -> Result<T, String> {
    tokio::select! {
        done = work => Ok(done),
        Some(e) = errors.recv() => Err(write_error_text(&e)),
    }
}

/// How `rel` is spelled in the install folder: Windows doesn't mind upper and lower case, iOS does.
fn on_disk(root: &Path, rel: &str) -> Option<String> {
    let mut found: Vec<String> = Vec::new();
    let mut parts = rel.split('/').filter(|p| !p.is_empty() && *p != ".").peekable();
    while let Some(part) = parts.next() {
        let last = parts.peek().is_none();
        let dir = found.iter().fold(root.to_path_buf(), |d, p| d.join(p));
        let names: Vec<String> = std::fs::read_dir(dir)
            .ok()?
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .map(|n| match n.strip_suffix(LOCKED_SUFFIX) {
                Some(plain) if last => plain.to_string(),
                _ => n,
            })
            .collect();
        let name = names
            .iter()
            .find(|n| *n == part)
            .or_else(|| names.iter().find(|n| n.eq_ignore_ascii_case(part)))?;
        found.push(name.clone());
    }
    (!found.is_empty()).then(|| found.join("/"))
}

/// (xbox-program-pick) The first program of the game's own config that is there. Packages spell the config
/// "MicrosoftGame.Config", and it may be UTF-16.
fn config_program(root: &Path) -> Option<String> {
    let bytes = std::fs::read(root.join(on_disk(root, "MicrosoftGame.config")?)).ok()?;
    let utf16 = |unit: fn([u8; 2]) -> u16| {
        let units: Vec<u16> = bytes[2..].chunks_exact(2).map(|c| unit([c[0], c[1]])).collect();
        String::from_utf16_lossy(&units)
    };
    let xml = match bytes.get(..2) {
        Some([0xFF, 0xFE]) => utf16(u16::from_le_bytes),
        Some([0xFE, 0xFF]) => utf16(u16::from_be_bytes),
        _ => String::from_utf8_lossy(&bytes).into_owned(),
    };
    xml.split("<Executable")
        .skip(1)
        .filter(|tag| tag.starts_with(char::is_whitespace))
        .filter_map(|tag| {
            let tag = tag.split('>').next()?;
            let (at, _) = tag.match_indices("Name").find(|(i, _)| tag[..*i].ends_with(char::is_whitespace))?;
            let value = tag[at + 4..].trim_start().strip_prefix('=')?.trim_start();
            let quote = value.chars().next().filter(|c| matches!(c, '"' | '\''))?;
            value[1..].split(quote).next()
        })
        .find_map(|name| on_disk(root, &name.replace('\\', "/")))
}

fn find_launch_exe(root: &Path) -> Option<String> {
    // Off: env.MADEIRA_XBOX_PROGRAM_PICK = 0 (XboxLibrary hands it on).
    let careful = std::env::var("MADEIRA_XBOX_PROGRAM_PICK").map_or(true, |v| v != "0");
    if careful && let Some(exe) = config_program(root) {
        return Some(exe);
    }
    let config_path = root.join("MicrosoftGame.config");
    if let Ok(xml) = std::fs::read_to_string(&config_path) {
        if let Some(pos) = xml.find("Executable") {
            let slice = &xml[pos..];
            if let Some(name_pos) = slice.find("Name=\"") {
                let after = &slice[name_pos + 6..];
                if let Some(end) = after.find('"') {
                    return Some(after[..end].replace('\\', "/"));
                }
            }
        }
    }
    // Fallback: first top-level .exe (a keep-encrypted one is stored as "<name>.xodusenc").
    if let Ok(entries) = std::fs::read_dir(root) {
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            let plain = name.strip_suffix(LOCKED_SUFFIX).unwrap_or(name);
            // Windows' own starter, in every package: it does not start the game here.
            if careful && plain.eq_ignore_ascii_case("gamelaunchhelper.exe") {
                continue;
            }
            if Path::new(plain).extension().and_then(|e| e.to_str()).eq_some_ignore_ascii_case("exe") {
                return Some(plain.to_string());
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------
// xbox-launch-unlock: licence-keeping launch for keep_encrypted files.
//
// Follows the Xodus project's own design (xodus-cli `run`, GPL-3.0,
// https://github.com/xodus-gaming/xodus): files the package marks
// KEEP_ENCRYPTED_ON_DISK stay encrypted after install, and are decrypted only
// when the game is started, with a content licence fetched through the
// player's own signed-in Xbox account at that moment. Xodus hands the
// decrypted copies to a patched Wine as in-memory files; Madeira's Wine has no
// such patch, so the copy is written next to the locked file for the session
// and deleted when it ends (or at the next app start after a crash).
// Written for Madeira by camhawk. GPL-3.0-or-later, like the rest of this file.
// ---------------------------------------------------------------------------

/// A keep_encrypted file is stored as "<name>.xodusenc"; "<name>" exists only while unlocked.
const LOCKED_SUFFIX: &str = ".xodusenc";
/// What install kept encrypted, so a launch knows what to unlock.
const SIDECAR_NAME: &str = ".xodus-keep-encrypted.json";
/// What the current launch unlocked, so it can be removed again.
const UNLOCKED_MARKER: &str = ".xodus-unlocked";
/// The MSIXVC header install keeps (encryption sections, content id).
const HEADER_CACHE: &str = ".xodus-streaming.msixvc";

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct KeepEncryptedSidecar {
    version: u32,
    product_id: String,
    content_id: String,
    files: Vec<KeepEncryptedFile>,
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
struct KeepEncryptedFile {
    /// Relative path with "/" separators, without the locked suffix.
    path: String,
    offset: u64,
    length: u64,
}

/// A package path ("Dir\\Game.exe") as a path relative to the install folder.
fn package_rel_path(name: &str) -> String {
    name.replace('\\', "/").trim_start_matches('/').to_string()
}

fn locked_path(plain: &Path) -> PathBuf {
    let mut s = plain.as_os_str().to_os_string();
    s.push(LOCKED_SUFFIX);
    PathBuf::from(s)
}

fn read_sidecar(dir: &Path) -> Option<KeepEncryptedSidecar> {
    let bytes = std::fs::read(dir.join(SIDECAR_NAME)).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// Removes every unlocked copy in `dir`: the files the marker lists and any
/// sidecar file whose plain copy sits next to its locked one. Only a path that
/// has a "<path>.xodusenc" sibling inside `dir` is ever deleted.
fn relock_dir(dir: &Path) -> Result<usize, String> {
    let mut rels: Vec<String> = Vec::new();
    if let Ok(text) = std::fs::read_to_string(dir.join(UNLOCKED_MARKER)) {
        rels.extend(text.lines().map(|l| l.trim().to_string()).filter(|l| !l.is_empty()));
    }
    if let Some(sidecar) = read_sidecar(dir) {
        rels.extend(sidecar.files.into_iter().map(|f| f.path));
    }
    let mut removed = 0usize;
    let mut failed: Option<String> = None;
    for rel in rels {
        if rel.split('/').any(|c| c == "..") || rel.starts_with('/') {
            continue;
        }
        let plain = dir.join(&rel);
        if !locked_path(&plain).is_file() {
            continue;
        }
        match std::fs::remove_file(&plain) {
            Ok(()) => removed += 1,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => failed = Some(format!("Could not remove unlocked copy {rel}: {e}")),
        }
    }
    if let Some(e) = failed {
        return Err(e);
    }
    let _ = std::fs::remove_file(dir.join(UNLOCKED_MARKER));
    Ok(removed)
}

/// Decrypts the first page of a locked file in memory and returns its first two bytes.
async fn locked_file_magic(
    xvd: &XvdFile,
    locked: &Path,
    file: &KeepEncryptedFile,
    key: [u8; 32],
) -> Result<[u8; 2], String> {
    let seg = SegmentFile {
        offset: file.offset,
        length: file.length.min(4096),
        data_hashs: vec![],
        keep_encrypted: true,
    };
    let mut input = tokio::fs::File::open(locked)
        .await
        .map_err(|e| format!("Failed to open {}: {e}", file.path))?;
    let mut page: Vec<u8> = Vec::with_capacity(4096);
    xvd.mount_mem_fd(&mut input, &mut page, &seg, key, |_, _| {})
        .await
        .map_err(|e| format!("Failed to decrypt {}: {e}", file.path))?;
    if page.len() < 2 {
        return Err(format!("{} is empty", file.path));
    }
    Ok([page[0], page[1]])
}

/// Fetches the content key for `content_id` with the signed-in account's licence.
async fn launch_content_key(
    st: &XodusState,
    content_id: &str,
    market: &str,
) -> Result<[u8; 32], String> {
    let (dev_key, game_splicense) = fetch_splicense(&st.client, &st.tokens, content_id, market).await?;
    let (_, content_key) = game_splicense
        .content_keys
        .into_iter()
        .next()
        .ok_or_else(|| "Missing content key in SPLicense".to_string())?;
    let full_key = content_key
        .unpack(&dev_key)
        .map_err(|e| format!("Failed to unpack content key: {e}"))?;
    Ok(*full_key)
}

/// Before a launch: fetches the game's licence through the signed-in Xbox
/// account and decrypts each keep_encrypted file next to its locked copy.
/// A folder with no sidecar has nothing kept encrypted and returns 0.
#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_prepare_launch(
    game_dir: *const c_char,
    market: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let Some(dir) = cstr_opt(game_dir) else {
        set_err(error, "Missing game folder");
        return -1;
    };
    let dir = PathBuf::from(dir);
    let mkt = cstr_opt(market).unwrap_or_else(|| "US".to_string());
    // Leftovers of an earlier session first.
    if let Err(e) = relock_dir(&dir) {
        set_err(error, e);
        return -1;
    }
    let Some(sidecar) = read_sidecar(&dir) else {
        return 0;
    };
    if sidecar.files.is_empty() {
        return 0;
    }
    let st = match state() {
        Ok(s) => s,
        Err(e) => {
            set_err(error, e);
            return -1;
        }
    };
    if let Err(e) = ensure_device(st) {
        set_err(error, e);
        return -1;
    }

    let res: Result<usize, String> = guarded(st, async {
        let mut header = tokio::fs::File::open(dir.join(HEADER_CACHE))
            .await
            .map_err(|e| format!("The game's package header is missing ({e}); reinstall the game"))?;
        let xvd = XvdFile::parse(&mut header)
            .await
            .map_err(|e| format!("Failed to parse the game's package header: {e}"))?;
        let content_id = xvd.content_id().to_string();
        if !sidecar.content_id.is_empty() && !sidecar.content_id.eq_ignore_ascii_case(&content_id) {
            return Err("The game's package header does not match its install; reinstall the game".to_string());
        }

        let key = launch_content_key(st, &content_id, &mkt)
            .await
            .map_err(|e| format!("Xbox licence check failed: {e}"))?;

        // The marker lists every copy before it is written, so a crash part-way
        // still leaves a list for relock_dir.
        let listing: String = sidecar.files.iter().map(|f| format!("{}\n", f.path)).collect();
        std::fs::write(dir.join(UNLOCKED_MARKER), listing)
            .map_err(|e| format!("Failed to write {UNLOCKED_MARKER}: {e}"))?;

        for file in &sidecar.files {
            if file.path.split('/').any(|c| c == "..") {
                return Err(format!("Refusing unsafe path {}", file.path));
            }
            let plain = dir.join(&file.path);
            let locked = locked_path(&plain);
            let seg = SegmentFile {
                offset: file.offset,
                length: file.length,
                data_hashs: vec![],
                keep_encrypted: true,
            };
            let mut input = tokio::fs::File::open(&locked)
                .await
                .map_err(|e| format!("Locked file {} is missing: {e}; reinstall the game", file.path))?;
            let (errors, write_errors) = tokio::sync::mpsc::unbounded_channel();
            let plain_file = OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(true)
                .open(&plain)
                .await
                .map_err(|e| format!("Failed to create {}: {e}", file.path))?;
            let mut output = ReportingFile { file: plain_file, errors };
            or_write_error(xvd.mount_mem_fd(&mut input, &mut output, &seg, key, |_, _| {}), write_errors)
                .await?
                .map_err(|e| format!("Failed to decrypt {}: {e}", file.path))?;
            output
                .flush()
                .await
                .map_err(|e| write_error_text(&e))?;
            if file.path.to_ascii_lowercase().ends_with(".exe") {
                use std::io::Read as _;
                let mut magic = [0u8; 2];
                std::fs::File::open(&plain)
                    .and_then(|mut f| f.read_exact(&mut magic))
                    .map_err(|e| format!("Failed to read {}: {e}", file.path))?;
                if &magic != b"MZ" {
                    return Err(format!(
                        "{} did not decrypt to a Windows program (licence or package mismatch)",
                        file.path
                    ));
                }
            }
        }
        Ok(sidecar.files.len())
    });

    match res {
        Ok(_) => 0,
        Err(e) => {
            let _ = relock_dir(&dir);
            set_err(error, e);
            -1
        }
    }
}

/// After a session (and at app start): deletes the unlocked copies. Idempotent.
#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_finish_launch(
    game_dir: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let Some(dir) = cstr_opt(game_dir) else {
        set_err(error, "Missing game folder");
        return -1;
    };
    match relock_dir(Path::new(&dir)) {
        Ok(n) => n as i32,
        Err(e) => {
            set_err(error, e);
            -1
        }
    }
}

trait EqIgnoreAsciiExt {
    fn eq_some_ignore_ascii_case(&self, other: &str) -> bool;
}
impl EqIgnoreAsciiExt for Option<&str> {
    fn eq_some_ignore_ascii_case(&self, other: &str) -> bool {
        self.map(|s| s.eq_ignore_ascii_case(other)).unwrap_or(false)
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn madeira_xodus_install_game(
    product_id: *const c_char,
    destination: *const c_char,
    market: *const c_char,
    progress: Option<MadeiraXodusProgressCallback>,
    context: *mut c_void,
    cancel_flag: *const i32,
    out_manifest_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let st = match state() {
        Ok(s) => s,
        Err(e) => {
            set_err(error, e);
            return -1;
        }
    };

    let Some(pid) = cstr_opt(product_id) else {
        set_err(error, "Missing product_id");
        return -1;
    };
    let Some(dest) = cstr_opt(destination) else {
        set_err(error, "Missing destination");
        return -1;
    };
    let mkt = cstr_opt(market).unwrap_or_else(|| "US".to_string());
    if let Err(e) = ensure_device(st) {
        set_err(error, e);
        return -1;
    }
    let ctx_usize = context as usize;
    let cancel_usize = cancel_flag as usize;

    let report = |done: u64, total: u64, status: &str| {
        if let Some(cb) = progress {
            if let Ok(c) = CString::new(status) {
                cb(ctx_usize as *mut c_void, done, total, c.as_ptr());
            }
        }
    };

    let is_cancelled = || -> bool {
        if cancel_usize == 0 {
            return false;
        }
        unsafe { std::ptr::read_volatile(cancel_usize as *const i32) != 0 }
    };

    let install = async {
        report(0, 0, "Resolving Xbox package...");
        let content_id = resolve_content_id(&st.client, &pid, &mkt).await?;
        let pkg = fetch_package_details(&st.client, &st.tokens, &content_id).await?;
        let file = pkg
            .package_files
            .iter()
            .find(|p| p.file_name.ends_with(".msixvc"))
            .ok_or_else(|| "No .msixvc file found in package".to_string())?;
        let cdn_root = file
            .cdn_root_paths
            .first()
            .ok_or_else(|| "Missing CDN root path".to_string())?;
        let url = format!("{cdn_root}{}", file.relative_url);

        report(0, 0, "Reading MSIXVC metadata...");
        let out_path = Path::new(&dest);
        std::fs::create_dir_all(out_path).map_err(|e| format!("Failed to create destination: {e}"))?;
        let cache_path = out_path.join(".xodus-streaming-tmp.msixvc");
        let final_path = out_path.join(".xodus-streaming.msixvc");

        let http_file = streaming::HttpRead::open(st.client.clone(), &url, None::<fn(u64, u64)>)
            .await
            .map_err(|e| format!("Failed to open MSIXVC stream: {e}"))?;
        let total_stream_len = http_file.len();

        let mut remote_file = streaming::PrefixCacheFile::new(http_file, total_stream_len, cache_path.clone())
            .await
            .map_err(|e| format!("Failed to cache MSIXVC header: {e}"))?;
        let remote_xvd = XvdFile::parse(&mut remote_file)
            .await
            .map_err(|e| format!("Failed to parse XVD header: {e}"))?;

        let mut rfiles: HashMap<String, SegmentFile> = HashMap::new();
        let pkg_files = remote_xvd
            .parse_user_package_files(&mut remote_file)
            .await
            .map_err(|e| format!("Failed to parse package files: {e}"))?;
        for (k, v) in &pkg_files {
            if k == "SegmentMetadata.bin" {
                rfiles = remote_xvd
                    .parse_segment_metadata(&mut remote_file, v)
                    .await
                    .map_err(|e| format!("Failed to parse segment metadata: {e}"))?;
            }
        }
        let ntfs_files = remote_xvd
            .parse_ntfs_segment_metadata(&mut remote_file, !rfiles.is_empty())
            .await
            .map_err(|e| format!("Failed to parse NTFS metadata: {e}"))?;
        rfiles.extend(ntfs_files);

        report(0, 0, "Acquiring Xbox content license...");
        let (dev_key, game_splicense) =
            fetch_splicense(&st.client, &st.tokens, &remote_xvd.content_id().to_string(), &mkt).await?;
        let (_, content_key) = game_splicense
            .content_keys
            .into_iter()
            .next()
            .ok_or_else(|| "Missing content key in SPLicense".to_string())?;
        let full_key = content_key
            .unpack(&dev_key)
            .map_err(|e| format!("Failed to unpack content key: {e}"))?;

        // A name in the package must not lead out of the game's folder.
        if let Some(bad) = rfiles.keys().find(|n| package_rel_path(n).split('/').any(|c| c == "..")) {
            return Err(format!("Refusing unsafe path {bad}"));
        }
        let total_bytes: u64 = rfiles.values().map(|v| v.length).sum();
        // xbox-launch-unlock: files kept encrypted on disk (as upstream Xodus) and where they sit in the package.
        let mut kept: Vec<KeepEncryptedFile> = rfiles
            .iter()
            .filter(|(_, v)| v.keep_encrypted)
            .map(|(n, v)| KeepEncryptedFile {
                path: package_rel_path(n),
                offset: v.offset,
                length: v.length,
            })
            .collect();
        kept.sort_by(|a, b| a.path.cmp(&b.path));
        let content_id = remote_xvd.content_id().to_string();
        let done_bytes = Arc::new(std::sync::atomic::AtomicU64::new(0));
        report(0, total_bytes, "Downloading & extracting...");

        // A stopped download goes on with the files that are missing, as long as Xbox still
        // offers the same package.
        let partial_path = out_path.join(".xodus-partial");
        let partial_id = format!("{} {total_stream_len}", file.relative_url);
        let resuming = download_safe()
            && std::fs::read_to_string(&partial_path).is_ok_and(|s| s == partial_id);
        if !resuming {
            std::fs::write(&partial_path, &partial_id)
                .map_err(|e| format!("Failed to write to the game's folder: {e}"))?;
        }

        // A file older than the marker is from an earlier build of the game: it is fetched again.
        let started = std::fs::metadata(&partial_path).and_then(|m| m.modified()).ok();

        let remote_xvd_ref = &remote_xvd;
        let jobs: Vec<(String, SegmentFile)> = rfiles
            .into_iter()
            .map(|(n, v)| {
                (
                    n,
                    SegmentFile {
                        offset: v.offset,
                        length: v.length,
                        data_hashs: vec![],
                        keep_encrypted: v.keep_encrypted,
                    },
                )
            })
            .collect();

        let work = stream::iter(jobs.into_iter().map(Ok::<_, String>))
            .try_for_each_concurrent(4, |(name, seg)| {
                let client = st.client.clone();
                let url = url.clone();
                let done_bytes = done_bytes.clone();
                async move {
                    if is_cancelled() {
                        return Err("Download cancelled".to_string());
                    }
                    // xbox-launch-unlock: a keep_encrypted file is stored locked as "<name>.xodusenc".
                    let plain_file = out_path.join(package_rel_path(&name));
                    let whole_file = if seg.keep_encrypted { locked_path(&plain_file) } else { plain_file };
                    // A locked file is stored in whole pages.
                    let stored_length = if seg.keep_encrypted && download_safe() {
                        seg.length.next_multiple_of(4096)
                    } else {
                        seg.length
                    };
                    if resuming
                        && std::fs::metadata(&whole_file).is_ok_and(|m| {
                            m.is_file() && m.len() == stored_length && started.is_some() && m.modified().ok() >= started
                        })
                    {
                        let current = done_bytes.fetch_add(seg.length, Ordering::Relaxed) + seg.length;
                        report(current, total_bytes, "Downloading & extracting...");
                        return Ok(());
                    }
                    // Only a whole file gets its real name.
                    let mut target_file = whole_file.clone().into_os_string();
                    target_file.push(".xodus-part");
                    let target_file = PathBuf::from(target_file);
                    if let Some(parent) = target_file.parent() {
                        std::fs::create_dir_all(parent)
                            .map_err(|e| format!("Failed to create directory for {name}: {e}"))?;
                    }
                    let mut max_pos_reported = 0u64;
                    let mut last_err: Option<String> = None;
                    for attempt in 1..=3u32 {
                        if is_cancelled() {
                            let _ = std::fs::remove_file(&target_file);
                            return Err("Download cancelled".to_string());
                        }
                        let part_file = OpenOptions::new()
                            .create(true)
                            .write(true)
                            .truncate(true)
                            .open(&target_file)
                            .await
                            .map_err(|e| format!("Failed to open {name}: {e}"))?;
                        let (errors, write_errors) = tokio::sync::mpsc::unbounded_channel();
                        let mut fout = ReportingFile { file: part_file, errors };
                        let cb = |pos: u64, _| {
                            if pos > max_pos_reported {
                                let delta = pos - max_pos_reported;
                                max_pos_reported = pos;
                                let current = done_bytes.fetch_add(delta, Ordering::Relaxed) + delta;
                                report(current, total_bytes, "Downloading & extracting...");
                            }
                        };
                        let download = remote_xvd_ref.download_file_http(&client, &url, &mut fout, &seg, *full_key, cb);
                        match or_write_error(download, write_errors).await? {
                            Ok(_) => {
                                fout.flush()
                                    .await
                                    .map_err(|e| write_error_text(&e))?;
                                std::fs::rename(&target_file, &whole_file)
                                    .map_err(|e| format!("Failed to finish {name}: {e}"))?;
                                last_err = None;
                                break;
                            }
                            Err(e) => {
                                last_err = Some(format!("{e}"));
                                drop(fout);
                                let _ = std::fs::remove_file(&target_file);
                                if attempt < 3 {
                                    tokio::time::sleep(std::time::Duration::from_millis(
                                        500 * attempt as u64,
                                    ))
                                    .await;
                                }
                            }
                        }
                    }
                    if let Some(err) = last_err {
                        return Err(format!("Failed to extract {name}: {err}"));
                    }
                    Ok(())
                }
            });
        // Xodus retries a file without end when the network is gone or the disk is full, so
        // Pause and Cancel must also stop the files that are being written now.
        tokio::select! {
            done = work => done?,
            _ = async {
                while !is_cancelled() {
                    tokio::time::sleep(std::time::Duration::from_millis(250)).await;
                }
            } => return Err("Download cancelled".to_string()),
        }

        if is_cancelled() {
            return Err("Download cancelled".to_string());
        }

        let _ = std::fs::remove_file(&final_path);
        let _ = std::fs::rename(&cache_path, &final_path);

        // xbox-launch-unlock: what launch has to unlock (madeira_xodus_prepare_launch).
        let _ = std::fs::remove_file(out_path.join(UNLOCKED_MARKER));
        if kept.is_empty() {
            let _ = std::fs::remove_file(out_path.join(SIDECAR_NAME));
        } else {
            let sidecar = KeepEncryptedSidecar {
                version: 1,
                product_id: pid.clone(),
                content_id: content_id.clone(),
                files: kept.clone(),
            };
            let bytes = serde_json::to_vec_pretty(&sidecar)
                .map_err(|e| format!("Failed to write {SIDECAR_NAME}: {e}"))?;
            std::fs::write(out_path.join(SIDECAR_NAME), bytes)
                .map_err(|e| format!("Failed to write {SIDECAR_NAME}: {e}"))?;
        }
        // Last: until here a failure (the sidecar, on a full disk) goes on with the files that are there.
        let _ = std::fs::remove_file(&partial_path);

        let launch_exe = find_launch_exe(out_path).unwrap_or_else(|| "gamelaunchhelper.exe".to_string());
        let launch_rel = package_rel_path(&launch_exe);
        if let Some(locked_exe) = kept.iter().find(|f| f.path.eq_ignore_ascii_case(&launch_rel)) {
            // The program stays locked: check its first page decrypts to MZ in memory only.
            let magic = locked_file_magic(
                &remote_xvd,
                &locked_path(&out_path.join(&locked_exe.path)),
                locked_exe,
                *full_key,
            )
            .await?;
            if &magic != b"MZ" {
                return Err(format!(
                    "Launch executable '{launch_exe}' did not decrypt to a Windows PE executable (got {:02X} {:02X}); package may be corrupted",
                    magic[0], magic[1]
                ));
            }
            return Ok(InstallManifestJson {
                title: String::new(),
                // The package's own spelling: the unlocked copy is written under it.
                launch_exe: locked_exe.path.clone(),
                install_bytes: total_bytes,
            });
        }
        let launch_path = out_path.join(&launch_exe);
        let meta = std::fs::metadata(&launch_path)
            .map_err(|e| format!("Extracted launch executable '{launch_exe}' is missing: {e}"))?;
        if meta.len() < 64 {
            return Err(format!(
                "Extracted launch executable '{launch_exe}' is empty or truncated ({} bytes)",
                meta.len()
            ));
        }
        let mut magic = [0u8; 2];
        {
            use std::io::Read as _;
            let mut f = std::fs::File::open(&launch_path)
                .map_err(|e| format!("Failed to read launch executable '{launch_exe}': {e}"))?;
            f.read_exact(&mut magic)
                .map_err(|e| format!("Failed to read PE header of '{launch_exe}': {e}"))?;
        }
        if &magic != b"MZ" {
            return Err(format!(
                "Extracted launch executable '{launch_exe}' is not a valid Windows PE executable (got {:02X} {:02X} instead of MZ; package may still be encrypted or corrupted)",
                magic[0], magic[1]
            ));
        }
        Ok(InstallManifestJson {
            title: String::new(),
            launch_exe,
            install_bytes: total_bytes,
        })
    };
    // Pause and Cancel also stop the part before the download: the package's header alone can be large.
    let res: Result<InstallManifestJson, String> = guarded(st, async {
        tokio::select! {
            done = install => done,
            _ = async {
                while !(is_cancelled() && download_safe()) {
                    tokio::time::sleep(std::time::Duration::from_millis(250)).await;
                }
            } => Err("Download cancelled".to_string()),
        }
    });

    match res {
        Ok(manifest) => match serde_json::to_string(&manifest) {
            Ok(json) => {
                if !out_manifest_json.is_null() {
                    unsafe { *out_manifest_json = to_c_string(json) };
                }
                0
            }
            Err(e) => {
                set_err(error, format!("Failed to serialize manifest: {e}"));
                -1
            }
        },
        Err(e) => {
            set_err(error, e);
            -1
        }
    }
}

fn encode_ipc_message(magic: u32, msg_type: u16, body: Vec<u8>) -> Vec<u8> {
    let mut buffer = Vec::with_capacity(8 + body.len());
    buffer.extend(magic.to_le_bytes());
    buffer.extend(msg_type.to_le_bytes());
    buffer.extend((body.len() as u16).to_le_bytes());
    buffer.extend(body);
    buffer
}

async fn handle_service_connection(
    mut socket: UnixStream,
    client: reqwest::Client,
    tokens: TokenManager,
) {
    let Ok(Token::Legacy(device_token)) = tokens.get_device_sts_token() else {
        return;
    };
    loop {
        let mut read_magic = [0u8; 4];
        if socket.read_exact(&mut read_magic).await.is_err() {
            return;
        }
        let magic = u32::from_le_bytes(read_magic);
        if magic != XML_MAGIC {
            return;
        }
        let Ok(msg_type_raw) = socket.read_u16_le().await else {
            return;
        };
        let Ok(msg_size) = socket.read_u16_le().await else {
            return;
        };
        let mut buf = vec![0u8; msg_size as usize];
        if socket.read_exact(&mut buf).await.is_err() {
            return;
        }
        let msg_type = XodusMessageType::try_from(msg_type_raw as i32).unwrap_or_default();
        let reply_body = handle_xml_message(&client, &tokens, &device_token, msg_type, buf)
            .await
            .unwrap_or_default();
        let packet = encode_ipc_message(XML_MAGIC, msg_type as u16 + 1, reply_body);
        if socket.write_all(&packet).await.is_err() {
            return;
        }
    }
}

async fn handle_xml_message(
    client: &reqwest::Client,
    tokens: &TokenManager,
    device_token: &LegacyToken,
    message_type: XodusMessageType,
    buffer: Vec<u8>,
) -> Result<Vec<u8>, Box<dyn std::error::Error + Send + Sync>> {
    match message_type {
        XodusMessageType::Ping => Ok(buffer),
        XodusMessageType::MsaTokenRequest => {
            let xml_str = std::str::from_utf8(&buffer)?;
            let req = quick_xml::de::from_str::<MSATokenRequest>(xml_str)?;
            let Token::Legacy(user_sts) = tokens.get_user_sts_token()? else {
                return Ok(vec![]);
            };
            let scope = if req.msa_full_trust {
                "service::user.auth.xboxlive.com::MBI_SSL"
            } else {
                "xboxlive.signin"
            };
            let device_token_resp = xodus::api::live::exchange_device_token(
                client,
                device_token.clone(),
                "{28C08266-F973-4AE6-FFE4-409B249F138F}",
                "scope=service::user.auth.xboxlive.com::MBI_SSL",
                Some(soap::PolicyReference::token_broker()),
            )
            .await;

            let ms_device_rps_token =
                if let Some((Token::Compact(ms_device_token), Ok(lifetime))) =
                    device_token_resp.ok().map(|t| {
                        let expiry = chrono::DateTime::parse_from_rfc3339(&t.lifetime.expires);
                        (t.into(), expiry)
                    })
                {
                    Some((ms_device_token, lifetime.timestamp()))
                } else {
                    None
                };

            let user_token = xodus::api::live::exchange_user_token(
                client,
                user_sts,
                "USERNAME".to_string(),
                device_token.clone(),
                None,
                Some("Silent".to_string()),
                &req.client_id,
                &[
                    (
                        format!("scope={scope}&api-version=2.0&clientid={}", req.client_id),
                        Some(soap::PolicyReference::token_broker()),
                    ),
                    ("http://Passport.NET/tb".to_string(), None),
                ],
            )
            .await?;

            match user_token {
                ExchangeUserTokenOutcome::Issued(
                    soap::BodyContent::RequestSecurityTokenResponseCollection(mut collection),
                ) => {
                    if collection.security_tokens.len() > 1 {
                        if let Some(sts) = collection.security_tokens.pop() {
                            let address = sts.applies_to.endpoint_reference.address.clone();
                            let sts: Token = sts.into();
                            let address = if let Token::Legacy(legacy) = &sts {
                                legacy.key_name.clone().unwrap_or(address)
                            } else {
                                address
                            };
                            let _ = tokens.save_user_token(address, sts);
                        }
                    }
                    if collection.security_tokens.is_empty() {
                        return Ok(vec![]);
                    }
                    let token = collection.security_tokens.remove(0);
                    let expiry = chrono::DateTime::parse_from_rfc3339(&token.lifetime.expires)?;
                    let Token::Compact(user_token) = Token::from(token) else {
                        return Ok(vec![]);
                    };
                    let payload = MSATokenResponse {
                        token: user_token,
                        expiry: expiry.timestamp(),
                        device_expiry: ms_device_rps_token.as_ref().map(|(_, r)| *r).unwrap_or(0),
                        device_rps: ms_device_rps_token
                            .map(|(t, _)| t)
                            .unwrap_or_default(),
                    };
                    let payload = quick_xml::se::to_string(&payload)?;
                    Ok(payload.into_bytes())
                }
                _ => Ok(vec![]),
            }
        }
        _ => Err("Unimplemented Xodus message type".into()),
    }
}

/// mcd2-xbox-store: what a game asks of XStoreQueryLicenseTokenAsync, from the bridge's "LICENSE <game> <id,id,...> <base64 or ->".
struct LicenceAsk {
    game: String,
    products: Vec<String>,
    custom: String,
}

fn parse_licence_ask(rest: &str) -> Option<LicenceAsk> {
    fn is_store_id(id: &str) -> bool {
        id.len() == 12 && id.bytes().all(|b| b.is_ascii_alphanumeric())
    }
    let mut parts = rest.split(' ');
    let (game, products, custom) = (parts.next()?, parts.next()?, parts.next()?);
    let products: Vec<String> = products.split(',').map(str::to_string).collect();
    if parts.next().is_some() || !is_store_id(game) || products.len() > 256 || !products.iter().all(|p| is_store_id(p)) {
        return None;
    }
    let custom = match custom {
        "-" => String::new(),
        coded => {
            use base64::Engine;
            let bytes = base64::engine::general_purpose::STANDARD.decode(coded).ok()?;
            String::from_utf8(bytes).ok()?
        }
    };
    Some(LicenceAsk { game: game.to_string(), products, custom })
}

/// Microsoft's answer: its token, or the reason's short code. Only a plain, non-empty word counts as a token.
fn licence_token_from(status: u16, body: &[u8]) -> Result<String, String> {
    let json: serde_json::Value = serde_json::from_slice(body).unwrap_or_default();
    let token = json.get("licenseToken").and_then(|v| v.as_str()).unwrap_or("");
    if status == 200 && !token.is_empty() && token.len() <= 60_000 && token.bytes().all(|b| b.is_ascii_graphic()) {
        return Ok(token.to_string());
    }
    let code: String = json
        .get("code")
        .or_else(|| json.pointer("/error/code"))
        .and_then(|v| v.as_str())
        .unwrap_or("none")
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .take(40)
        .collect();
    Err(format!("http={status} code={code}"))
}

/// The licence token for the products a game names, from Microsoft's licensing service and with the player's own sign-in.
/// Microsoft decides what the player owns; nothing is added, kept or made up here. The request is the one xodus sends
/// (licensing::content::get_license_token), sent from here so that a refusal says why. When Microsoft refuses the list, a
/// second try leaves out what its own catalog doesn't know (icex/ferestre PR 75: Minecraft Dungeons II asks for one such).
async fn store_licence_token(client: &reqwest::Client, tokens: &TokenManager, ask: LicenceAsk) -> Result<String, String> {
    let (device, player, ticket_reference) = licensing_tickets(client, tokens).await?;
    let mut products = ask.products;
    for second in [false, true] {
        if second {
            let listed = listed_products(client, &products).await?;
            if listed.is_empty() || listed.len() == products.len() {
                break;
            }
            eprintln!("[xbox-store] {} of {} products are not in the Store's catalog, asking without them", products.len() - listed.len(), products.len());
            products = listed;
        }
        let answer = client
            .post("https://licensing.mp.microsoft.com/v8.0/licenseToken")
            .timeout(std::time::Duration::from_secs(20))
            .header("from", "XboxLicenseManager")
            .header("Authorization", device.clone())
            .header("user-agent", "XboxLm-PC/Microsoft.GamingServices_32.107.4002.0_x64__8wekyb3d8bbwe")
            .json(&xodus::models::licensing::LicenseTokenRequest {
                parent_product_id: ask.game.clone(),
                enforce_sellable_by: true,
                related_product_ids: products.clone(),
                custom_developer_string: ask.custom.clone(),
                beneficiaries: vec![xodus::models::licensing::LicenseUserIdentity {
                    identity_type: "Msa".to_string(),
                    identity_value: player.clone(),
                    local_ticket_reference: ticket_reference.clone(),
                }],
            })
            .send()
            .await
            .map_err(|_| "Microsoft's licensing service could not be reached".to_string())?;
        let status = answer.status().as_u16();
        let body = answer.bytes().await.map_err(|_| "the answer broke off".to_string())?;
        match licence_token_from(status, &body) {
            Ok(token) => {
                eprintln!("[xbox-store] licence token ok, products={} bytes={}", products.len(), token.len());
                return Ok(token);
            }
            Err(why) => {
                eprintln!("[xbox-store] licence token refused, products={} {why}", products.len());
                if !(400..500).contains(&status) {
                    break;
                }
            }
        }
    }
    Err("no licence token".to_string())
}

/// Those of `products` that the Store's public catalog knows, in the same order.
async fn listed_products(client: &reqwest::Client, products: &[String]) -> Result<Vec<String>, String> {
    let url = format!(
        "https://displaycatalog.mp.microsoft.com/v7.0/products?bigIds={}&market=US&languages=en-US,neutral",
        products.join(",")
    );
    let json: serde_json::Value = client
        .get(url)
        .timeout(std::time::Duration::from_secs(20))
        .send()
        .await
        .and_then(|answer| answer.error_for_status())
        .map_err(|_| "the Store's catalog could not be read".to_string())?
        .json()
        .await
        .map_err(|_| "the Store's catalog could not be read".to_string())?;
    Ok(keep_listed(products, &json))
}

fn keep_listed(products: &[String], catalog: &serde_json::Value) -> Vec<String> {
    let known: Vec<&str> = catalog
        .get("Products")
        .and_then(|v| v.as_array())
        .map(|list| list.iter().filter_map(|p| p.get("ProductId").and_then(|id| id.as_str())).collect())
        .unwrap_or_default();
    products.iter().filter(|p| known.iter().any(|k| k.eq_ignore_ascii_case(p))).cloned().collect()
}

fn relying_party_for_url(url: &str) -> &'static str {
    let lower = url.to_ascii_lowercase();
    if lower.contains("licensing.xboxlive.com") || lower.contains("mp.microsoft.com") {
        "http://licensing.xboxlive.com"
    } else if xbox_service_rp_on() && lower.contains("playfabapi.com") {
        "http://playfab.xboxlive.com/"
    } else if xbox_service_rp_on() && lower.contains("api.minecraftservices.com") {
        "rp://api.minecraftservices.com/"
    } else {
        "http://xboxlive.com"
    }
}

/// xbox-playfab-token: PlayFab and Minecraft's own service each take only an XSTS token made for them (the slash is part
/// of the name). Before, a game got the plain Xbox one for both, which they refuse.
/// Off: env.MADEIRA_XBOX_SERVICE_RP = 0.
fn xbox_service_rp_on() -> bool {
    std::env::var("MADEIRA_XBOX_SERVICE_RP").map_or(true, |v| v != "0")
}

/// The server's name in a game's token request, for the log: never the path, query or sign-in part of the address.
fn host_for_log(url: &str) -> String {
    let rest = url.split_once("://").map_or(url, |(_, r)| r);
    let host = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = host.rsplit('@').next().unwrap_or("").split(':').next().unwrap_or("");
    host.chars().filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-')).take(80).collect()
}

/// One log line for each server and result a game's token requests met, 40 lines at most.
fn log_token_request(url: &str, rp: &str, result: &str) {
    static SEEN: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());
    let line = format!("{} rp={rp} {result}", host_for_log(url));
    if let Ok(mut seen) = SEEN.lock()
        && seen.len() < 40
        && !seen.contains(&line)
    {
        eprintln!("[xbox-bridge] token for {line} rev=xbox-playfab-token");
        seen.push(line);
    }
}

fn encode_ts_path(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for b in raw.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'/') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

async fn get_xbl_auth_and_xuid(
    client: &reqwest::Client,
    tokens: &TokenManager,
    backend: &FileTokenBackend,
) -> Result<(String, String), String> {
    let xuid = backend
        .get("xbox-xuid")
        .ok()
        .flatten()
        .and_then(|b| String::from_utf8(b).ok())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "ERR no xuid\n".to_string())?;
    let (Token::Legacy(dev), Token::Legacy(usr)) = (
        tokens.get_device_sts_token().map_err(|_| "ERR not signed in\n".to_string())?,
        tokens.get_user_sts_token().map_err(|_| "ERR not signed in\n".to_string())?,
    ) else {
        return Err("ERR not signed in\n".to_string());
    };
    let (hdr, _) = xsts_safe(client, dev, usr, "http://xboxlive.com")
        .await
        .map_err(|e| {
            eprintln!("[xbox-bridge] {e}");
            "ERR xsts refused\n".to_string()
        })?;
    if hdr.is_empty() {
        return Err("ERR empty xsts\n".to_string());
    }
    Ok((xuid, hdr))
}

async fn handle_tcp_bridge(
    stream: TcpStream,
    client: reqwest::Client,
    tokens: TokenManager,
    backend: Arc<FileTokenBackend>,
    key: String,
) {
    let (read_half, mut write_half) = stream.into_split();
    let mut reader = BufReader::new(read_half);
    let mut line = String::new();
    while reader.read_line(&mut line).await.unwrap_or(0) > 0 {
        let full = line.trim();
        // camhawk (Madeira): every line must start with "<key> "; otherwise drop the connection.
        let trimmed = match full.split_once(' ') {
            Some((k, rest)) if k.len() == key.len()
                && k.bytes().zip(key.bytes()).fold(0u8, |acc, (a, b)| acc | (a ^ b)) == 0 => rest,
            _ => {
                let _ = write_half.write_all(b"ERR unauthorized\n").await;
                break;
            }
        };
        // "XSTSD": the same, with the device named in the tokens of the two services that need it (mcd2-xbox-online).
        let reply = if let Some((with_device, url)) = trimmed
            .strip_prefix("XSTS ")
            .map(|url| (false, url))
            .or_else(|| trimmed.strip_prefix("XSTSD ").map(|url| (true, url)))
        {
            match (tokens.get_device_sts_token(), tokens.get_user_sts_token()) {
                (Ok(Token::Legacy(dev)), Ok(Token::Legacy(usr))) => {
                    let mut rp = relying_party_for_url(url);
                    let device = if with_device && (rp.contains("playfab") || rp.starts_with("rp://")) {
                        xbox_device_token(&client).await
                    } else {
                        None
                    };
                    let named = device.is_some();
                    let mut got = xsts_safe_for(&client, dev, usr, rp, device).await;
                    // Refused with the device named: without it, as before.
                    if named
                        && got.is_err()
                        && let (Ok(Token::Legacy(dev)), Ok(Token::Legacy(usr))) =
                            (tokens.get_device_sts_token(), tokens.get_user_sts_token())
                    {
                        log_token_request(url, rp, "refused with the device named, trying without");
                        got = xsts_safe(&client, dev, usr, rp).await;
                    } else if named {
                        log_token_request(url, rp, "names the device");
                    }
                    // Refused for the service's own name: the plain Xbox token, as before.
                    if got.is_err()
                        && (rp.contains("playfab") || rp.starts_with("rp://"))
                        && let (Ok(Token::Legacy(dev)), Ok(Token::Legacy(usr))) =
                            (tokens.get_device_sts_token(), tokens.get_user_sts_token())
                    {
                        log_token_request(url, rp, "refused, trying the plain Xbox token");
                        rp = "http://xboxlive.com";
                        got = xsts_safe(&client, dev, usr, rp).await;
                    }
                    match got {
                        Ok((hdr, _)) if !hdr.is_empty() => {
                            log_token_request(url, rp, "ok");
                            format!("OK {hdr}\n")
                        }
                        Ok(_) => {
                            log_token_request(url, rp, "empty");
                            "ERR empty xsts\n".to_string()
                        }
                        Err(e) => {
                            log_token_request(url, rp, "refused");
                            eprintln!("[xbox-bridge] {e}");
                            "ERR xsts refused\n".to_string()
                        }
                    }
                }
                _ => "ERR not signed in\n".to_string(),
            }
        } else if let Some(rest) = trimmed.strip_prefix("LICENSE ") {
            match parse_licence_ask(rest) {
                // Its own task: a panic inside xodus becomes an error for the game, as in xsts_safe.
                Some(ask) => {
                    let (client, tokens) = (client.clone(), tokens.clone());
                    match tokio::spawn(async move { store_licence_token(&client, &tokens, ask).await }).await {
                        Ok(Ok(token)) => format!("OK {token}\n"),
                        Ok(Err(e)) => {
                            eprintln!("[xbox-store] {e}");
                            "ERR no licence token\n".to_string()
                        }
                        Err(_) => "ERR no licence token\n".to_string(),
                    }
                }
                None => "ERR bad request\n".to_string(),
            }
        } else if let Some(scope) = trimmed.strip_prefix("MSA ") {
            match (tokens.get_device_sts_token(), tokens.get_user_sts_token()) {
                (Ok(Token::Legacy(dev)), Ok(Token::Legacy(usr))) => {
                    let sc = if scope.is_empty() { "xboxlive.signin" } else { scope };
                    let outcome = xodus::api::live::exchange_user_token(
                        &client,
                        usr,
                        "USERNAME".to_string(),
                        dev,
                        None,
                        Some("Silent".to_string()),
                        "{28C08266-F973-4AE6-FFE4-409B249F138F}",
                        &[(
                            format!("scope={sc}&api-version=2.0"),
                            Some(soap::PolicyReference::token_broker()),
                        )],
                    )
                    .await;
                    match outcome {
                        Ok(ExchangeUserTokenOutcome::Issued(
                            soap::BodyContent::RequestSecurityTokenResponseCollection(mut col),
                        )) if !col.security_tokens.is_empty() => {
                            let tok = Token::from(col.security_tokens.remove(0));
                            if let Token::Compact(t) = tok {
                                format!("OK {t}\n")
                            } else {
                                "ERR non-compact token\n".to_string()
                            }
                        }
                        _ => "ERR msa exchange failed\n".to_string(),
                    }
                }
                _ => "ERR not signed in\n".to_string(),
            }
        } else if let Some(scid) = trimmed.strip_prefix("GSAVE_LIST ") {
            let scid = scid.trim();
            if scid.is_empty() {
                "ERR bad scid\n".to_string()
            } else {
                match get_xbl_auth_and_xuid(&client, &tokens, &backend).await {
                    Ok((xuid, hdr)) => {
                        let list_url = format!(
                            "https://titlestorage.xboxlive.com/connectedstorage/users/xuid({xuid})/scids/{scid}"
                        );
                        match client
                            .get(&list_url)
                            .header("Authorization", &hdr)
                            .header("x-xbl-contract-version", "107")
                            .header("Accept", "application/json, */*")
                            .send()
                            .await
                        {
                            Ok(resp) if resp.status() == reqwest::StatusCode::NOT_FOUND => {
                                "OK\n".to_string()
                            }
                            Ok(resp) if resp.status().is_success() => {
                                use base64::Engine as _;
                                let val: serde_json::Value =
                                    resp.json().await.unwrap_or(serde_json::Value::Null);
                                // Half a list must not look like a whole one: the game would start a new save.
                                let mut incomplete = val.is_null();
                                let mut items = Vec::new();
                                if let Some(arr) = val.get("blobs").and_then(|v| v.as_array()) {
                                    for item in arr {
                                        let Some(fname) =
                                            item.get("fileName").and_then(|v| v.as_str())
                                        else {
                                            continue;
                                        };
                                        let cloud_ts = item
                                            .get("clientFileTime")
                                            .and_then(|v| v.as_str())
                                            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
                                            .map(|dt| dt.timestamp())
                                            .unwrap_or(0);
                                        let container = fname
                                            .strip_suffix(",savedgame")
                                            .or_else(|| fname.strip_suffix(",SAVEDGAME"))
                                            .unwrap_or(fname)
                                            .trim_matches('/');
                                        if container.is_empty() {
                                            continue;
                                        }
                                        let enc_fname = encode_ts_path(fname);
                                        let atoms_url = format!(
                                            "https://titlestorage.xboxlive.com/connectedstorage/users/xuid({xuid})/scids/{scid}/{enc_fname}"
                                        );
                                        if let Ok(aresp) = client
                                            .get(&atoms_url)
                                            .header("Authorization", &hdr)
                                            .header("x-xbl-contract-version", "107")
                                            .header("Accept", "application/json, */*")
                                            .send()
                                            .await
                                            && aresp.status().is_success()
                                        {
                                            let aval: serde_json::Value =
                                                aresp.json().await.unwrap_or(serde_json::Value::Null);
                                            incomplete |= aval.is_null();
                                            if let Some(atoms) =
                                                aval.get("atoms").and_then(|v| v.as_object())
                                            {
                                                for (atom_name, atom_id_val) in atoms {
                                                    if let Some(atom_id) = atom_id_val.as_str() {
                                                        let rel = format!("{container}/{atom_name}");
                                                        let b64_rel = base64::engine::general_purpose::STANDARD
                                                            .encode(rel.as_bytes());
                                                        let b64_atom = base64::engine::general_purpose::STANDARD
                                                            .encode(atom_id.as_bytes());
                                                        items.push(format!("{b64_rel}|{b64_atom}|{cloud_ts}"));
                                                    }
                                                }
                                            }
                                        } else {
                                            incomplete = true;
                                        }
                                    }
                                }
                                if incomplete {
                                    "ERR list incomplete\n".to_string()
                                } else if items.is_empty() {
                                    "OK\n".to_string()
                                } else {
                                    format!("OK {}\n", items.join(" "))
                                }
                            }
                            Ok(resp) => format!("ERR http {}\n", resp.status().as_u16()),
                            Err(_) => "ERR network\n".to_string(),
                        }
                    }
                    Err(e) => e,
                }
            }
        } else if let Some(rest) = trimmed.strip_prefix("GSAVE_GET ") {
            let mut parts = rest.splitn(2, ' ');
            let scid = parts.next().unwrap_or("").trim();
            let b64_atom = parts.next().unwrap_or("").trim();
            use base64::Engine as _;
            match base64::engine::general_purpose::STANDARD.decode(b64_atom) {
                Ok(atom_bytes) if !scid.is_empty() => {
                    let atom_id = String::from_utf8_lossy(&atom_bytes);
                    let enc_atom = encode_ts_path(&atom_id);
                    match get_xbl_auth_and_xuid(&client, &tokens, &backend).await {
                        Ok((xuid, hdr)) => {
                            let url = format!(
                                "https://titlestorage.xboxlive.com/connectedstorage/users/xuid({xuid})/scids/{scid}/{enc_atom}"
                            );
                            match client
                                .get(&url)
                                .header("Authorization", &hdr)
                                .header("x-xbl-contract-version", "107")
                                .header("Accept", "application/json, */*")
                                .send()
                                .await
                            {
                                Ok(resp) if resp.status().is_success() => {
                                    match resp.bytes().await {
                                        Ok(bytes) => format!(
                                            "OK {}\n",
                                            base64::engine::general_purpose::STANDARD.encode(&bytes)
                                        ),
                                        Err(_) => "ERR read\n".to_string(),
                                    }
                                }
                                Ok(resp) => format!("ERR http {}\n", resp.status().as_u16()),
                                Err(_) => "ERR network\n".to_string(),
                            }
                        }
                        Err(e) => e,
                    }
                }
                _ => "ERR bad args\n".to_string(),
            }
        } else if let Some(rest) = trimmed.strip_prefix("GSAVE_SYNC_CONTAINER ") {
            // Format: GSAVE_SYNC_CONTAINER <scid> <b64_container> <local_ts> [<b64_blob>=<b64_data> ...]
            let mut parts = rest.split_whitespace();
            let scid = parts.next().unwrap_or("");
            let b64_container = parts.next().unwrap_or("");
            let local_ts: i64 = parts.next().unwrap_or("0").parse().unwrap_or(0);
            use base64::Engine as _;
            match base64::engine::general_purpose::STANDARD.decode(b64_container) {
                Ok(cbytes) if !scid.is_empty() => {
                    let container = String::from_utf8_lossy(&cbytes).to_string();
                    let container_file = format!("{container},savedgame");
                    match get_xbl_auth_and_xuid(&client, &tokens, &backend).await {
                        Ok((xuid, hdr)) => {
                            // 1. Conflict check: don't overwrite a strictly newer Xbox cloud save
                            let list_url = format!(
                                "https://titlestorage.xboxlive.com/connectedstorage/users/xuid({xuid})/scids/{scid}"
                            );
                            let mut conflict = false;
                            // (xbox-saves-safe) Without Xbox's list nobody knows whether a newer save is
                            // there, so nothing is replaced; 404 = no saves yet. Off:
                            // env.MADEIRA_XBOX_SAVES_SAFE = 0 (XboxLibrary hands it on).
                            let saves_safe = std::env::var("MADEIRA_XBOX_SAVES_SAFE").map_or(true, |v| v != "0");
                            let mut listed = false;
                            let list = client
                                .get(&list_url)
                                .header("Authorization", &hdr)
                                .header("x-xbl-contract-version", "107")
                                .header("Accept", "application/json, */*")
                                .send()
                                .await;
                            if let Ok(r) = &list {
                                listed = r.status() == reqwest::StatusCode::NOT_FOUND;
                            }
                            if let Ok(lresp) = list
                                && lresp.status().is_success()
                            {
                                let lval: serde_json::Value =
                                    lresp.json().await.unwrap_or(serde_json::Value::Null);
                                listed = !lval.is_null();
                                if let Some(arr) = lval.get("blobs").and_then(|v| v.as_array()) {
                                    for item in arr {
                                        if item.get("fileName").and_then(|v| v.as_str())
                                            == Some(container_file.as_str())
                                        {
                                            let cloud_ts = item
                                                .get("clientFileTime")
                                                .and_then(|v| v.as_str())
                                                .and_then(|s| {
                                                    chrono::DateTime::parse_from_rfc3339(s).ok()
                                                })
                                                .map(|dt| dt.timestamp())
                                                .unwrap_or(0);
                                            if cloud_ts > local_ts && local_ts > 0 {
                                                conflict = true;
                                            }
                                        }
                                    }
                                }
                            }
                            if conflict {
                                "ERR conflict\n".to_string()
                            } else if saves_safe && !listed {
                                "ERR list failed\n".to_string()
                            } else {
                                // 2. Best-effort lock acquisition
                                let lock_id = Uuid::new_v4().to_string();
                                let lock_url = format!(
                                    "https://titlestorage.xboxlive.com/connectedstorage/users/xuid({xuid})/scids/{scid}/lock"
                                );
                                let _ = client
                                    .put(&lock_url)
                                    .header("Authorization", &hdr)
                                    .header("x-xbl-contract-version", "107")
                                    .header("Content-Type", "application/json")
                                    .json(&serde_json::json!({ "lockId": lock_id }))
                                    .send()
                                    .await;

                                // 3. Upload each atom and build atoms map
                                let mut atoms_map = serde_json::Map::new();
                                let mut upload_err: Option<String> = None;
                                for pair in parts {
                                    // The name's own base64 padding is '=' too: the separator is the
                                    // first '=' after a whole number of 4-character groups.
                                    let split = pair.find('=').map(|p| p.next_multiple_of(4));
                                    let decoded = split
                                        .and_then(|p| Some((pair.get(..p)?, pair.get(p..)?.strip_prefix('=')?)))
                                        .and_then(|(name, data)| {
                                            let b64 = &base64::engine::general_purpose::STANDARD;
                                            Some((b64.decode(name).ok()?, b64.decode(data).ok()?))
                                        });
                                    // Never write a list of files that lacks one of them.
                                    let Some((nbytes, dbytes)) = decoded else {
                                        upload_err = Some("ERR bad blob\n".to_string());
                                        break;
                                    };
                                    let blob_name = String::from_utf8_lossy(&nbytes).to_string();
                                    let atom_id = Uuid::new_v4().to_string();
                                    let atom_url = format!(
                                        "https://titlestorage.xboxlive.com/connectedstorage/users/xuid({xuid})/scids/{scid}/{atom_id}"
                                    );
                                    match client
                                        .put(&atom_url)
                                        .header("Authorization", &hdr)
                                        .header("x-xbl-contract-version", "107")
                                        .header("Content-Type", "application/octet-stream")
                                        .body(dbytes)
                                        .send()
                                        .await
                                    {
                                        Ok(r) if r.status().is_success() => {
                                            atoms_map.insert(
                                                blob_name,
                                                serde_json::Value::String(atom_id),
                                            );
                                        }
                                        Ok(r) => {
                                            upload_err = Some(format!(
                                                "ERR atom http {}\n",
                                                r.status().as_u16()
                                            ));
                                            break;
                                        }
                                        Err(_) => {
                                            upload_err = Some("ERR atom network\n".to_string());
                                            break;
                                        }
                                    }
                                }

                                let reply = if let Some(err) = upload_err {
                                    err
                                } else {
                                    let enc_c = encode_ts_path(&container_file);
                                    let manifest_url = format!(
                                        "https://titlestorage.xboxlive.com/connectedstorage/users/xuid({xuid})/scids/{scid}/{enc_c}"
                                    );
                                    // The save's own time, not the end of the upload: a save the game wrote
                                    // meanwhile would look older than this one and never go up.
                                    let now = chrono::Utc::now();
                                    let now_iso = chrono::DateTime::from_timestamp(local_ts, 0)
                                        .filter(|t| saves_safe && local_ts > 0 && *t < now)
                                        .unwrap_or(now)
                                        .to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
                                    let body = serde_json::json!({
                                        "atoms": atoms_map,
                                        "displayName": container,
                                        "clientFileTime": now_iso,
                                    });
                                    match client
                                        .put(&manifest_url)
                                        .header("Authorization", &hdr)
                                        .header("x-xbl-contract-version", "107")
                                        .header("Content-Type", "application/json")
                                        .json(&body)
                                        .send()
                                        .await
                                    {
                                        Ok(r) if r.status().is_success() => "OK\n".to_string(),
                                        Ok(r) => format!("ERR manifest http {}\n", r.status().as_u16()),
                                        Err(_) => "ERR manifest network\n".to_string(),
                                    }
                                };

                                // 4. Best-effort lock release
                                let _ = client
                                    .delete(&lock_url)
                                    .header("Authorization", &hdr)
                                    .header("x-xbl-contract-version", "107")
                                    .send()
                                    .await;

                                reply
                            }
                        }
                        Err(e) => e,
                    }
                }
                _ => "ERR bad args\n".to_string(),
            }
        } else {
            "ERR unknown command\n".to_string()
        };
        if write_half.write_all(reply.as_bytes()).await.is_err() {
            break;
        }
        line.clear();
    }
}

#[cfg(test)]
mod licence_token_tests {
    use super::*;

    #[test]
    fn a_request_is_read_whole_or_refused() {
        let ask = parse_licence_ask("9P5786PJB9RP 9NGBVH72D0TQ,ABCDEFGHJK12 eyJhIjoxfQ==").unwrap();
        assert_eq!((ask.game.as_str(), ask.products.len(), ask.custom.as_str()), ("9P5786PJB9RP", 2, "{\"a\":1}"));
        assert_eq!(parse_licence_ask("9P5786PJB9RP 9NGBVH72D0TQ -").unwrap().custom, "");
        for bad in ["", "9P5786PJB9RP", "9P5786PJB9RP 9NGBVH72D0TQ", "9P5786PJB9RP 9NG -", "9P5786PJB9RP 9NGBVH72D0TQ, -", "9P5786PJB9RP 9NGBVH72D0TQ - x", "9P5786PJB9R? 9NGBVH72D0TQ -", "9P5786PJB9RP 9NGBVH72D0TQ %%"] {
            assert!(parse_licence_ask(bad).is_none(), "{bad}");
        }
    }

    #[test]
    fn only_a_real_answer_is_a_token() {
        assert_eq!(licence_token_from(200, br#"{"licenseToken":"aa.bb.cc"}"#).unwrap(), "aa.bb.cc");
        for (status, body) in [
            (200, &br#"{"licenseToken":""}"#[..]),
            (200, br#"{}"#),
            (200, br#"{"licenseToken":"a b"}"#),
            (200, b"<html>"),
            (403, br#"{"licenseToken":"aa.bb.cc"}"#),
        ] {
            assert!(licence_token_from(status, body).is_err());
        }
        assert_eq!(licence_token_from(400, br#"{"code":"Bad <x>Thing","message":"secret"}"#).unwrap_err(), "http=400 code=BadxThing");
    }

    #[test]
    fn products_the_catalog_does_not_know_are_left_out() {
        let ask = ["AAAAAAAAAAAA".to_string(), "9NGBVH72D0TQ".to_string()];
        assert_eq!(keep_listed(&ask, &serde_json::json!({"Products":[{"ProductId":"aaaaaaaaaaaa"}]})), ["AAAAAAAAAAAA"]);
        assert!(keep_listed(&ask, &serde_json::json!({})).is_empty());
    }

    #[test]
    fn the_device_is_named_only_when_there_is_one() {
        let body = || xodus::models::xbox::XstsRequest {
            relying_party: Some("rp".into()),
            token_type: Some("JWT".into()),
            properties: xodus::models::xbox::XstsPropertyBag {
                user_tokens: Some(vec!["u".into()]),
                sandbox_id: Some("RETAIL".into()),
                delegation_token: None,
                service_token: None,
            },
        };
        assert_eq!(xsts_request_json(&body(), None), serde_json::to_value(body()).unwrap());
        let named = xsts_request_json(&body(), Some("d".into()));
        assert_eq!((named["Properties"]["DeviceToken"].as_str(), named["Properties"]["UserTokens"][0].as_str()), (Some("d"), Some("u")));
        assert_eq!(device_token_from(200, &serde_json::json!({"Token":"t"})).as_deref(), Some("t"));
        assert_eq!(device_token_from(400, &serde_json::json!({"Token":"t"})), None);
    }
}
