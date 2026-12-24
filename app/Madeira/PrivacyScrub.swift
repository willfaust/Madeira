// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 ft7t8drgwf-wq
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
//  Takes personal details out of text before Madeira hands it to someone
//  else: Get Help from Claude's report (ClaudeHelp.swift) and the logs a
//  player shares from Settings. Players post these files in public Discord
//  channels, and the logs carry more than they look like they do: Epic's
//  one-time sign-in code and account name on the game's command line
//  (-AUTH_PASSWORD=, -epicusername=), Steam IDs inside save paths, the
//  Windows user folder of a prefix copied from a Mac, and the app's
//  container path, which is unique to one install.
//
//  Each rule is a pattern and what replaces it. A rule runs on a line only
//  when the line holds one of its hints (lower-cased), so most lines of a
//  30 MB log cost one lower-casing and a few substring checks.
//  tests/host/check-privacy-scrub.py runs every pattern on sample lines.
//
//  What is kept on purpose: loopback, LAN and VPN addresses (127.x, 10.x,
//  172.16-31.x, 192.168.x: they say nothing about who someone is and
//  LocalDevVPN's 10.7.x.x matters for JIT), version numbers that look
//  like addresses (v1.9.7.17, 6.0.0.0, EOSSDK-Win64-Shipping-1.17.1.3.dll),
//  Wine's generic user names (mobile, steamuser), COM GUIDs, memory
//  addresses, shader and symbol names, and values Madeira already wrote as
//  <redacted>.
//

import Foundation

enum PrivacyScrub {
    struct Rule {
        let name: String
        /// The rule runs only on a line that holds one of these (lower-cased);
        /// empty runs it on every line.
        let hints: [String]
        let regex: NSRegularExpression
        let template: String
        /// The shortest text the pattern can match (UTF-8 bytes): a shorter line skips it.
        let minLength: Int

        init(_ name: String, hints: [String], _ pattern: String, _ template: String, caseInsensitive: Bool = false,
             minLength: Int = 0) {
            self.name = name
            self.hints = hints
            self.minLength = minLength
            // The patterns are fixed and checked by the host test, so a bad one is a bug.
            self.regex = try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
            self.template = template
        }
    }

    /// Windows user names that belong to Wine, not to a person.
    static let genericUsers = "mobile|steamuser|crossover|wineuser|public|default|default user|all users"

