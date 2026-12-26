import Foundation
import Security
import SwiftUI
import UIKit

private typealias SecTaskRef = OpaquePointer

@_silgen_name("SecTaskCopyValueForEntitlement")
private func _SecTaskCopyValueForEntitlement(
    _ task: SecTaskRef,
    _ entitlement: NSString,
    _ error: NSErrorPointer
) -> Unmanaged<CFTypeRef>?

@_silgen_name("SecTaskCreateFromSelf")
private func _SecTaskCreateFromSelf(
    _ allocator: CFAllocator?
) -> SecTaskRef?

func checkAppEntitlement(_ ent: String) -> Bool {
    guard let task = _SecTaskCreateFromSelf(nil) else { return false }
    // The manually declared Create/Copy APIs return caller-owned CF objects.
    defer { Unmanaged<CFTypeRef>.fromOpaque(UnsafeRawPointer(task)).release() }

    guard let value = _SecTaskCopyValueForEntitlement(task, ent as NSString, nil)?.takeRetainedValue() else {
        return false
    }

    if let number = value as? NSNumber {
        return number.boolValue
    }

    return false
}

/// Whether this process's entitlements can be read at all: every signed app has an
/// application identifier. False means a missing entitlement proves nothing.
func appEntitlementsReadable() -> Bool {
    guard let task = _SecTaskCreateFromSelf(nil) else { return false }
    defer { Unmanaged<CFTypeRef>.fromOpaque(UnsafeRawPointer(task)).release() }
    return _SecTaskCopyValueForEntitlement(task, "application-identifier", nil)?.takeRetainedValue() != nil
}

struct EntitlementStatus {
    let jitAllowed: Bool
    let increasedMemory: Bool
    let extendedVA: Bool

    static func check() -> EntitlementStatus {
        EntitlementStatus(
            jitAllowed: checkAppEntitlement("com.apple.security.cs.allow-jit"),
            increasedMemory: checkAppEntitlement("com.apple.developer.kernel.increased-memory-limit"),
            extendedVA: checkAppEntitlement("com.apple.developer.kernel.extended-virtual-addressing")
        )
    }
}

/* Runtime check: is a debugger attached to this process (P_TRACED)?
 * This is the signal StikDebug JIT actually rides on — CS_DEBUGGED gets
 * set while traced, enabling JIT-region execution. The allow-jit
 * ENTITLEMENT is macOS-only and never granted on iOS, so the old badge
 * built on it was permanently ✗ no matter what StikDebug did. */
func isDebuggerAttached() -> Bool {
    #if targetEnvironment(simulator)
    return true
    #else
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    let ret = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
    guard ret == 0 else { return false }
    return (info.kp_proc.p_flag & P_TRACED) != 0
    #endif
}

/// How this copy is signed, from the process's code-signing flags: whether a
/// debugger may attach (get-task-allow), which StikDebug needs to enable JIT.
struct SigningStatus {
    let known: Bool
    let flags: UInt32
    /// CS_GET_TASK_ALLOW. Unknown flags count as debuggable, so a failed query
    /// never blocks a copy that works.
    var debuggable: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return !known || flags & 0x4 != 0
        #endif
    }
    var debugged: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return known && flags & 0x1000_0000 != 0
        #endif
    }

    static var current: SigningStatus {
        var flags: UInt32 = 0
        let known = jit_cs_status(&flags)
        return SigningStatus(known: known, flags: flags)
    }
    static let notDebuggableMessage = "JIT cannot be enabled on this copy of Madeira: it was signed without get-task-allow "
        + "(a distribution or enterprise certificate), so no debugger can attach to it. Install Madeira with a development "
        + "certificate (for example SideStore, AltStore or Xcode), then enable JIT again."
}

