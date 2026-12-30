// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

//! On-device remote pairing for Built-in StikJIT (iOS 27 and later).
//!
//! Madeira plays the computer in iOS 27's device-initiated pairing: it listens
//! on a TCP port, the app advertises that port as a
//! `_remotepairing-pairable-host._tcp` Bonjour service (through NetService, so no
//! multicast entitlement is needed), the user taps "Pair with Madeira" under
//! Settings > Privacy & Security > Developer Mode and types the PIN Madeira
//! shows. The result is the RPPairing plist StikJIT reads.
//!
//! The protocol is idevice's `PairableHost` (MIT, jkcoxson/idevice). This file
//! only binds the listener, hands the advertisement to Swift and returns the
//! pairing file as bytes.
//!
//! The same pairing file also renews Madeira's signing
//! (`madeira_rppairing_install_profile`, app/Madeira/SigningRefresh.swift): a
//! tunnel to the device through LocalDevVPN, as StikJIT opens one, then the
//! new provisioning profile goes to the device's misagent service. The Apple
//! ID sign-in that asks Apple for that profile, for a copy no installer left
//! one for, is in `apple_id`.
//!
//! And it opens Madeira again after a game (`madeira_rppairing_reopen_app`,
//! called by the JIT helper, which outlives the app): through the same tunnel,
//! the device's CoreDevice app service launches the app once it has ended.
//! That order (connect first, wait for the process to be gone, then launch
//! without terminate-existing, and try again when no new process comes back)
//! is from Slashplayed's `relaunch`, Copyright (c) 2026 Straw Dynamics, MIT
//! (THIRD-PARTY-NOTICES.md).

mod apple_id;

use std::ffi::{CStr, CString, c_char, c_void};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpListener};
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use idevice::RsdService;
use idevice::core_device::AppServiceClient;
use idevice::misagent::MisagentClient;
use idevice::remote_pairing::{
    PairableHost, PairableHostInfo, RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::adapter::Adapter;
use idevice::tcp::handle::AdapterHandle;
use tokio::sync::Notify;
use tokio::task::JoinSet;

/// iOS shows the host as a computer; keep this a Mac model identifier.
const HOST_MODEL: &str = "Mac17,7";
/// The name Madeira gives when it connects with a pairing file it holds.
const INSTALL_HOST: &str = "Madeira";

pub struct MadeiraRPPairing {
    port: u16,
    service_name: CString,
    txt: Vec<(CString, CString)>,
    listener: Mutex<Option<TcpListener>>,
    identity: Mutex<Option<(RpPairingFile, PairableHostInfo)>>,
    cancelled: AtomicBool,
    cancel: Notify,
}

pub type MadeiraRPPairingPinCallback = Option<extern "C" fn(pin: *const c_char, context: *mut c_void)>;

#[derive(Clone, Copy)]
struct PinTarget {
    callback: MadeiraRPPairingPinCallback,
    context: *mut c_void,
}
// The context is only handed back to the caller's callback, on the accepting thread.
unsafe impl Send for PinTarget {}
unsafe impl Sync for PinTarget {}

impl PinTarget {
    fn show(&self, pin: String) {
        if let (Some(callback), Ok(pin)) = (self.callback, CString::new(pin)) {
            callback(pin.as_ptr(), self.context);
        }
    }
}

enum Failure {
    Cancelled,
    Error(String),
}

fn set_error(out: *mut *mut c_char, message: impl Into<Vec<u8>>) {
    if !out.is_null() {
        unsafe { *out = CString::new(message).unwrap_or_default().into_raw() };
    }
}

/// Generates a fresh host identity and binds a TCP listener on all IPv4
/// interfaces. Returns NULL on failure, with `*error` set (free it with
/// `madeira_rppairing_string_free`).
///
/// # Safety
/// `name` must be a valid NUL-terminated string. `error` must be NULL or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_new(name: *const c_char, error: *mut *mut c_char) -> *mut MadeiraRPPairing {
    if name.is_null() {
        set_error(error, "missing host name");
        return ptr::null_mut();
    }
    let name = match unsafe { CStr::from_ptr(name) }.to_str() {
        Ok(name) if !name.is_empty() => name.to_string(),
        _ => {
            set_error(error, "invalid host name");
            return ptr::null_mut();
        }
    };

    let listener = match TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0)) {
        Ok(listener) => listener,
        Err(e) => {
            set_error(error, format!("could not open the pairing port: {e}"));
            return ptr::null_mut();
        }
    };
    let port = match listener.local_addr().and_then(|addr| listener.set_nonblocking(true).map(|_| addr.port())) {
        Ok(port) => port,
        Err(e) => {
            set_error(error, format!("could not open the pairing port: {e}"));
            return ptr::null_mut();
        }
    };

    // The device only offers pair-setup to a host it does not recognise, so a
    // new identity per run is intended: the identifier stays the same (it is
    // derived from the name) and the device replaces its record for it.
    let pairing_file = RpPairingFile::generate(&name);
    let host_info = PairableHostInfo::generate(&name, HOST_MODEL);
    let identifier = pairing_file.identifier.clone();
    let txt = host_info
        .mdns_txt_records(&identifier)
        .into_iter()
        .filter_map(|(k, v)| Some((CString::new(k).ok()?, CString::new(v).ok()?)))
        .collect();

    Box::into_raw(Box::new(MadeiraRPPairing {
        port,
        service_name: CString::new(identifier).unwrap_or_default(),
        txt,
        listener: Mutex::new(Some(listener)),
        identity: Mutex::new(Some((pairing_file, host_info))),
        cancelled: AtomicBool::new(false),
        cancel: Notify::new(),
    }))
}