    /// In order: a container path before the home-folder rule, a URL login
    /// before the e-mail rule (both have an @), field values before long ids.
    static let rules: [Rule] = [
        // RULE container
        Rule("container", hints: ["/containers/"],
             #"(?:/private)?/var/mobile/Containers/(?:Data|Shared/AppGroup|Bundle)/(?:Application/|PluginKitPlugin/)?[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#,
             "<app>", caseInsensitive: true),
        // RULE user-folder-space: a user folder whose name holds a space or an apostrophe
        // (C:\users\First Last\AppData); only before a folder every profile has, so a
        // sentence that names a path is left alone
        Rule("user-folder-space", hints: ["users", "/home/"],
             #"((?:[/\\]users[/\\]+|/home/))(?!(?:mobile|steamuser|crossover|wineuser|shared|public|default|default user|all users|<user>)[/\\])[^/\\"\r\n:]{1,64}(?=[/\\]+(?:AppData|Application Data|Local Settings|Documents|My Documents|Desktop|Downloads|Saved Games|Library|Pictures|Music|Videos|OneDrive|Temp)(?:[/\\"'\s]|$))"#,
             "$1<user>", caseInsensitive: true),
        // RULE unix-home
        Rule("unix-home", hints: ["/users/", "/home/"],
             #"(/(?:Users|home)/)(?!(?:mobile|steamuser|crossover|wineuser|Shared|Public|Default)(?=[/"'\s]|$))[^/\\\s"':]+"#,
             "$1<user>", caseInsensitive: true),
        // RULE windows-user
        Rule("windows-user", hints: ["users\\"],
             #"([A-Za-z]:\\+users\\+)(?!(?:mobile|steamuser|crossover|wineuser|public|default user|default|all users)(?=[\\"'\s]|$))[^\\/\s"':]+"#,
             "$1<user>", caseInsensitive: true),
        // RULE url-login
        Rule("url-login", hints: ["://"],
             #"(://)[^/\s:@"']+:[^/\s@"']+@"#,
             "$1<login>@"),
        // RULE email
        Rule("email", hints: ["@"],
             #"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}(?![A-Za-z0-9])"#,
             "<email>"),
        // RULE bearer
        Rule("bearer", hints: ["bearer"],
             #"(Bearer\s+)[A-Za-z0-9._~+/=-]+"#,
             "$1<token>", caseInsensitive: true),
        // RULE jwt
        Rule("jwt", hints: ["eyj"],
             #"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+"#,
             "<token>"),
        // RULE amazon-token: Amazon's access and refresh tokens ("Atna|...", "Atnr|..."), also inside an address
        Rule("amazon-token", hints: ["atna", "atnr"],
             #"\bAtn[ar](?:\||%7C)[A-Za-z0-9._~+/=%-]+"#,
             "<token>", caseInsensitive: true),
        // RULE sign-in-code: the one-use code and proof of a store's sign-in page, and the id a device registered under
        Rule("sign-in-code", hints: ["authorization_code", "code_verifier", "device_serial", "hardwarehash"],
             #"((?:authorization_code|code_verifier|device_serial(?:_number)?|hardwareHash)\\*"?\s*[=:]\s*\\*"?)(?!<[a-z-]+>)[^\s"\\&,;)]+"#,
             "$1<hidden>", caseInsensitive: true),
        // RULE signed-address: the part of a download address that lets anyone use it
        Rule("signed-address", hints: ["signature=", "policy=", "key-pair-id=", "x-amz-"],
             #"([?&](?:Signature|Policy|Key-Pair-Id|X-Amz-(?:Signature|Credential|Security-Token))=)(?!<[a-z-]+>)[^\s"'\\&]+"#,
             "$1<hidden>", caseInsensitive: true),
        // The next three run before secret-field, which stops at the first space: a store's
        // display name may hold spaces, commas or an apostrophe (-epicusername=First Last).
        // RULE epic-name: up to the closing quote, the next -epic... argument, the next URL field or the line's end.
        // It also finishes a line an older version cut short (-epicusername=<hidden> Last)
        Rule("epic-name", hints: ["epic"],
             #"(epic(?:user|display)name=\\*"?)(?!<[a-z-]+>(?:\\*"|\s+[-/+]|&|\s*$))(?!\\*"|\s|&|$)[^"\r\n]*?(?=\\*"|\s+-epic[a-z]+=|&[a-z_]+=|\s*$)"#,
             "$1<hidden>", caseInsensitive: true),
        // RULE quoted-argument: "-name=First Last", quoted around the whole argument
        Rule("quoted-argument", hints: ["\"-", "\"/"],
             #"("[-/]{1,2}[A-Za-z_-]*(?:password|passwd|token|secret|username|user_name|userid|user_id|accountid|account_id|accountname|account_name|personaname|persona_name|displayname|display_name|nickname)[=:])(?!<[a-z-]+>\\*"|\\*")[^"\r\n]*?(?=\\*")"#,
             "$1<hidden>", caseInsensitive: true),
        // RULE argv-line: one argument on a line of its own, "[WineProc] argv[7] = -name=First Last"
        Rule("argv-line", hints: ["argv["],
             #"(argv\[[0-9]+\] = [-/+]{1,2}[A-Za-z_-]*(?:password|passwd|token|secret|username|user_name|userid|user_id|accountid|account_id|accountname|account_name|personaname|persona_name|displayname|display_name|nickname)[=:])(?!<[a-z-]+>\s*$)[^\s"].*$"#,
             "$1<hidden>", caseInsensitive: true),
        // RULE player-name: a game's own line, "PlayerName=First Last PlayerID=..." (Rocket League)
        Rule("player-name", hints: ["player"],
             #"(player_?name=[ \t]*\\*"?)(?!<[a-z-]+>)(?!\\*"|\s|$)[^"\r\n]*?(?=\\*"|\s+[A-Za-z_]+=|&[a-z_]+=|\s*$)"#,
             "$1<hidden>", caseInsensitive: true),
        // RULE epic-id: an Epic account id where the text around it says so (Rocket League prints it on many lines);
        // other 32-digit values (file hashes, asset ids) stay
        Rule("epic-id", hints: ["epic", "for player '", "user=(", "registered key for ", "save data ", "into eos "],
             #"(Epic\||for player '|PlayerID '|User=\(|/identities/|/epic/friends/v[0-9]+/|SaveDataEpic[/\\]+[A-Za-z_]+[/\\]+|Registered key for |uploading save data |into EOS )[0-9a-f]{32}(?![0-9a-f])"#,
             "$1<epic-id>", caseInsensitive: true),
        // RULE secret-field: key=value, key: value, "key": "value", "key" "value" (Steam's .vdf files), -key=value
        Rule("secret-field", hints: ["pass", "token", "secret", "user", "account", "persona", "display", "steamid", "steam_id",
                                     "appleid", "apple_id", "email", "cookie", "session", "ticket", "apikey", "api_key",
                                     "authorization", "exchange", "refresh", "epicuid"],
             #"((?:^|[^A-Za-z0-9])"?[A-Za-z_-]*(?:password|passwd|token|secret|username|user_name|userid|user_id|epicuid|accountid|account_id|accountname|account_name|personaname|persona_name|displayname|display_name|steamid|steam_id|appleid|apple_id|email|cookie|sessionid|session_id|ticket|apikey|api_key|authorization|exchangecode|exchange_code)\\*"?(?:\s*[=:]\s*\\*"?|"\s+"))(?!\\+")(?!(?:\d{1,4}|true|false|yes|no|none|null|nil|ok|unused|empty|<[a-z-]+>)(?=[\s"\\&,;)]|$))(?:(?<=")[^"\r\n]+|[^\s"&,;)]+)"#,
             "$1<hidden>", caseInsensitive: true),
        // RULE xml-field: <UserName>First Last</UserName>, a game's own .xml settings
        Rule("xml-field", hints: ["</"],
             #"(<[A-Za-z_-]*(?:password|passwd|token|secret|username|user_name|userid|user_id|accountid|account_id|accountname|account_name|personaname|persona_name|displayname|display_name|playername|player_name|nickname|steamid|email|sessionid|session_id)>)[^<\r\n]+(?=</)"#,
             "$1<hidden>", caseInsensitive: true),
        // RULE steam-login
        Rule("steam-login", hints: ["logging in user", "logged in as", "signed in as"],
             #"((?:Logging in user|logged in as|signed in as)\s+'?)[^'\s,;]+"#,
             "$1<user>", caseInsensitive: true),
        // RULE steam-id64
        Rule("steam-id64", hints: ["7656119"],
             #"(?<![0-9])7656119[0-9]{10}(?![0-9])"#,
             "<steam-id>"),
        // RULE steam-id3
        Rule("steam-id3", hints: ["u:1:"],
             #"\[U:1:[0-9]+\]"#,
             "[U:1:<steam-id>]", caseInsensitive: true),
        // RULE steam-id2
        Rule("steam-id2", hints: ["steam_"],
             #"\bSTEAM_[0-5]:[01]:[0-9]+\b"#,
             "<steam-id>"),
        // RULE ipv4: public addresses only; not after a v or "version", not ending in .0
        Rule("ipv4", hints: ["."],
             #"(?<![0-9.A-Za-z_-])(?<!version )(?<!Version )(?!(?:0|10|127|169\.254|192\.168|172\.(?:1[6-9]|2[0-9]|3[01])|22[4-9]|2[3-5][0-9])\.)(?:(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9][0-9]?)(?!\.?[0-9]|\.[A-Za-z])"#,
             "<ip>", minLength: 7),
        // RULE ipv6-full
        Rule("ipv6-full", hints: [":"],
             #"(?<![0-9A-Za-z:])(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}(?![0-9A-Za-z:])"#,
             "<ip>", minLength: 15),
        // RULE ipv6-short: has "::", a digit, and is not loopback or link-local
        Rule("ipv6-short", hints: ["::"],
             #"(?<![0-9A-Za-z:])(?=[0-9A-Fa-f:]*[0-9])(?!fe80:)(?:[0-9A-Fa-f]{1,4}:){1,6}:(?:[0-9A-Fa-f]{1,4}:){0,5}[0-9A-Fa-f]{1,4}(?![0-9A-Za-z:])"#,
             "<ip>", caseInsensitive: true),
        // RULE mac
        Rule("mac", hints: [":", "-"],
             #"(?<![0-9A-Fa-f:-])(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}(?![0-9A-Fa-f:-])"#,
             "<mac>", minLength: 17),
        // RULE long-hex: 48+ random-looking hex digits (session tickets; addresses and
        // hashes are shorter, and memory dumps have runs of zeros)
        Rule("long-hex", hints: [],
             #"(?<![0-9A-Fa-f])(?![0-9A-Fa-f]*0000)[0-9A-Fa-f]{48,}(?![0-9A-Fa-f])"#,
             "<long-id>", minLength: 48),
    ]