/// The device, system, address map, signing and settings a session depends on,
/// written to the diagnostic log at start-up and again at each launch, so a log
/// says by itself which device and set-up produced it. No names, identifiers or
/// account data: the model code, versions, sizes and switches only.
enum DeviceDiagnostics {
    static func machine() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }
    private static func thermal() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
    /// The user address map: it ends at 0xfc0000000 (63 GB) without the
    /// extended-virtual-addressing entitlement and at 512 GB with it.
    private static func addressMap() -> String {
        var low: UInt64 = 0, high: UInt64 = 0
        guard jit_task_map_range(&low, &high) else { return "address-map=unknown" }
        return String(format: "address-map=[0x%llx,0x%llx) %lluGB", low, high, high >> 30)
    }
    /// The kind and lifetime of the embedded provisioning profile and the
    /// entitlements it grants. A 7-day lifetime is a free developer account.
    private static func profile() -> String {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let data = FileManager.default.contents(atPath: path),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let object = try? PropertyListSerialization.propertyList(from: data.subdata(in: start.lowerBound..<end.upperBound),
                                                                       options: [], format: nil),
              let plist = object as? [String: Any]
        else { return "profile=none" }
        let granted = plist["Entitlements"] as? [String: Any] ?? [:]
        func grants(_ key: String) -> Int { (granted[key] as? Bool) == true ? 1 : 0 }
        let kind: String
        if (plist["ProvisionsAllDevices"] as? Bool) == true { kind = "enterprise" }
        else if plist["ProvisionedDevices"] != nil { kind = grants("get-task-allow") == 1 ? "development" : "ad-hoc" }
        else { kind = "store" }
        var text = "profile=\(kind)"
        if let created = plist["CreationDate"] as? Date, let expires = plist["ExpirationDate"] as? Date {
            let day = 86400.0
            text += " lifetime=\(Int((expires.timeIntervalSince(created) / day).rounded()))d"
                + " left=\(Int((expires.timeIntervalSinceNow / day).rounded(.down)))d"
        }
        return text + " profile-get-task-allow=\(grants("get-task-allow"))"
            + " profile-increased-memory=\(grants("com.apple.developer.kernel.increased-memory-limit"))"
            + " profile-extended-va=\(grants("com.apple.developer.kernel.extended-virtual-addressing"))"
    }
    private static func signing() -> String {
        let status = SigningStatus.current
        guard status.known else { return "cs-flags=unknown debugger-attached=\(isDebuggerAttached() ? 1 : 0)" }
        return String(format: "cs-flags=0x%x get-task-allow=%d cs-debugged=%d debugger-attached=%d",
                      status.flags, status.debuggable ? 1 : 0, status.debugged ? 1 : 0, isDebuggerAttached() ? 1 : 0)
    }
    private static func power() -> String {
        "low-power=\(ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0) thermal=\(thermal())"
    }

    /// Once per app run, on the main thread (it reads the screen).
    static func logStartup() {
        let process = ProcessInfo.processInfo
        let log = LogStore.shared
        let idiom = UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone"
        log.log("[device] model=\(machine()) idiom=\(idiom)\(process.isiOSAppOnMac ? " on-mac=1" : "")"
            + " os=\(UIDevice.current.systemName) \(process.operatingSystemVersionString)"
            + " ram=\(process.physicalMemory >> 20)MB available=\(jit_available_memory() >> 20)MB cores=\(process.activeProcessorCount)")
        let entitlements = EntitlementStatus.check()
        log.log("[device] \(addressMap()) increased-memory=\(entitlements.increasedMemory ? 1 : 0)"
            + " extended-va=\(entitlements.extendedVA ? 1 : 0)")
        log.log("[device] signing: \(signing()) \(profile())")
        if !SigningStatus.current.debuggable {
            log.log("[device] this copy is signed without get-task-allow: no debugger can attach to it, so JIT cannot be "
                + "enabled. Reinstall Madeira with a development certificate.", level: .error)
        }
        if StikJITHelper.flaggedWithoutDebugger {
            log.log("[jit-debugger] CS_DEBUGGED is set but no debugger is attached at start-up: JIT was enabled "
                + "outside Madeira (StikDebug's app list attaches and leaves). Enable JIT in Madeira before playing.",
                level: .error)
        }
        let screen = UIScreen.main
        let offset = TimeZone.current.secondsFromGMT()
        let free = (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        log.log("[device] settings: \(power())"
            + " screen=\(Int(screen.nativeBounds.width))x\(Int(screen.nativeBounds.height))@\(screen.nativeScale)x"
            + " max-fps=\(screen.maximumFramesPerSecond)"
            + String(format: " utc-offset=%@%02d:%02d", offset < 0 ? "-" : "+", abs(offset) / 3600, abs(offset) / 60 % 60)
            + " free-disk=\(free.map { "\($0 >> 30)GB" } ?? "unknown")"
            + " stikdebug-url=\(StikJITHelper.isAvailable ? 1 : 0)")
    }

    /// At each launch: the values that change while the app runs.
    static func logLaunch() {
        LogStore.shared.log("[device] launch: \(signing()) \(addressMap()) available=\(jit_available_memory() >> 20)MB \(power())")
    }
}

