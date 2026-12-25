import CryptoKit
import Foundation

/// What a session runs, from the environment the interface set (MADEIRA_EXE,
/// MADEIRA_ARGS, ...) and the config files: madeira.cfg, then the game's own.
final class Launch {
    /// The program, as Windows names it, and its arguments.
    let program: String, arguments: [String]
    /// The folder it starts in, as the guest's Linux names it.
    let cwd: String
    let waitsForChildren: Bool
    private let argv: [String], env: [String: String], width: Int, height: Int, cpus: Int

    /// `prefix`: the Windows prefix in the app's Documents, /home/user/.wine to the guest.
    init?(prefix: String) {
        let configured = Self.applyConfig()
        let setting = Self.setting
        defer { for n in ["MADEIRA_WORKDIR", "MADEIRA_STEAM_APPID", "MADEIRA_STEAM_APPPATH", "MADEIRA_NO_STEAM_IDENTITY"] { unsetenv(n) } }

        let exe = setting("MADEIRA_EXE") ?? "winecfg.exe"
        // (a name alone is one of Windows' own programs)
        let program = exe.contains("\\") || exe.dropFirst().first == ":" ? exe : "C:\\windows\\system32\\" + exe
        self.program = program
        guard let args = Self.split(setting("MADEIRA_ARGS") ?? "") else {
            engineLog("[launch] the arguments are malformed or too many")
            return nil
        }
        arguments = args
        width = setting("MADEIRA_SCREEN_W").flatMap { Int($0) } ?? 1280
        height = setting("MADEIRA_SCREEN_H").flatMap { Int($0) } ?? 720
        cpus = max(1, min(setting("MADEIRA_CPU_COUNT").flatMap { Int($0) } ?? 4, 16))
        waitsForChildren = setting("MADEIRA_WAIT_CHILDREN") != "0"

        // The working folder: the launch's own, or the program's.
        let folder = setting("MADEIRA_WORKDIR") ?? program.components(separatedBy: "\\").dropLast().joined(separator: "\\")
        cwd = Self.guestPath(folder, prefix: prefix) ?? "/home/user/.wine/drive_c"

        // Every program needs a desktop to be on; one that isn't explorer
        // with a desktop of its own gets explorer's, as large as the screen.
        let name = (program as NSString).components(separatedBy: "\\").last!.lowercased()
        let own = name == "explorer.exe" && args.contains { $0.lowercased().hasPrefix("/desktop") }
        argv = ["/opt/wine/lib/wine/x86_64-unix/wine"] + (own ? [] : ["C:\\windows\\system32\\explorer.exe", "/desktop=Default,\(width)x\(height)"]) + [program] + args

        var e: [String: String] = [
            "HOME": "/home/user", "USER": "madeira", "LOGNAME": "madeira", "PATH": "/opt/wine/bin:/usr/bin:/bin", "TMPDIR": "/tmp",
            "LD_LIBRARY_PATH": "/opt/wine/lib/wine/x86_64-unix", // (Wine's unix libraries need each other by name)
            "XDG_CACHE_HOME": "/home/user/.wine/.cache", // (where Wine looks for downloads of its own: WinePrefix.m puts Gecko's there)
            "WINEPREFIX": "/home/user/.wine", "WINEDEBUG": InputSettings.shared.diagnostics ? "warn+all,trace+loaddll" : "fixme-all",
            "LANG": Locale.current.language.languageCode.map { "\($0.identifier)_\(Locale.current.region?.identifier ?? "US").UTF-8" } ?? "en_US.UTF-8",
            "TZ": TimeZone.current.identifier,
            // Direct3D: how the guest's DXMT talks to the app's (dxmt/src/winemetal/wasm)
            "WINEMETAL_ARENA": "high", "WINEMETAL_POLLTTL": "20000",
            // Direct3D 11: DXMT in the app, or with d3d11 = guest among the game's code (guest/stage-root.py)
            "WINEDLLPATH": "/opt/wine/lib/d3d11-" + ((MadeiraConfig.gameValue("d3d11") ?? MadeiraConfig.get("d3d11")) == "guest" ? "guest" : "app"),
        ]
        // (Windows' services are started for the desktop and for one-time installs;
        // a game seldom needs one, by itself or with Steam's client beside it, and
        // they take memory. A program that asks for one still gets it)
        if (!own || Self.dockGame) && setting("MADEIRA_SERVICES") != "1" { e["WINEFEXWASM_NOSERVICES"] = "1" }
        for (k, v) in ProcessInfo.processInfo.environment where configured.contains(k) || Self.passed.contains(where: k.hasPrefix) { e[k] = v }
        e["WINEDLLOVERRIDES"] = Self.overrides(with: e["WINEDLLOVERRIDES"] ?? "")
        if madeira_japanese_locale() != 0 {
            if e["LC_ALL"]?.hasPrefix("ja") != true { e["LC_ALL"] = "ja_JP.UTF-8" }
            e["LANG"] = e["LC_ALL"]
        }
        // A Steam game started by itself is told which it is. In a Dock
        // session Steam's own client does that, and a game of another store
        // must not think it's Steam's.
        if setting("MADEIRA_DOCK_SESSION") != "1", setting("MADEIRA_NO_STEAM_IDENTITY") != "1", let id = setting("MADEIRA_STEAM_APPID"), UInt32(id) != nil {
            e["SteamAppId"] = id
            e["SteamGameId"] = id
            if let p = setting("MADEIRA_STEAM_APPPATH"), !p.contains("..") { e["SteamAppPath"] = p }
        }
        env = e
        for (i, a) in Self.redacted(args).enumerated() { engineLog("[launch] argument \(i + 1): \(a)") }

        // (after the config: a file that isn't there would leave an empty desktop)
        if program.uppercased().hasPrefix("C:"), !program.lowercased().hasPrefix("c:\\windows\\"), Self.guestPath(program, prefix: prefix) == nil {
            engineLog("[launch] there is no \(program)")
            return nil
        }
    }

