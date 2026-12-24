// SPDX-License-Identifier: GPL-3.0-or-later
// [web-window] Stands in for WebWindow.swift (iOS's WebKit) in run.sh: the real server and wire of WebWindowCore.swift,
// with scripted pages. Prints the port and the key, then every frame it gets. A test session only: it prints contents.
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let say = { (l: WebLink, op: WebFrame.Op, v: UInt32, id: UInt32, f: [String]) in l.send(WebFrame(op, view: v, id: id, f)) }
let gate = NSLock()
var address: [UInt32: String] = [:], title = "", jar: [[String]] = [], nav = 0
let server = WebServer(onLink: { l in print("LINK \(l.program) \(l.folder)") }, onFrame: { l, f in
    gate.lock(); defer { gate.unlock() }
    print("GOT \(f.op) \(f.view == 0 ? "-" : "v") \(f.fields.joined(separator: " | "))")
    let v = f.view
    switch f.op {
    case .create: say(l, .result, v, f.id, ["1"])
    case .navigate, .html:
        nav += 1
        address[v] = f.op == .html ? "about:blank" : f.field(0)
        say(l, .navStart, v, UInt32(nav), [address[v]!, "0", "0", "1", "\(nav)"])
    case .answer where f.field(0) == "go":
        say(l, .state, v, 0, [address[v] ?? "", "Títle ✓", "1", "0", "1"])
        say(l, .commit, v, 0, [])
        say(l, .domLoaded, v, 0, [])
        say(l, .navDone, v, 0, ["1", "0", "200"])
    case .answer where f.field(0) == "stop": say(l, .navDone, v, 0, ["0", "14", "0"])
    case .script:
        switch f.field(0) {
        case "popup": say(l, .newWindow, v, 900, ["https://example.test/popup", "", "1"])
        case "die": say(l, .failed, v, 0, ["page"])
        case "close": say(l, .closeAsked, v, 0, [])
        case "never": break
        default: say(l, .result, v, f.id, [f.field(0) == "big" ? "\"" + String(repeating: "é", count: 3_000_000) + "\"" : WebScript.json(["got": f.field(0)])])
        }
    case .post:
        let json = f.field(0) == "text" ? WebScript.quote(f.field(1)) : f.field(1)
        say(l, .message, v, 0, [json, f.field(0) == "text" ? "1" : "0", f.field(0) == "text" ? f.field(1) : "", address[v] ?? ""])
    case .cookies:
        if f.field(0) == "set" { jar.append(Array(f.fields.dropFirst())) }
        if f.field(0) == "get" { say(l, .result, v, f.id, jar.flatMap { $0 }) }
    default: break
    }
}, onEnd: { _ in print("END") })
guard server.start() else { print("no port"); exit(1) }
print("PORT \(server.port)")
print("KEY \(server.key)")
while let line = readLine() { if line == "stop" { server.stop() } }
