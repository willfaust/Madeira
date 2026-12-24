// SPDX-License-Identifier: GPL-3.0-or-later
// Wine Linux engine, written by @twentyrru (github.com/User-8753102/madeira-linux). See THIRD-PARTY-NOTICES.md.
import Foundation

struct LinuxSwapPolicy: Equatable {
    static let choices = [0, 1, 2, 4, 6, 8]
    static let defaultGiB = 8
    let gibibytes: Int
    init(_ value: Int) { gibibytes = Self.choices.contains(value) ? value : Self.defaultGiB }
    var mebibytes: Int { gibibytes * 1024 }
    // Same reserve as ObeliskHello: an 8 GiB file requires 12 GiB free.
    var requiredFreeBytes: Int64 { gibibytes == 0 ? 0 : Int64(gibibytes + 4) * 1_073_741_824 }
    func refusal(available: Int64?) -> String? {
        guard gibibytes != 0 else { return nil }
        guard let available else { return "Cannot check free storage for the Linux swap file. Try again or choose Off in Settings › Runtimes › Wine Linux." }
        guard available >= requiredFreeBytes else {
            return "Wine Linux needs at least \(gibibytes + 4) GiB free for \(gibibytes) GiB of swap. Choose a smaller size in Settings › Runtimes › Wine Linux."
        }
        return nil
    }
}

enum LinuxSwapSettings {
    static let key = "madeira.obeliskLinux.swapGiB"
    static func selected(in defaults: UserDefaults = .standard) -> LinuxSwapPolicy {
        LinuxSwapPolicy((defaults.object(forKey: key) as? NSNumber)?.intValue ?? LinuxSwapPolicy.defaultGiB)
    }
    static func freeBytes(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
              let count = attributes[.systemFreeSize] as? NSNumber else { return nil }
        return max(0, count.int64Value)
    }
}

/// Settings › Runtimes › Wine Linux › Donated memory (DonorPool.m, LKD_SWAP_DONOR in LKD).
enum LinuxDonorSettings {
    static let key = "madeira.obeliskLinux.donorGiB"
    static let choices = [0, 2, 4, 6]
    struct Choice { let gibibytes: Int; var mebibytes: Int { gibibytes * 1024 } }
    static func selected(in defaults: UserDefaults = .standard) -> Choice {
        let value = (defaults.object(forKey: key) as? NSNumber)?.intValue ?? 0
        return Choice(gibibytes: choices.contains(value) ? value : 0)
    }
}