/// # Safety
/// `session` must be a live pointer from `madeira_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_port(session: *const MadeiraRPPairing) -> u16 {
    unsafe { &*session }.port
}

/// The Bonjour service instance name to publish. Owned by the session.
///
/// # Safety
/// `session` must be a live pointer from `madeira_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_service_name(session: *const MadeiraRPPairing) -> *const c_char {
    unsafe { &*session }.service_name.as_ptr()
}

/// # Safety
/// `session` must be a live pointer from `madeira_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_txt_count(session: *const MadeiraRPPairing) -> usize {
    unsafe { &*session }.txt.len()
}

/// TXT record key at `index`, or NULL past the end. Owned by the session.
///
/// # Safety
/// `session` must be a live pointer from `madeira_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_txt_key(session: *const MadeiraRPPairing, index: usize) -> *const c_char {
    unsafe { &*session }.txt.get(index).map_or(ptr::null(), |(k, _)| k.as_ptr())
}

/// TXT record value at `index`, or NULL past the end. Owned by the session.
///
/// # Safety
/// `session` must be a live pointer from `madeira_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_txt_value(session: *const MadeiraRPPairing, index: usize) -> *const c_char {
    unsafe { &*session }.txt.get(index).map_or(ptr::null(), |(_, v)| v.as_ptr())
}

/// Blocks until a device pairs, pairing fails, or `madeira_rppairing_cancel`
/// is called. `pin_callback` runs on this thread with the 6-digit code to show.
///
/// Returns 0 on success (`*out_plist`/`*out_len` hold the RPPairing plist, free
/// with `madeira_rppairing_bytes_free`; `*out_device_name` the device's name),
/// 1 on failure (`*error` set), 2 when cancelled. Call at most once per session.
///
/// # Safety
/// `session` must be a live pointer from `madeira_rppairing_new`; the out
/// pointers must be NULL or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_accept(
    session: *const MadeiraRPPairing,
    pin_callback: MadeiraRPPairingPinCallback,
    pin_context: *mut c_void,
    out_plist: *mut *mut u8,
    out_len: *mut usize,
    out_device_name: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let session = unsafe { &*session };
    let listener = session.listener.lock().ok().and_then(|mut l| l.take());
    let identity = session.identity.lock().ok().and_then(|mut i| i.take());
    let (Some(listener), Some((pairing_file, host_info))) = (listener, identity) else {
        set_error(error, "this pairing session has already been used");
        return 1;
    };

    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(e) => {
            set_error(error, format!("could not start the pairing runtime: {e}"));
            return 1;
        }
    };
    let target = PinTarget { callback: pin_callback, context: pin_context };

    match runtime.block_on(accept(session, listener, pairing_file, host_info, target)) {
        Ok((file, device_name)) => {
            let bytes = file.to_bytes().into_boxed_slice();
            if !out_len.is_null() {
                unsafe { *out_len = bytes.len() };
            }
            if !out_plist.is_null() {
                unsafe { *out_plist = Box::into_raw(bytes) as *mut u8 };
            }
            if !out_device_name.is_null() {
                unsafe { *out_device_name = CString::new(device_name).unwrap_or_default().into_raw() };
            }
            0
        }
        Err(Failure::Cancelled) => 2,
        Err(Failure::Error(message)) => {
            set_error(error, message);
            1
        }
    }
}

async fn attempt(
    stream: tokio::net::TcpStream,
    mut file: RpPairingFile,
    host_info: PairableHostInfo,
    target: PinTarget,
    pin_shown: Arc<AtomicBool>,
) -> Result<(RpPairingFile, String), idevice::IdeviceError> {
    let mut host = PairableHost::new(RpPairingSocket::new_device(stream), host_info);
    let peer = host
        .accept(&mut file, |pin| {
            pin_shown.store(true, Ordering::SeqCst);
            target.show(pin);
            async {}
        })
        .await?;
    Ok((file, peer.name))
}