    /// (launch-logs) Every hint of every rule, looked for in one walk over a line, and each rule's own ones.
    private static let words = LogWords(Array(Set(rules.flatMap(\.hints))).sorted(), ignoringCase: true)
    private static let hintSets = rules.map { words.set($0.hints) }

    /// (launch-logs) The rules whose hints (".", ":", "-", none) are on most lines, and what a text they match must hold.
    private struct Shape: OptionSet {
        let rawValue: Int
        static let ipv4 = Shape(rawValue: 1), ipv6Full = Shape(rawValue: 2), mac = Shape(rawValue: 4), longHex = Shape(rawValue: 8)
    }
    private static let shapes: [Shape] = rules.map {
        ["ipv4": .ipv4, "ipv6-full": .ipv6Full, "mac": .mac, "long-hex": .longHex][$0.name] ?? []
    }

    private static func shapes(_ b: UnsafeBufferPointer<UInt8>) -> Shape {
        var out: Shape = []
        var dots = 0            // dots in this run of digits and dots, each with a digit before it
        var hex = 0             // this run of hex digits
        var colons = 0          // colons in this run of hex digits and colons
        var separators = 0      // ":" and "-" in this run of hex digits and those two
        var last: UInt8 = 0
        for c in b {
            let digit = c >= 0x30 && c <= 0x39
            if digit {
                if dots >= 3 { out.insert(.ipv4) }
            } else if c == 0x2E, last >= 0x30, last <= 0x39 { dots += 1 } else { dots = 0 }
            if digit || (c | 0x20 >= 0x61 && c | 0x20 <= 0x66) {
                hex += 1
                if hex >= 48 { out.insert(.longHex) }
            } else {
                hex = 0
                if c == 0x3A { colons += 1; separators += 1; if colons >= 7 { out.insert(.ipv6Full) } }
                else if c == 0x2D { separators += 1; colons = 0 }
                else { colons = 0; separators = 0 }
                if separators >= 5 { out.insert(.mac) }
            }
            last = c
        }
        return out
    }

