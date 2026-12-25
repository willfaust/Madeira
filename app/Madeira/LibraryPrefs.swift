//
//  LibraryPrefs.swift
//  Madeira
//
//  madeira-bcd: a game's own launch switches, kept by its Windows path (AVX,
//  Report an NVIDIA GPU, Wine's C++ runtime), which every launch of the game
//  exports (BCDLaunch, LibraryBCD.swift).
//

import Foundation

/// Per-title launch switches that are not command-line arguments, keyed by
/// the game's Windows path.
enum LibraryPrefs {
    private static let avxKey = "madeira.library.avx"
    private static let vcrtKey = "madeira.library.wineVCRT"
    private static let nvidiaKey = "madeira.library.nvidia"
    private static let olderNvidiaKey = "madeira.library.olderNvidia"
    private static let realSuspendKey = "madeira.library.realSuspend"
    private static let gpuCardKey = "madeira.library.gpuCard"
    private static let japaneseKey = "madeira.library.japanese"
    private static let gameLocaleKey = "madeira.library.gameLocale"
    private static let steamServiceKey = "madeira.library.steamService"

    private static func dict<T>(_ key: String) -> [String: T] {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: T]) ?? [:]
    }

    private static func store<T>(_ value: T?, _ key: String, _ field: String) {
        var all: [String: T] = dict(key)
        all[field] = value
        UserDefaults.standard.set(all, forKey: key)
    }

    static func avx(_ windowsPath: String) -> Bool { (dict(avxKey) as [String: Bool])[windowsPath] ?? false }
    static func setAVX(_ on: Bool, for windowsPath: String) { store(on ? true : nil, avxKey, windowsPath) }

    static func wineVCRT(_ windowsPath: String) -> Bool { (dict(vcrtKey) as [String: Bool])[windowsPath] ?? false }
    static func setWineVCRT(_ on: Bool, for windowsPath: String) { store(on ? true : nil, vcrtKey, windowsPath) }

    static func nvidia(_ windowsPath: String) -> Bool { (dict(nvidiaKey) as [String: Bool])[windowsPath] ?? false }
    static func setNvidia(_ on: Bool, for windowsPath: String) { store(on ? true : nil, nvidiaKey, windowsPath) }

    /// "Older NVIDIA card (Direct3D 9)": D3D9 names a GeForce 7900 GS (D3D9Identity).
    static func olderNvidia(_ windowsPath: String) -> Bool { (dict(olderNvidiaKey) as [String: Bool])[windowsPath] ?? false }
    static func setOlderNvidia(_ on: Bool, for windowsPath: String) { store(on ? true : nil, olderNvidiaKey, windowsPath) }

    /// "Windows language": the locale and code page Wine runs the game with, and a font of that language
    /// (MADEIRA_GAME_LOCALE, WineProcessBridge.m madeira_game_locales). nil is Automatic, the device's language.
    enum GameLocale: String, CaseIterable {
        case japanese = "ja", simplifiedChinese = "zh-CN", traditionalChinese = "zh-TW"
        /// The menu's choices, Automatic first.
        static let choices: [GameLocale?] = [nil, .japanese, .simplifiedChinese, .traditionalChinese]
        /// The language's own name, as Steam's language list shows it.
        var name: String {
            switch self {
            case .japanese: return "日本語"
            case .simplifiedChinese: return "简体中文"
            case .traditionalChinese: return "繁體中文"
            }
        }
    }
    /// A game whose "Japanese locale" switch was turned on before there was a choice stays Japanese.
    static func gameLocale(_ windowsPath: String) -> GameLocale? {
        if let id = (dict(gameLocaleKey) as [String: String])[windowsPath], let locale = GameLocale(rawValue: id) { return locale }
        return (dict(japaneseKey) as [String: Bool])[windowsPath] == true ? .japanese : nil
    }
    static func setGameLocale(_ locale: GameLocale?, for windowsPath: String) {
        store(locale?.rawValue, gameLocaleKey, windowsPath)
        store(locale == .japanese ? true : nil, japaneseKey, windowsPath)
    }

    /// "Graphics card the game sees": a GPUCards id, nil for no choice.
    static func gpuCard(_ windowsPath: String) -> String? { (dict(gpuCardKey) as [String: String])[windowsPath] }
    static func setGPUCard(_ id: String?, for windowsPath: String) { store(id.flatMap { $0.isEmpty ? nil : $0 }, gpuCardKey, windowsPath) }

    /// "Pause threads fully" (BCDLaunch.realSuspend): nil is Automatic, true On, false Off.
    static func realSuspend(_ windowsPath: String) -> Bool? { (dict(realSuspendKey) as [String: Bool])[windowsPath] }
    static func setRealSuspend(_ on: Bool?, for windowsPath: String) { store(on, realSuspendKey, windowsPath) }

    /// (dock-client-service) "Steam's online service": the player turned it on and confirmed the warning (SteamService).
    /// Only the game's own toggle writes it. It is not a config line and not in `sharedSwitches`, so a shared setup, a
    /// recommended list, Get Help and auto-fix cannot turn it on.
    static func steamService(_ windowsPath: String) -> Bool { (dict(steamServiceKey) as [String: Bool])[windowsPath] ?? false }
    static func setSteamService(_ on: Bool, for windowsPath: String) { store(on ? true : nil, steamServiceKey, windowsPath) }

    /// The switches a shared setup carries (GameSetupShare.swift), by name; a switch
    /// that is off or unset is left out.
    static func sharedSwitches(_ windowsPath: String) -> [String: Any] {
        var out: [String: Any] = [:]
        if avx(windowsPath) { out["avx"] = true }
        if wineVCRT(windowsPath) { out["wineVCRT"] = true }
        if nvidia(windowsPath) { out["nvidia"] = true }
        if olderNvidia(windowsPath) { out["olderNvidia"] = true }
        // Japanese keeps the name it had as a switch of its own, which older versions read too.
        if let locale = gameLocale(windowsPath) {
            if locale == .japanese { out["japanese"] = true } else { out["gameLocale"] = locale.rawValue }
        }
        if let suspend = realSuspend(windowsPath) { out["realSuspend"] = suspend }
        if MadeiraConfig.flag("MADEIRA_SETUP_SHARE_WHOLE"), let card = gpuCard(windowsPath) { out["gpuCard"] = card }
        return out
    }

    /// A shared setup's switches replace the game's: one the setup leaves out is off.
    static func applySharedSwitches(_ switches: [String: Any], for windowsPath: String) {
        setAVX(switches["avx"] as? Bool ?? false, for: windowsPath)
        setWineVCRT(switches["wineVCRT"] as? Bool ?? false, for: windowsPath)
        setNvidia(switches["nvidia"] as? Bool ?? false, for: windowsPath)
        setOlderNvidia(switches["olderNvidia"] as? Bool ?? false, for: windowsPath)
        var locale: GameLocale?
        if let id = switches["gameLocale"] as? String { locale = GameLocale(rawValue: id) }
        else if (switches["japanese"] as? Bool) == true { locale = .japanese }
        setGameLocale(locale, for: windowsPath)
        setRealSuspend(switches["realSuspend"] as? Bool, for: windowsPath)
        if MadeiraConfig.flag("MADEIRA_SETUP_SHARE_WHOLE") { setGPUCard(switches["gpuCard"] as? String, for: windowsPath) }
    }

    /// A moved game has another Windows path: what is kept by the path is copied to the new one.
    static func copyAll(from old: String, to new: String) {
        guard GameMover.keepsSettings, old.lowercased() != new.lowercased() else { return }
        let defaults = UserDefaults.standard
        for key in [avxKey, vcrtKey, nvidiaKey, olderNvidiaKey, realSuspendKey, gpuCardKey, japaneseKey, gameLocaleKey, steamServiceKey] {
            var all = defaults.dictionary(forKey: key) ?? [:]
            all[new] = all[old]
            defaults.set(all, forKey: key)
        }
        // Kept by the path in lower case: what Madeira wrote or merged into the config, and the added .ini files.
        for key in ["madeira.recommended.applied", "madeira.recommended.merged", "madeira.recommended.mergeDeclined", GameIniFiles.listKey] {
            var all = defaults.dictionary(forKey: key) ?? [:]
            all[new.lowercased()] = all[old.lowercased()]
            defaults.set(all, forKey: key)
        }
        defaults.set(defaults.bool(forKey: "autoFixSelf.off." + old.lowercased()), forKey: "autoFixSelf.off." + new.lowercased())
        // The game's own config, Get Help's record and auto-fix's state (<hash>.cfg, .get-help.json, .auto-tune.json).
        guard let from = GameProfile(windowsPath: old).url?.deletingPathExtension(),
              let to = GameProfile(windowsPath: new).url?.deletingPathExtension() else { return }
        for ext in ["cfg", "get-help.json", "auto-tune.json"] {
            let target = to.appendingPathExtension(ext)
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.copyItem(at: from.appendingPathExtension(ext), to: target)
        }
    }

    /// An update, or another program picked for the game, gives it another Windows path: what is kept by the
    /// path goes along, unless the new path has settings of its own already.
    static func follow(from old: String, to new: String) {
        guard GameMover.keepsSettings, old != new, let from = GameProfile(windowsPath: old).url?.deletingPathExtension(),
              let to = GameProfile(windowsPath: new).url?.deletingPathExtension() else { return }
        let defaults = UserDefaults.standard, fm = FileManager.default
        let a = old.lowercased(), b = new.lowercased()
        if a != b {   // kept by the path in lower case
            guard !fm.fileExists(atPath: to.appendingPathExtension("cfg").path),
                  defaults.dictionary(forKey: "madeira.recommended.applied")?[b] == nil else { return }
            for ext in ["cfg", "get-help.json", "auto-tune.json"] where !fm.fileExists(atPath: to.appendingPathExtension(ext).path) {
                try? fm.copyItem(at: from.appendingPathExtension(ext), to: to.appendingPathExtension(ext))
            }
            for key in ["madeira.recommended.applied", "madeira.recommended.merged", "madeira.recommended.mergeDeclined", GameIniFiles.listKey] {
                var all = defaults.dictionary(forKey: key) ?? [:]
                guard let value = all[a] else { continue }
                all[b] = value
                defaults.set(all, forKey: key)
            }
            if defaults.bool(forKey: "autoFixSelf.off." + a) { defaults.set(true, forKey: "autoFixSelf.off." + b) }
        }
        for key in [avxKey, vcrtKey, nvidiaKey, olderNvidiaKey, realSuspendKey, gpuCardKey, japaneseKey, gameLocaleKey] {
            var all = defaults.dictionary(forKey: key) ?? [:]
            guard let value = all[old], all[new] == nil else { continue }
            all[new] = value
            defaults.set(all, forKey: key)
        }
    }

    /// FNV-1a over a string: stable across launches, unlike String.hashValue.
    /// Names a game's config file (GameProfiles.swift) and fingerprints the
    /// recommended settings Madeira wrote (GameRecommendationsApply.swift).
    static func stableHash(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }
}
