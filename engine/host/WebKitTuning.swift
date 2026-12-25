import Foundation

/// Settings of WebKit's JavaScript engine that help a game: its optimizing
/// compiler starts sooner, and memory of replaced code is given back at once.
/// WebKit reads them from a file when a default of the app says so. That isn't
/// a documented interface: a build with MADEIRA_SIDELOAD=0 leaves it out
/// (docs/WEB_ENGINE.md).
enum WebKitTuning {
    static func apply() {
        #if SIDELOAD
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("WebKit/JavaScriptCoreDebug/JSC.config")
        var options = ["thresholdForBBQOptimizeAfterWarmUp": "4000", "thresholdForOMGOptimizeAfterWarmUp": "200", "sweepSynchronously": "1",
                       // (each worker collects after 4 MB of new objects. The guest's 4 GB count as part of its
                       // heap, so by itself it would let gigabytes pile up; collected once a second (session.js),
                       // what it had given back still filled the phone: 1.1 GB, now 0.5, a minute into a big game)
                       "gcMaxHeapSize": "4194304"]
        // (madeira.cfg `engine-webkit = name=value name=value`: others, to try something without a build)
        for o in (MadeiraConfig.get("engine-webkit") ?? "").split(separator: " ") {
            let p = o.split(separator: "=", maxSplits: 1).map(String.init)
            if p.count == 2 { options[p[0]] = p[1] }
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? ("jscOptions {\n    " + options.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" }.joined(separator: "\n    ") + "\n}\n").write(to: file, atomically: true, encoding: .utf8)
        UserDefaults.standard.set(true, forKey: "WebKitJavaScriptCoreUseConfigFile")
        #endif
    }
}