async fn accept(
    session: &MadeiraRPPairing,
    listener: TcpListener,
    pairing_file: RpPairingFile,
    host_info: PairableHostInfo,
    target: PinTarget,
) -> Result<(RpPairingFile, String), Failure> {
    let listener = tokio::net::TcpListener::from_std(listener)
        .map_err(|e| Failure::Error(format!("could not listen for the device: {e}")))?;
    let pin_shown = Arc::new(AtomicBool::new(false));

    // Every connection is served at once, so one that stays open without
    // speaking cannot keep the device from reaching Madeira.
    let pair = async {
        let mut attempts = JoinSet::new();
        loop {
            tokio::select! {
                connection = listener.accept() => {
                    let (stream, _) = connection
                        .map_err(|e| Failure::Error(format!("could not accept the device's connection: {e}")))?;
                    attempts.spawn(attempt(stream, pairing_file.clone(), host_info.clone(), target, pin_shown.clone()));
                }
                Some(done) = attempts.join_next() => match done {
                    Ok(Ok(paired)) => return Ok(paired),
                    // Failing before the PIN step means it was not the
                    // device's pairing attempt; keep listening.
                    _ if !pin_shown.load(Ordering::SeqCst) => continue,
                    Ok(Err(e)) => return Err(Failure::Error(format!("pairing failed: {e}"))),
                    Err(e) => return Err(Failure::Error(format!("pairing failed: {e}"))),
                },
            }
        }
    };

    if session.cancelled.load(Ordering::SeqCst) {
        return Err(Failure::Cancelled);
    }
    tokio::select! {
        biased;
        _ = session.cancel.notified() => Err(Failure::Cancelled),
        result = pair => result,
    }
}

/// Ends a running or future `madeira_rppairing_accept` with result 2. Safe from
/// any thread, any number of times.
///
/// # Safety
/// `session` must be a live pointer from `madeira_rppairing_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_cancel(session: *const MadeiraRPPairing) {
    let session = unsafe { &*session };
    session.cancelled.store(true, Ordering::SeqCst);
    session.cancel.notify_one();
}

/// # Safety
/// `session` must be NULL or a pointer from `madeira_rppairing_new` whose
/// accept, if any, has returned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_free(session: *mut MadeiraRPPairing) {
    if !session.is_null() {
        drop(unsafe { Box::from_raw(session) });
    }
}

/// Why a profile could not be installed, as `madeira_rppairing_install_profile` returns it.
enum InstallFailure {
    /// Nothing answered at the device's address: LocalDevVPN is off or not routing.
    Unreachable(String),
    /// The device answered and does not accept this pairing file.
    Pairing(String),
    Other(String),
}

impl InstallFailure {
    fn code(&self) -> i32 {
        match self {
            InstallFailure::Unreachable(_) => 1,
            InstallFailure::Pairing(_) => 2,
            InstallFailure::Other(_) => 3,
        }
    }

    fn message(self) -> String {
        match self {
            InstallFailure::Unreachable(m) | InstallFailure::Pairing(m) | InstallFailure::Other(m) => m,
        }
    }
}

impl From<idevice::IdeviceError> for InstallFailure {
    fn from(e: idevice::IdeviceError) -> Self {
        InstallFailure::Other(e.to_string())
    }
}

impl From<std::io::Error> for InstallFailure {
    fn from(e: std::io::Error) -> Self {
        InstallFailure::Other(e.to_string())
    }
}

/// Opens a tunnel to the device at `address` (its remote-pairing port, reached
/// through LocalDevVPN) with `file`: its adapter, and the services behind it.
async fn open_tunnel(
    mut file: RpPairingFile,
    address: SocketAddr,
) -> Result<(AdapterHandle, RsdHandshake), InstallFailure> {
    let stream = tokio::net::TcpStream::connect(address)
        .await
        .map_err(|e| InstallFailure::Unreachable(format!("could not reach this device: {e}")))?;
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), INSTALL_HOST);
    // Verify only. `connect` would go on to a new pairing when the device
    // refuses the file, and wait for a code nobody is shown.
    client
        .attempt_pair_verify()
        .await
        .map_err(|e| InstallFailure::Pairing(format!("this device refused the pairing: {e}")))?;
    client
        .validate_pairing(&mut file)
        .await
        .map_err(|e| InstallFailure::Pairing(format!("this device no longer accepts the pairing file: {e}")))?;

    // The device opens a port for the tunnel and names no host: it is the
    // address the device answered at.
    let port = client.create_tcp_listener().await?;
    let stream = tokio::net::TcpStream::connect((address.ip(), port)).await?;
    let tunnel = connect_tls_psk_tunnel_native(stream, client.encryption_key()).await?;

    let parse = |address: &str| {
        address.parse::<IpAddr>().map_err(|e| InstallFailure::Other(format!("the tunnel gave an invalid address: {e}")))
    };
    let (ours, theirs) = (parse(&tunnel.info.client_address)?, parse(&tunnel.info.server_address)?);
    let (mtu, rsd_port) = (tunnel.info.mtu as usize, tunnel.info.server_rsd_port);
    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), ours, theirs);
    adapter.set_mss(mtu.saturating_sub(60));
    let mut adapter = adapter.to_async_handle();

    let handshake = RsdHandshake::new(adapter.connect(rsd_port).await?).await?;
    Ok((adapter, handshake))
}