// MARK: - Memory+ is off

/// (memory-plus-notice) Play on a copy signed without Apple's Increased Memory Limit says so
/// first: iOS then gives Madeira about half the memory and a 454 GB address map, and many games
/// close while they start. Once per app run, never after Don't Show Again, and Play goes on from
/// it. Starts nobody tapped Play for (test runs, shortcuts, a game held for a restart) skip it.
/// Off: env.MADEIRA_MEMORY_PLUS_NOTICE = 0.
enum MemoryPlusNotice {
    /// The rule alone, for the host test (tests/host/check-memory-plus-notice.py).
    static func due(enabled: Bool, readable: Bool, increasedMemory: Bool, onMac: Bool, hidden: Bool, shownThisRun: Bool) -> Bool {
        enabled && readable && !increasedMemory && !onMac && !hidden && !shownThisRun
    }

    /// (memory-inside-notice) A copy that runs inside another app: iOS 27 gave two of three such copies on 12 GB
    /// iPhones 6 GB, and copies installed on their own 8 GB (28 players' logs, Dec 26 2026; one of those players
    /// got 8 GB after installing Madeira on its own). Older iOS versions give both 6 GB. `limitMB` is what iOS
    /// allows now, `memoryMB` what the iPhone has.
    static func insideDue(enabled: Bool, inside: Bool, active: Bool, phone: Bool, system: Int, memoryMB: Int, limitMB: Int,
                          hidden: Bool, shownThisRun: Bool) -> Bool {
        enabled && inside && active && phone && system >= 27 && memoryMB >= 11000 && (5000...6400).contains(limitMB)
            && !hidden && !shownThisRun
    }

    private static let insideHiddenKey = "madeiraMemoryInsideNoticeHidden"
    /// Which of the two notices is up.
    @MainActor private(set) static var isInside = false

    /// env.MADEIRA_MEMORY_INSIDE_NOTICE = 0 turns it off.
    @MainActor private static func takeInside() -> Bool {
        let available = Memory.availableMB
        let limit = available > 0 ? available + Memory.footprintMB : 0
        guard insideDue(enabled: MadeiraConfig.flag("MADEIRA_MEMORY_INSIDE_NOTICE"),
                        inside: Bundle.main.bundlePath.contains("/Documents/Applications/"),
                        active: UIApplication.shared.applicationState == .active,   // iOS allows less in the background
                        phone: UIDevice.current.userInterfaceIdiom == .phone,
                        system: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                        memoryMB: Int(ProcessInfo.processInfo.physicalMemory >> 20), limitMB: limit,
                        hidden: UserDefaults.standard.bool(forKey: insideHiddenKey), shownThisRun: shownThisRun) else { return false }
        shownThisRun = true
        isInside = true
        LogStore.shared.log("[memory-plus] this copy runs inside another app and iOS allows it \(limit) MB: notice shown before the start")
        return true
    }

    private static let hiddenKey = "madeiraMemoryPlusNoticeHidden"
    @MainActor private static var shownThisRun = false

    /// True when Play should show the notice now; it then counts as shown.
    @MainActor static func take() -> Bool {
        let on = EntitlementStatus.check().increasedMemory
        // Memory+ came on: if a later install loses it, the notice may speak again.
        if on { UserDefaults.standard.removeObject(forKey: hiddenKey) }
        guard due(enabled: MadeiraConfig.flag("MADEIRA_MEMORY_PLUS_NOTICE"), readable: appEntitlementsReadable(),
                  increasedMemory: on, onMac: ProcessInfo.processInfo.isiOSAppOnMac,
                  hidden: UserDefaults.standard.bool(forKey: hiddenKey), shownThisRun: shownThisRun) else { return takeInside() }
        shownThisRun = true
        isInside = false
        LogStore.shared.log("[memory-plus] off in this copy: notice shown before the start")
        return true
    }