    /// Names in the app's environment that are the guest's too.
    private static let passed = ["MADEIRA_", "DXMT_", "WINE", "MONO_", "LC_ALL"]

    func json() -> Data? {
        try? JSONSerialization.data(withJSONObject: [
            "argv": argv, "env": env, "cwd": cwd, "uid": Int(getuid()), "gid": Int(getgid()), "cpus": cpus, "display": "\(width)x\(height)",
            "solo": busy, "verbose": InputSettings.shared.diagnostics,
            "tune": Self.tuning(),
            // (the app's services for games of these stores, on the device's own loopback: GalaxyListener, EAService)
            "appPorts": [9977, 3216],
        ] as [String: Any])
    }
    /// madeira.cfg `engine-tune` (or the game's): JSON over the page's own TUNE (session.js), to try something without a build.
    private static func tuning() -> Any {
        var tune = dockGame ? besideSteam : [:]
        if let t = MadeiraConfig.gameValue("engine-tune") ?? MadeiraConfig.get("engine-tune"),
           let own = try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: [String: Any]] {
            for (part, values) in own { tune[part, default: [:]].merge(values) { $1 } }
        }
        return tune
    }
    private static func setting(_ n: String) -> String? { getenv(n).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 } }
    /// A game that Steam's own client runs beside (a Dock session, not one of one-time installs).
    private static var dockGame: Bool { setting("MADEIRA_DOCK_SESSION") == "1" && setting("MADEIRA_DOCK_INSTALLS_SESSION") != "1" }
    /// Steam's client takes some 300 MB of the web view's 2 GB, so its game keeps less in
    /// memory: a smaller buffer for what is paged, small blocks paged too, sooner, and of
    /// translated code a sixth (some 40 KB of WebKit's for each unit by itself: 1 GB less).
    private static let besideSteam: [String: [String: Any]] = ["kernel": ["pagedFramesMB": 96, "pagedTightMB": 700], "thread": ["unitBudget": 5000]]

    /// Wine takes its own DLL where system32 has another one, unless it's told
    /// not to: for Microsoft's C++ runtime, when the app has it (WinePrefix.m
    /// links it there), and OpenGL on Direct3D 12, when the build has it. What
    /// a config says about a DLL stands.
    private static func overrides(with own: String) -> String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var names: [String] = []
        if getenv("MADEIRA_WINE_VCRT").map({ $0.pointee == 49 }) != true {
            for d in ["vcruntime", "vcruntime32"] { names += (try? FileManager.default.contentsOfDirectory(atPath: docs.appendingPathComponent(d).path)) ?? [] }
        }
        if GuestFiles.program("opengl32.dll") != nil, getenv("MADEIRA_OPENGL").map({ $0.pointee == 48 }) != true { names.append("opengl32.dll") } // (0: Wine's, which has no driver)
        let said = Set(own.split(separator: ";").flatMap { ($0.split(separator: "=").first ?? "").split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        let ours = Set(names.map { $0.lowercased() }.filter { $0.hasSuffix(".dll") }.map { String($0.dropLast(4)) }).subtracting(said).sorted()
        return [own, ours.isEmpty ? "" : ours.joined(separator: ",") + "=n,b"].filter { !$0.isEmpty }.joined(separator: ";")
    }

    // MARK: - Programs

    func isMain(_ path: String) -> Bool { path.lowercased().components(separatedBy: "\\").last == program.lowercased().components(separatedBy: "\\").last }
    /// Programs a session doesn't go on for: Windows' own, and games' crash reporters.
    static func isHelper(_ path: String) -> Bool {
        let p = path.lowercased(), name = p.components(separatedBy: "\\").last ?? p
        return p.hasPrefix("c:\\windows\\") || ["crash", "report", "werfault", "bugsplat", "redist"].contains { name.contains($0) }
    }

    /// Threads that were busy in the program's last sessions, by their number
    /// after its pid: they start with a worker of their own (session.js). An
    /// argument can give a program more threads or fewer, and so other
    /// numbers: each set of arguments has its own list, and a new set begins
    /// with the program's latest.
    private static let busyKey = "engineBusyThreads"
    private static var busyThreads: [String: [Int]] { UserDefaults.standard.dictionary(forKey: busyKey) as? [String: [Int]] ?? [:] }
    private var busyNames: [String] {
        let name = program.lowercased(), line = Self.redacted(arguments).joined(separator: " ") // (without its sign-in token, which is another each time)
        guard !line.isEmpty else { return [name] }
        return [name + " " + SHA256.hash(data: Data(line.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined(), name]
    }
    private var busy: [Int] { busyNames.lazy.compactMap { Self.busyThreads[$0] }.first ?? [] }
    func remember(busy tids: [Int]) {
        var all = Self.busyThreads
        for n in busyNames { all[n] = tids }
        UserDefaults.standard.set(all, forKey: Self.busyKey)
    }

    // MARK: - Paths and arguments

    /// A Windows path as the guest's Linux names it, each part as the folder has it (Windows doesn't tell case apart). nil: it isn't there.
    static func guestPath(_ path: String, prefix: String) -> String? {
        let parts = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init)
        guard let drive = parts.first?.lowercased(), drive.count == 2, drive.hasSuffix(":"), !parts.contains("..") else { return nil }
        let fm = FileManager.default
        var host = drive == "c:" ? prefix + "/drive_c" : prefix + "/dosdevices/" + drive
        var guest = "/home/user/.wine" + host.dropFirst(prefix.count)
        guard fm.fileExists(atPath: host) else { return nil }
        if drive == "c:", parts.count > 1, parts[1].lowercased() == "windows" { return guest + "/" + parts.dropFirst().joined(separator: "/").lowercased() } // (the app's own: fs/host_fs.h)
        for p in parts.dropFirst() {
            var name = p
            if !fm.fileExists(atPath: host + "/" + p) {
                guard let n = try? fm.contentsOfDirectory(atPath: host).first(where: { $0.caseInsensitiveCompare(p) == .orderedSame }) else { return nil }
                name = n
            }
            host += "/" + name
            guest += "/" + name
        }
        return guest
    }

    /// Splits a command line as Windows does (CommandLineToArgvW): at most 64 arguments in 4 KB, nil when it can't be.
    static func split(_ line: String) -> [String]? {
        let s = Array(line.utf8)
        guard s.count < 4096, !s.contains(where: { ($0 < 32 && $0 != 9) || $0 == 127 }) else { return nil }
        var out: [String] = [], i = 0
        while true {
            while i < s.count, s[i] == 32 || s[i] == 9 { i += 1 }
            if i == s.count { return out }
            if out.count == 64 { return nil }
            var arg: [UInt8] = [], quoted = false, slashes = 0
            while i < s.count, quoted || (s[i] != 32 && s[i] != 9) {
                switch s[i] {
                case 0x5c: arg.append(0x5c); slashes += 1
                case 0x22:
                    arg.removeLast(slashes / 2)
                    if slashes % 2 == 1 { arg[arg.count - 1] = 0x22 } // (\" is a quote itself)
                    else if quoted, i + 1 < s.count, s[i + 1] == 0x22 { arg.append(0x22); i += 1 }
                    else { quoted.toggle() }
                    slashes = 0
                default: arg.append(s[i]); slashes = 0
                }
                i += 1
            }
            if quoted { return nil }
            out.append(String(decoding: arg, as: UTF8.self))
        }
    }

    /// Arguments as the log may have them: a sign-in token or password is not for it.
    private static func redacted(_ args: [String]) -> [String] {
        var next: Int32 = 0
        return args.map { a in
            var shown = [CChar](repeating: 0, count: 4200)
            _ = madeira_redact_arg_a(a, &next, &shown, shown.count)
            return String(cString: shown)
        }
    }

    // MARK: - Config files

    // What a launch sets for itself wins over madeira.cfg's line for the same
    // name; the game's own config wins over both.
    private static let perLaunch = ["MADEIRA_DESKTOP", "MADEIRA_CPU_COUNT", "DXMT_D9_ANISO_LIMIT", "MADEIRA_DINPUT_PAD", "MADEIRA_FRAMEGEN",
        "DXMT_ENABLE_NVEXT", "DXMT_WSI_MONITOR_IDENTITY", "DXMT_WSI_MODE_TABLE", "MADEIRA_GPU_VENDOR", "MADEIRA_GPU_DEVICE", "MADEIRA_GPU_NAME"]
    private static let endWithLaunch = perLaunch + ["MADEIRA_DIRECT_WINDOW_SIZE", "MADEIRA_SERVICES"]
    /// What the names a config set were before.
    private static var before: [String: String?] = [:]

    /// `env.NAME = value` lines, into the app's environment: the app's side of
    /// Direct3D reads it too. -> the names they set.
    private static func applyConfig() -> Set<String> {
        let locked = Set((getenv("MADEIRA_ENV_LOCKED").map { String(cString: $0) } ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        let own = Set(perLaunch.filter { getenv($0) != nil })
        var names = Set<String>()
        func apply(_ text: String?, keeping kept: Set<String>) {
            for line in (text ?? "").split(whereSeparator: \.isNewline) {
                let l = line.trimmingCharacters(in: .whitespaces)
                guard l.hasPrefix("env."), let eq = l.firstIndex(of: "=") else { continue }
                let k = l[l.index(l.startIndex, offsetBy: 4)..<eq].trimmingCharacters(in: .whitespaces), v = l[l.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                if k.isEmpty { continue }
                if kept.contains(k) || locked.contains(k) { engineLog("[config] \(k) is the launch's own; the config's \(v) is ignored"); continue }
                if before[k] == nil { before[k] = .some(getenv(k).map { String(cString: $0) }) }
                setenv(k, v, 1)
                names.insert(k)
                engineLog("[config] \(k)=\(v)")
            }
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        apply(try? String(contentsOf: docs.appendingPathComponent("madeira.cfg"), encoding: .utf8), keeping: own)
        if let game = getenv("MADEIRA_CFG_GAME").map({ String(cString: $0) }), !game.isEmpty { apply(try? String(contentsOfFile: game, encoding: .utf8), keeping: []) }
        // (shaders converted once are kept for the next session, under Library/Caches)
        if getenv("DXMT_IOS_CACHE_DIR") == nil { setenv("DXMT_IOS_CACHE_DIR", "1", 0) }
        return names
    }
    /// The launch's own settings end with it.
    static func clearEnvironment() {
        for (k, v) in before { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        before = [:]
        for n in endWithLaunch { unsetenv(n) }
    }
}