/// Cryptographically verifies that the paired device owning `file` answers at
/// `address` (completing `attemptPairVerify` and `validate_pairing` without
/// opening a CDTunnel). A bare TCP proxy, wrong device, or early EOF fails
/// with `InstallFailure::Pairing`.
async fn verify_device(mut file: RpPairingFile, address: SocketAddr) -> Result<(), InstallFailure> {
    let stream = tokio::net::TcpStream::connect(address)
        .await
        .map_err(|e| InstallFailure::Unreachable(format!("could not reach this device: {e}")))?;
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), INSTALL_HOST);
    client
        .attempt_pair_verify()
        .await
        .map_err(|e| InstallFailure::Pairing(format!("this device refused the pairing: {e}")))?;
    client
        .validate_pairing(&mut file)
        .await
        .map_err(|e| InstallFailure::Pairing(format!("this device no longer accepts the pairing file: {e}")))?;
    Ok(())
}

/// Verifies that the device `pairing` (an RPPairing plist) belongs to answers
/// at `host`:`port` by completing Remote Pairing verification (no tunnel is
/// opened). Blocks for at most `timeout_ms` milliseconds.
///
/// Returns 0 when the paired device verified the pairing; otherwise `*error`
/// is set (free with `madeira_rppairing_string_free`) and the result is 1
/// when unreachable or timed out, 2 when the peer did not match or accept the
/// pairing (including bare TCP proxies or early EOF), 3 for invalid input or
/// runtime errors.
///
/// # Safety
/// `pairing`/`pairing_len` must be readable; `host` a valid NUL-terminated
/// string; `error` NULL or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_verify_device(
    pairing: *const u8,
    pairing_len: usize,
    host: *const c_char,
    port: u16,
    timeout_ms: u32,
    error: *mut *mut c_char,
) -> i32 {
    if pairing.is_null() || pairing_len == 0 || host.is_null() || port == 0 {
        set_error(error, "missing pairing file, address or port");
        return 3;
    }
    let file = match RpPairingFile::from_bytes(unsafe { std::slice::from_raw_parts(pairing, pairing_len) }) {
        Ok(file) => file,
        Err(e) => {
            set_error(error, format!("the pairing file could not be read: {e}"));
            return 2;
        }
    };
    let address = match unsafe { CStr::from_ptr(host) }.to_str().ok().and_then(|host| host.parse::<IpAddr>().ok()) {
        Some(ip) => SocketAddr::new(ip, port),
        None => {
            set_error(error, "invalid device address");
            return 3;
        }
    };
    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(e) => {
            set_error(error, format!("could not start the runtime: {e}"));
            return 3;
        }
    };
    let limit = Duration::from_millis(u64::from(timeout_ms.max(100)));
    let result = runtime.block_on(async {
        match tokio::time::timeout(limit, verify_device(file, address)).await {
            Ok(result) => result,
            Err(_) => Err(InstallFailure::Unreachable("this device did not answer in time".to_string())),
        }
    });
    match result {
        Ok(()) => 0,
        Err(failure) => {
            let code = failure.code();
            set_error(error, failure.message());
            code
        }
    }
}

/// Installs `profile` on the device at `address`.
async fn install_profile(file: RpPairingFile, address: SocketAddr, profile: Vec<u8>) -> Result<(), InstallFailure> {
    let (mut adapter, mut handshake) = open_tunnel(file, address).await?;
    let mut misagent = MisagentClient::connect_rsd(&mut adapter, &mut handshake).await?;
    misagent.install(profile).await?;
    Ok(())
}

