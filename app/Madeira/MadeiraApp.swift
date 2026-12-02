import Foundation
import SwiftUI
import UIKit

@main
struct MadeiraApp: App {
    init() { MadeiraBoot.run() }

    var body: some Scene {
        WindowGroup { MadeiraRootView() }
    }
}

/// Start-up work, shared by the Madeira app and by hosts that embed Madeira
/// (Triptych loads this binary as a dynamic library and calls the C entry points below).
@MainActor
enum MadeiraBoot {
    private static var done = false
    static func run() {
        if done { return }
        done = true
        // Opt-in iPhone pointer experiments (PhonePointer.m): before any scene exists.
        madeira_phone_pointer_setup()
        // madeira-bcd: the Metal Performance HUD's performance insights (the
        // notes that stack up left of its panel: shader compiles, similar render
        // passes, blit encoders) cover the game. Off unless madeira.cfg says
        // env.MTL_HUD_INSIGHTS_ENABLED = 1, which is exported later and wins.
        setenv("MTL_HUD_INSIGHTS_ENABLED", "0", 0)
        // Host pads as Windows.Gaming.Input gamepads (upstream's opt-in provider, willfaust/wine #40):
        // on by default here; madeira.cfg env.MADEIRA_WGI_HOST_PADS = 0 is exported later and wins.
        setenv("MADEIRA_WGI_HOST_PADS", "1", 0)
        // ml1172: read the screen on the main thread; library entries, whose
        // default Resolution comes from it, are also made on other threads.
        _ = ResolutionChoices.screen
        // A sign-in an installer left goes into the Keychain before anything else runs
        // (SigningRefresh.swift), only while the refresh is switched on.
        if SigningRefresh.enabled { SigningAccountStore.takeIn() }
        // Use one profile before Wine or Steam Cloud reads the prefix.
        ProfileUnification.run()
        // Games and downloads keep going when Madeira leaves the screen (BackgroundRun.swift).
        BackgroundRun.shared.start()
        // Read the cached library before the first grid page is built.
        if LibraryGridArm.enabled, SteamOwnedLibrary.enabled { SteamOwnedLibrary.shared.start() }
    }
}

struct MadeiraRootView: View {
    var body: some View {
        ContentView()
            .background(InteractionFrameRateInstaller())   // touch frame-rate request (New library grid)
            .modifier(ClaimGamepadEvents())
            .onAppear {
                ExternalDrives.shared.mountAll()
                GamepadInput.shared.start()
                HardwareInput.shared.start()
                JITNetworkShortcut.shared.restoreLeftover()   // also starts its network path monitor
                WineGeckoModel.shared.installAutomatically()  // on Wi-Fi, so Wine never asks (WineGecko.swift)
                AchievementWatcher.shared.start()             // unlock banners from Steam's stats files (SteamAchievements.swift)
                ClaudeHelp.install()                          // the fixes guide beside madeira-log.txt (ClaudeHelp.swift)
            }
            // madeira://jit-network/... (the Madeira JIT shortcut returning, JITNetwork.swift),
            // else a shared game setup (a .madeirasetup file or madeira://setup?d=..., GameSetupShare.swift),
            // else madeira://play?exe=... (Home Screen shortcuts, SavesAndShortcuts.swift).
            .onOpenURL { url in
                if JITNetworkShortcut.shared.handle(url) || GameSetupInbox.shared.handle(url) { return }
                ShortcutRouter.shared.handle(url)
            }
    }
}

// MARK: - Embedding (Triptych)

/// Returns a retained UIViewController that shows Madeira. Runs the start-up work once.
@_cdecl("madeira_embed_make_root")
public func madeira_embed_make_root() -> UnsafeMutableRawPointer {
    MainActor.assumeIsolated {
        MadeiraBoot.run()
        let vc = UIHostingController(rootView: MadeiraRootView())
        return Unmanaged.passRetained(vc as UIViewController).toOpaque()
    }
}

/// Hands a URL (madeira://…, a .madeirasetup file) to Madeira. Returns 1 if it was used.
@_cdecl("madeira_embed_open_url")
public func madeira_embed_open_url(_ cstr: UnsafePointer<CChar>) -> Int32 {
    guard let url = URL(string: String(cString: cstr)) else { return 0 }
    return MainActor.assumeIsolated {
        if JITNetworkShortcut.shared.handle(url) || GameSetupInbox.shared.handle(url) { return 1 }
        ShortcutRouter.shared.handle(url)
        return 1
    }
}
