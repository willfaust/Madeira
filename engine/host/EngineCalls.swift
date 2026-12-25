import Foundation

// What the interface calls to run a program and see how it goes: the names it
// has always used for Wine's server and its process, answered by the session
// (WineSession.swift). Off the main thread to start; from anywhere to ask.

/// Prepares a session on the prefix. 0, or -1.
func wineserver_start(_ prefix: String) -> Int32 { WineSession.shared.prepare(prefix: prefix) ? 0 : -1 }
/// A session is there, from its preparation until it's all gone.
func wineserver_is_running() -> Int32 { WineSession.shared.isServing ? 1 : 0 }
/// It's prepared: a program can start.
func wineserver_is_ready() -> Int32 { WineSession.shared.isReady ? 1 : 0 }

/// Starts what the environment says (Launch.swift). 0, or -1.
func wine_process_start(_ prefix: String) -> Int32 { WineSession.shared.start() ? 0 : -1 }
func wine_process_is_running() -> Int32 { WineSession.shared.isRunning ? 1 : 0 }
func wine_process_exit_code() -> Int32 { WineSession.shared.lastExitCode }

/// 1, and the status, when the session's program ended with a Windows error (0xC...).
func wine_crash_exit_status(_ status: UnsafeMutablePointer<UInt32>) -> Int32 {
    guard let s = WineSession.shared.lastCrashStatus else { return 0 }
    status.pointee = s
    return 1
}
func wine_exit_status_reset() { WineSession.shared.forgetExit() }
/// 1, and its exit status, when the session's program has ended.
func wine_launched_exit_code(_ status: UnsafeMutablePointer<UInt32>) -> Int32 {
    guard !WineSession.shared.isRunning else { return 0 }
    status.pointee = UInt32(bitPattern: WineSession.shared.lastExitCode)
    return 1
}
/// The player quit: the session ends with its program anyway, and so do the ones it started.
func wine_session_quit_asked() {}
/// 1, and its App ID, when a game asked Steam to start another one.
func wine_steam_run_request(_ appID: UnsafeMutablePointer<UInt32>) -> Int32 {
    guard let id = WineSession.shared.requestedSteamApp else { return 0 }
    appID.pointee = id
    return 1
}