/// Installs a provisioning profile (the bytes of a `.mobileprovision`) on the
/// device that `pairing` (an RPPairing plist) belongs to, reached at
/// `host`:`port` (10.7.0.1:49152 through LocalDevVPN). An app the profile
/// covers stays valid until the profile expires, without being installed again.
/// Blocks, for at most `timeout_seconds`.
///
/// Returns 0 on success; otherwise `*error` is set (free it with
/// `madeira_rppairing_string_free`) and the result is 1 when the device could
/// not be reached, 2 when it does not accept the pairing file, 3 for anything
/// else.
///
/// # Safety
/// `pairing`/`pairing_len` and `profile`/`profile_len` must be readable; `host`
/// a valid NUL-terminated string; `error` NULL or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_install_profile(
    pairing: *const u8,
    pairing_len: usize,
    host: *const c_char,
    port: u16,
    profile: *const u8,
    profile_len: usize,
    timeout_seconds: u32,
    error: *mut *mut c_char,
) -> i32 {
    if pairing.is_null() || profile.is_null() || host.is_null() || profile_len == 0 {
        set_error(error, "missing pairing file, profile or address");
        return 3;
    }
    let file = match RpPairingFile::from_bytes(unsafe { std::slice::from_raw_parts(pairing, pairing_len) }) {
        Ok(file) => file,
        Err(e) => {
            set_error(error, format!("the pairing file could not be read: {e}"));
            return 2;
        }
    };
    let address = match unsafe { CStr::from_ptr(host) }.to_str().ok().and_then(|host| host.parse::<IpAddr>().ok()) {
        Some(ip) => SocketAddr::new(ip, port),
        None => {
            set_error(error, "invalid device address");
            return 3;
        }
    };
    let profile = unsafe { std::slice::from_raw_parts(profile, profile_len) }.to_vec();

    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(e) => {
            set_error(error, format!("could not start the runtime: {e}"));
            return 3;
        }
    };
    let limit = Duration::from_secs(timeout_seconds.max(1).into());
    let result = runtime.block_on(async {
        match tokio::time::timeout(limit, install_profile(file, address, profile)).await {
            Ok(result) => result,
            Err(_) => Err(InstallFailure::Unreachable("this device did not answer in time".to_string())),
        }
    });
    match result {
        Ok(()) => 0,
        Err(failure) => {
            let code = failure.code();
            set_error(error, failure.message());
            code
        }
    }
}

/// How long the tunnel and the app service may take to open.
const REOPEN_CONNECT: Duration = Duration::from_secs(8);
/// How long the app may take to end once it was told that the tunnel is open.
const REOPEN_WAIT: Duration = Duration::from_secs(15);
const REOPEN_LAUNCH: Duration = Duration::from_secs(10);
const REOPEN_TRIES: u32 = 5;

pub type MadeiraRPPairingReadyCallback = Option<extern "C" fn(context: *mut c_void)>;

/// Whether process `pid` has ended. The process is looked up before the sandbox
/// checks the signal, so only ESRCH means that it is gone (EPERM: it is there).
fn process_gone(pid: i32) -> bool {
    unsafe extern "C" {
        fn kill(pid: i32, signal: i32) -> i32;
    }
    const ESRCH: i32 = 3;
    unsafe { kill(pid, 0) != 0 && std::io::Error::last_os_error().raw_os_error() == Some(ESRCH) }
}

/// Waits until `gone`, then launches until a process other than `pid` answers.
/// SpringBoard may still be noting the old process's end, and then answers with
/// that one or with an error: hence the pause before each try, and the tries.
async fn launch_after(
    pid: i32,
    wait: Duration,
    gone: impl Fn() -> bool,
    mut launch: impl AsyncFnMut() -> Result<u32, String>,
) -> Result<u32, InstallFailure> {
    let deadline = tokio::time::Instant::now() + wait;
    while !gone() {
        if tokio::time::Instant::now() >= deadline {
            return Err(InstallFailure::Other(format!("process {pid} was still running after {} s", wait.as_secs())));
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let mut last = String::new();
    for attempt in 0..REOPEN_TRIES {
        tokio::time::sleep(Duration::from_millis(if attempt == 0 { 300 } else { 1000 })).await;
        match tokio::time::timeout(REOPEN_LAUNCH, launch()).await {
            Ok(Ok(new)) if new != 0 && new != pid as u32 => return Ok(new),
            Ok(Ok(new)) => last = format!("no new process (pid {new})"),
            Ok(Err(e)) => last = e,
            Err(_) => last = "the launch was not answered in time".to_string(),
        }
    }
    Err(InstallFailure::Other(format!("no new process after {REOPEN_TRIES} tries: {last}")))
}

/// Opens the app `bundle_id` again once its process `pid` has ended. Connects
/// to the device that `pairing` (an RPPairing plist) belongs to, at
/// `host`:`port`, first, and calls `ready` when everything is connected: the
/// app must not end before that, since a failure to connect is reported here
/// while the app can still say so. Blocks, for about 8 s to connect and, after
/// `ready`, 15 s for the process to end plus the launch.
///
/// Returns 0 on success with `*out_pid` set to the new process; otherwise
/// `*error` is set and the result is as `madeira_rppairing_install_profile`'s.
///
/// # Safety
/// `pairing`/`pairing_len` must be readable; `host` and `bundle_id` valid
/// NUL-terminated strings; `out_pid` and `error` NULL or writable. `ready` is
/// called on the calling thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_reopen_app(
    pairing: *const u8,
    pairing_len: usize,
    host: *const c_char,
    port: u16,
    bundle_id: *const c_char,
    pid: i32,
    ready: MadeiraRPPairingReadyCallback,
    context: *mut c_void,
    out_pid: *mut u32,
    error: *mut *mut c_char,
) -> i32 {
    if pairing.is_null() || host.is_null() || bundle_id.is_null() || pid <= 0 {
        set_error(error, "missing pairing file, address, bundle ID or process");
        return 3;
    }
    let bundle_id = match unsafe { CStr::from_ptr(bundle_id) }.to_str() {
        Ok(id) if !id.is_empty() => id,
        _ => {
            set_error(error, "invalid bundle ID");
            return 3;
        }
    };
    let file = match RpPairingFile::from_bytes(unsafe { std::slice::from_raw_parts(pairing, pairing_len) }) {
        Ok(file) => file,
        Err(e) => {
            set_error(error, format!("the pairing file could not be read: {e}"));
            return 2;
        }
    };
    let address = match unsafe { CStr::from_ptr(host) }.to_str().ok().and_then(|host| host.parse::<IpAddr>().ok()) {
        Some(ip) => SocketAddr::new(ip, port),
        None => {
            set_error(error, "invalid device address");
            return 3;
        }
    };
    let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
        Ok(runtime) => runtime,
        Err(e) => {
            set_error(error, format!("could not start the runtime: {e}"));
            return 3;
        }
    };
    let result = runtime.block_on(async {
        let connect = async {
            let (mut adapter, mut handshake) = open_tunnel(file, address).await?;
            let service = AppServiceClient::connect_rsd(&mut adapter, &mut handshake).await?;
            Ok::<_, InstallFailure>((adapter, service))
        };
        // The adapter carries the service's connection: it lives until the end.
        let (_adapter, mut service) = match tokio::time::timeout(REOPEN_CONNECT, connect).await {
            Ok(connected) => connected?,
            Err(_) => return Err(InstallFailure::Unreachable("this device did not answer in time".to_string())),
        };
        if let Some(ready) = ready {
            ready(context);
        }
        launch_after(pid, REOPEN_WAIT, || process_gone(pid), async || {
            service
                .launch_application(bundle_id, &[], false, false, None, None, None)
                .await
                .map(|launched| launched.pid)
                .map_err(|e| e.to_string())
        })
        .await
    });
    match result {
        Ok(new) => {
            if !out_pid.is_null() {
                unsafe { *out_pid = new };
            }
            0
        }
        Err(failure) => {
            let code = failure.code();
            set_error(error, failure.message());
            code
        }
    }
}