    @MainActor static func hide() {
        UserDefaults.standard.set(true, forKey: isInside ? insideHiddenKey : hiddenKey)
        LogStore.shared.log("[memory-plus] notice turned off by the player")
    }
}

/// The notice over the library, and the steps behind it. `held` is the game Play waits with.
struct MemoryPlusNoticeHost: ViewModifier {
    @Binding var held: LibraryEntry?
    let play: (LibraryEntry) -> Void
    @State private var steps: LibraryEntry?

    func body(content: Content) -> some View {
        content
            .alert(MemoryPlusNotice.isInside ? L("Less Memory in This Copy") : L("Memory+ Is Off"), isPresented: Binding(get: { held != nil }, set: { if !$0 { held = nil } }), presenting: held) { entry in
                Button(L("Play")) { start(entry) }
                if !MemoryPlusNotice.isInside {
                    Button(L("How to Turn It On")) {
                        held = nil
                        Task { @MainActor in steps = entry }
                    }
                }
                Button(L("Play and Don't Show Again")) { MemoryPlusNotice.hide(); start(entry) }
            } message: { _ in
                Text(MemoryPlusNotice.isInside
                     ? L("This copy of Madeira runs inside another app, and iOS gives it 6 GB of memory. Installed on its own, Madeira usually gets 8 GB on this iPhone, which big games need. A separate Madeira starts with an empty library, so keep this copy until your saves are safe.")
                     : L("iOS gives this copy of Madeira about half the memory it could have, so many games close while they start. You can turn Memory+ on by signing Madeira again."))
            }
            .background { NewLookPopupLayer(shown: HuntPadPopups.on && held != nil) { held = nil } }
            .sheet(item: $steps) { entry in
                MemoryPlusSteps { steps = nil; start(entry) }.huntPadSheet()
            }
    }

    private func start(_ entry: LibraryEntry) {
        held = nil
        Task { @MainActor in play(entry) }
    }
}

/// How to turn Memory+ on. From SideStore's and GetMoreRam's own source (Dec 25 2026).
struct MemoryPlusSteps: View {
    /// Play from here, when a game is waiting.
    let play: () -> Void
    @Environment(\.dismiss) private var dismiss

    /// GetMoreRam lists the App IDs by bundle ID, the JIT helper's too: this copy's own is named.
    static var sideStore: [String] {
        [L("Install GetMoreRam with SideStore."),
         L("Open GetMoreRam and sign in with the Apple Account that signs Madeira."),
         String(format: L("In App IDs, tap Refresh, then tap exactly this one: %@"), Bundle.main.bundleIdentifier ?? "Madeira"),
         L("Tap Add Increased Memory Limit, then Check."),
         L("In SideStore, install Madeira's .ipa file again, over this copy. Refresh is not enough.")]
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(L("Don't delete Madeira first. That deletes your games and saves."), systemImage: "exclamationmark.triangle.fill")
                }
                Section {
                    ForEach(Array(Self.sideStore.enumerated()), id: \.offset) { number, step in
                        Label(step, systemImage: "\(number + 1).circle.fill")
                    }
                    Link(L("Get GetMoreRam"), destination: URL(string: "https://github.com/hugeBlack/GetMoreRam/releases/tag/nightly")!)
                } header: {
                    Text(verbatim: "SideStore")
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("If the sign-in says 503 or that the data isn't in the correct format, install GetMoreRam's current version, or wait a few hours and try again."))
                        Text(L("GetMoreRam is made by others, not by Madeira or SideStore. It signs in to your Apple Account and can change your App IDs."))
                    }
                }
                Section {
                    Text(L("SideInstaller turns Memory+ on by itself when it installs Madeira."))
                } header: {
                    Text(verbatim: "SideInstaller")
                }
                Section { Button(L("Play Anyway"), action: play) }
            }
            .navigationTitle(L("Turn On Memory+")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("Close")) { dismiss() } }
            }
        }
    }
}