    /// The same as `line`'s own loop, with the hints and shapes looked up once; nil for a line that is not ASCII.
    private static func quick(_ text: String) -> String? {
        func look(_ s: String) -> (found: LogWords.Found, shapes: Shape)? {
            LogWords.bytes(of: s) { b in words.find(b).map { ($0, shapes(b)) } } ?? nil
        }
        guard var now = look(text) else { return nil }
        var out = text
        let length = text.utf8.count
        for (i, rule) in rules.enumerated() where length >= rule.minLength
            && (rule.hints.isEmpty || now.found.any(hintSets[i])) && now.shapes.isSuperset(of: shapes[i]) {
            let replaced = rule.regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: rule.template)
            if replaced != out {
                out = replaced
                guard let again = look(out) else { return nil }
                now = again
            }
        }
        return out
    }

    /// One line, scrubbed.
    static func line(_ text: String) -> String {
        if LogWords.on, let out = quick(text) { return out }
        var out = text
        var lower = text.lowercased()
        let length = text.utf8.count
        // The ipv4, ipv6, mac and long-hex hints (".", ":", "-", none) are on most lines,
        // so the length check is what spares a short line those patterns.
        for rule in rules where length >= rule.minLength
            && (rule.hints.isEmpty || rule.hints.contains(where: { lower.contains($0) })) {
            let range = NSRange(out.startIndex..., in: out)
            let replaced = rule.regex.stringByReplacingMatches(in: out, range: range, withTemplate: rule.template)
            if replaced != out { out = replaced; lower = out.lowercased() }
        }
        return out
    }

    /// Several lines, scrubbed one by one.
    static func text(_ text: String) -> String {
        // Swift reads "\r\n" as one character, which is not "\n" (hunt2-report-files).
        text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.map { line(String($0)) }.joined(separator: "\n")
    }

    /// Writes a scrubbed copy of `source` to `target`, line by line (a log can be tens of MB).
    /// `fromByte` skips the start of the file: the copy then begins at the next whole line.
    @discardableResult
    static func copy(from source: URL, to target: URL, fromByte: UInt64 = 0) throws -> Int {
        let fm = FileManager.default
        try? fm.removeItem(at: target)
        guard fm.createFile(atPath: target.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
        }
        let out = try FileHandle(forWritingTo: target)
        defer { try? out.close() }
        var buffer = Data()
        var changed = 0
        var failed: Error?
        LogLines.forEach(in: source, fromByte: fromByte) { raw in
            guard failed == nil else { return }
            let clean = line(raw)
            if clean != raw { changed += 1 }
            buffer.append(contentsOf: clean.utf8)
            buffer.append(0x0A)
            if buffer.count >= 1 << 20 {
                do { try out.write(contentsOf: buffer) } catch { failed = error }
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if let failed { throw failed }
        if !buffer.isEmpty { try out.write(contentsOf: buffer) }
        return changed
    }
}

/// Reads a log a line at a time in 1 MB chunks, the way LogSummary does: logs
/// are too big to load whole, and a line longer than 1 MB is dropped.
enum LogLines {
    static func forEach(in url: URL, fromByte: UInt64 = 0, _ body: (String) -> Void) {
        scan(in: url, fromByte: fromByte) { body($0); return true }
    }

    /// Whether any line matches; stops reading at the first one.
    static func contains(in url: URL, where match: (String) -> Bool) -> Bool {
        var found = false
        scan(in: url) { line in
            if match(line) { found = true; return false }
            return true
        }
        return found
    }

    /// Calls `body` for each line until it returns false.
    static func scan(in url: URL, fromByte: UInt64 = 0, _ body: (String) -> Bool) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var skipPartial = false
        if fromByte > 0 {
            if (try? handle.seek(toOffset: fromByte)) == nil { return }
            skipPartial = true
        }
        var carry = Data()
        var droppingLongLine = false
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            carry.append(chunk)
            var start = carry.startIndex
            while let nl = carry[start...].firstIndex(of: 0x0A) {
                if skipPartial {
                    skipPartial = false
                } else if !droppingLongLine {
                    var line = String(decoding: carry[start..<nl], as: UTF8.self)
                    if line.hasSuffix("\r") { line.removeLast() }
                    if !body(line) { return }
                }
                droppingLongLine = false
                start = carry.index(after: nl)
            }
            carry = Data(carry[start...])
            if carry.count > 1 << 20 { carry.removeAll(keepingCapacity: true); droppingLongLine = true; skipPartial = false }
        }
        if !skipPartial, !droppingLongLine, !carry.isEmpty { _ = body(String(decoding: carry, as: UTF8.self)) }
    }
}