/// # Safety
/// `bytes`/`len` must come from `madeira_rppairing_accept`, or `bytes` be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_bytes_free(bytes: *mut u8, len: usize) {
    if !bytes.is_null() {
        drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(bytes, len)) });
    }
}

/// # Safety
/// `string` must be NULL or a string returned by this library.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn madeira_rppairing_string_free(string: *mut c_char) {
    if !string.is_null() {
        drop(unsafe { CString::from_raw(string) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::net::TcpStream;
    use std::thread;
    use std::time::Duration;

    struct Session(*mut MadeiraRPPairing);
    unsafe impl Send for Session {}
    unsafe impl Sync for Session {}

    fn new_session() -> Session {
        let mut error = ptr::null_mut();
        let session = unsafe { madeira_rppairing_new(c"Madeira".as_ptr(), &mut error) };
        assert!(!session.is_null() && error.is_null());
        Session(session)
    }

    fn accept(session: &Session) -> (i32, Option<String>) {
        let (mut bytes, mut len, mut name, mut error) = (ptr::null_mut(), 0, ptr::null_mut(), ptr::null_mut());
        let status = unsafe {
            madeira_rppairing_accept(session.0, None, ptr::null_mut(), &mut bytes, &mut len, &mut name, &mut error)
        };
        assert!(bytes.is_null() && name.is_null());
        let message = (!error.is_null()).then(|| {
            let text = unsafe { CStr::from_ptr(error) }.to_string_lossy().into_owned();
            unsafe { madeira_rppairing_string_free(error) };
            text
        });
        (status, message)
    }

    fn string(p: *const c_char) -> String {
        unsafe { CStr::from_ptr(p) }.to_str().unwrap().to_string()
    }

    #[test]
    fn advertisement_matches_the_host_identity() {
        let session = new_session();
        unsafe {
            assert_ne!(madeira_rppairing_port(session.0), 0);
            let identifier = string(madeira_rppairing_service_name(session.0));
            assert_eq!(identifier.len(), 36, "a UUID");
            let txt: Vec<(String, String)> = (0..madeira_rppairing_txt_count(session.0))
                .map(|i| (string(madeira_rppairing_txt_key(session.0, i)), string(madeira_rppairing_txt_value(session.0, i))))
                .collect();
            let get = |key: &str| txt.iter().find(|(k, _)| k == key).map(|(_, v)| v.clone());
            assert_eq!(get("name").as_deref(), Some("Madeira"));
            assert_eq!(get("identifier"), Some(identifier));
            assert_eq!(get("model").as_deref(), Some(HOST_MODEL));
            assert!(get("authTag").is_some_and(|tag| !tag.is_empty()));
            assert!(txt.iter().all(|(k, v)| k.len() + v.len() < 255), "every TXT entry fits one length byte");
            assert!(madeira_rppairing_txt_key(session.0, txt.len()).is_null());
            madeira_rppairing_free(session.0);
        }
    }

    #[test]
    fn identifier_is_stable_across_runs() {
        let (a, b) = (new_session(), new_session());
        unsafe {
            assert_eq!(string(madeira_rppairing_service_name(a.0)), string(madeira_rppairing_service_name(b.0)));
            assert_ne!(madeira_rppairing_port(a.0), madeira_rppairing_port(b.0));
            madeira_rppairing_free(a.0);
            madeira_rppairing_free(b.0);
        }
    }

    #[test]
    fn cancel_before_accept_returns_cancelled() {
        let session = new_session();
        unsafe { madeira_rppairing_cancel(session.0) };
        assert_eq!(accept(&session), (2, None));
        let (status, message) = accept(&session);
        assert_eq!(status, 1, "a session is single use");
        assert!(message.is_some());
        unsafe { madeira_rppairing_free(session.0) };
    }

    #[test]
    fn stray_connections_do_not_end_the_wait_and_cancel_does() {
        let session = new_session();
        let port = unsafe { madeira_rppairing_port(session.0) };
        thread::scope(|scope| {
            let waiter = scope.spawn(|| accept(&session));
            // A connection that closes, then one that sends garbage, before any PIN.
            drop(TcpStream::connect((Ipv4Addr::LOCALHOST, port)).unwrap());
            let mut junk = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).unwrap();
            junk.write_all(b"GET / HTTP/1.1\r\n\r\n").unwrap();
            drop(junk);
            thread::sleep(Duration::from_millis(300));
            assert!(!waiter.is_finished(), "still listening for the device");
            unsafe { madeira_rppairing_cancel(session.0) };
            assert_eq!(waiter.join().unwrap(), (2, None));
        });
        unsafe { madeira_rppairing_free(session.0) };
    }

    #[test]
    fn a_silent_connection_does_not_block_the_next_one() {
        use std::io::{ErrorKind, Read};
        let session = new_session();
        let port = unsafe { madeira_rppairing_port(session.0) };
        thread::scope(|scope| {
            let waiter = scope.spawn(|| accept(&session));
            let _silent = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).unwrap();
            thread::sleep(Duration::from_millis(100));
            // Half-closed: the server reads to the end, fails the attempt and
            // hangs up, which the read below sees -- unless it never reads.
            let mut junk = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).unwrap();
            junk.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            junk.write_all(b"not rppairing\r\n\r\n").unwrap();
            junk.shutdown(std::net::Shutdown::Write).unwrap();
            let served = match junk.read(&mut [0u8; 64]) {
                Ok(_) => true,
                Err(e) => !matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut),
            };
            unsafe { madeira_rppairing_cancel(session.0) };
            assert_eq!(waiter.join().unwrap(), (2, None));
            assert!(served, "the second connection was not served while the first stayed silent");
        });
        unsafe { madeira_rppairing_free(session.0) };
    }

    #[test]
    fn process_gone_tells_a_running_process_from_an_ended_one() {
        assert!(!process_gone(std::process::id() as i32));
        let mut child = std::process::Command::new("sleep").arg("30").spawn().unwrap();
        let pid = child.id() as i32;
        assert!(!process_gone(pid));
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(process_gone(pid));
    }

    fn launch_with(wait: Duration, gone_after: u32, answers: Vec<Result<u32, String>>) -> (Result<u32, String>, usize, bool) {
        use std::cell::Cell;
        let (polls, launches, early) = (Cell::new(0), Cell::new(0), Cell::new(false));
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let result = runtime.block_on(launch_after(
            100,
            wait,
            || {
                polls.set(polls.get() + 1);
                polls.get() > gone_after
            },
            async || {
                early.set(early.get() || polls.get() <= gone_after);
                launches.set(launches.get() + 1);
                answers[launches.get() - 1].clone()
            },
        ));
        (result.map_err(InstallFailure::message), launches.get(), early.get())
    }

    #[test]
    fn launch_waits_for_the_old_process_to_end() {
        assert_eq!(launch_with(REOPEN_WAIT, 20, vec![Ok(101)]), (Ok(101), 1, false));
    }

    #[test]
    fn launch_never_happens_while_the_old_process_runs() {
        let (result, launches, _) = launch_with(Duration::from_secs(2), u32::MAX, vec![]);
        assert!(result.unwrap_err().contains("still running"));
        assert_eq!(launches, 0);
    }

    #[test]
    fn launch_is_tried_again_until_a_new_process_answers() {
        let answers = vec![Err("CoreDevice error 10004".to_string()), Ok(100), Ok(0), Ok(102)];
        assert_eq!(launch_with(REOPEN_WAIT, 0, answers), (Ok(102), 4, false));
        let (result, launches, _) = launch_with(REOPEN_WAIT, 0, vec![Ok(100); 5]);
        assert!(result.unwrap_err().contains("no new process after 5 tries"));
        assert_eq!(launches, 5);
    }

    #[test]
    fn reopen_reports_bad_input_and_never_says_ready() {
        extern "C" fn ready(context: *mut c_void) {
            unsafe { *context.cast::<bool>() = true };
        }
        let mut called = false;
        let mut reopen = |pairing: &[u8], pid: i32| {
            let mut error = ptr::null_mut();
            let status = unsafe {
                madeira_rppairing_reopen_app(
                    pairing.as_ptr(), pairing.len(), c"127.0.0.1".as_ptr(), 9, c"com.example.app".as_ptr(), pid,
                    Some(ready), ptr::from_mut(&mut called).cast(), ptr::null_mut(), &mut error,
                )
            };
            assert!(!error.is_null());
            unsafe { madeira_rppairing_string_free(error) };
            status
        };
        assert_eq!(reopen(b"not a plist", 5), 2);
        assert_eq!(reopen(b"not a plist", 0), 3);
        let file = RpPairingFile::generate("Madeira").to_bytes();
        assert_eq!(reopen(&file, 5), 1); // nothing listens there
        assert!(!called);
    }

    fn call_verify(pairing: &[u8], host: &CStr, port: u16, timeout_ms: u32) -> (i32, Option<String>) {
        let mut error = ptr::null_mut();
        let status = unsafe {
            madeira_rppairing_verify_device(
                pairing.as_ptr(),
                pairing.len(),
                host.as_ptr(),
                port,
                timeout_ms,
                &mut error,
            )
        };
        let message = (!error.is_null()).then(|| {
            let text = unsafe { CStr::from_ptr(error) }.to_string_lossy().into_owned();
            unsafe { madeira_rppairing_string_free(error) };
            text
        });
        (status, message)
    }

    #[test]
    fn verify_device_rejects_bad_inputs_and_closed_port() {
        let file = RpPairingFile::generate("Madeira").to_bytes();
        assert_eq!(call_verify(&[], c"127.0.0.1", 49152, 300).0, 3);
        assert_eq!(call_verify(&file, c"127.0.0.1", 0, 300).0, 3);
        assert_eq!(call_verify(&file, c"not-an-ip", 49152, 300).0, 3);
        assert_eq!(call_verify(b"not a plist", c"127.0.0.1", 49152, 300).0, 2);
        // Bind and drop a listener to get an unused port.
        let unused = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap().local_addr().unwrap().port();
        let (status, msg) = call_verify(&file, c"127.0.0.1", unused, 500);
        assert_eq!(status, 1, "closed port must report unreachable, got {status} ({msg:?})");
    }

    #[test]
    fn verify_device_rejects_bare_tcp_eof_garbage_and_silent_tarpit() {
        let file = RpPairingFile::generate("Madeira").to_bytes();

        // 1. Bare TCP listener that accepts and immediately closes (early EOF).
        let eof_listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let eof_port = eof_listener.local_addr().unwrap().port();
        let eof_thread = thread::spawn(move || {
            let _ = eof_listener.accept();
        });
        let (status, msg) = call_verify(&file, c"127.0.0.1", eof_port, 1000);
        eof_thread.join().unwrap();
        assert_eq!(status, 2, "bare TCP accept+EOF must fail pairing verification, got {status} ({msg:?})");

        // 2. Bare TCP listener that answers with non-pairing bytes.
        let junk_listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let junk_port = junk_listener.local_addr().unwrap().port();
        let junk_thread = thread::spawn(move || {
            if let Ok((mut s, _)) = junk_listener.accept() {
                let _ = s.write_all(b"HTTP/1.1 200 OK\r\n\r\n");
            }
        });
        let (status, msg) = call_verify(&file, c"127.0.0.1", junk_port, 1000);
        junk_thread.join().unwrap();
        assert_eq!(status, 2, "bare TCP garbage reply must fail pairing verification, got {status} ({msg:?})");

        // 3. Silent TCP tarpit that accepts and never responds.
        let tarpit_listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let tarpit_port = tarpit_listener.local_addr().unwrap().port();
        let (tx, rx) = std::sync::mpsc::channel();
        let tarpit_thread = thread::spawn(move || {
            if let Ok((stream, _)) = tarpit_listener.accept() {
                let _ = rx.recv_timeout(Duration::from_secs(3));
                drop(stream);
            }
        });
        let started = std::time::Instant::now();
        let (status, msg) = call_verify(&file, c"127.0.0.1", tarpit_port, 250);
        let _ = tx.send(());
        tarpit_thread.join().unwrap();
        assert_eq!(status, 1, "silent TCP tarpit must time out as unreachable, got {status} ({msg:?})");
        assert!(started.elapsed() < Duration::from_secs(2), "timeout did not bound silent tarpit");
    }
}
