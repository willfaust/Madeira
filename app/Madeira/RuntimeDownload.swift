// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright 2026 125hz
// Madeira Converter Exception: see LICENSE-EXCEPTION.md
//
// (runtime-download-resume) One downloader for every file on Settings > Runtimes. Each part of that page used
// URLSession's plain download: it gave up with "The request timed out." after 60 seconds without data, never tried
// again, and began at zero the next time. Here the bytes go to a .part file as they arrive, and
//   - a stalled or dropped connection is opened again and carries on where it stopped (HTTP Range with If-Range,
//     so a file that changed on the server starts over);
//   - it stops after four tries in a row that brought nothing new, and says what to do;
//   - the .part file is kept, so Try Again carries on too. It is in the temporary folder: iOS may clear it.
// The callers check the pinned size and SHA sum of the finished file exactly as before.
// Off: env.MADEIRA_RUNTIME_RESUME = 0 (madeira.cfg) goes back to one plain download.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking   // host checks
#endif

enum RuntimeDownload {
    struct Failure: LocalizedError {
        let text: String
        /// The last network error, when there was one.
        var cause: Error? = nil
        var errorDescription: String? { text }
    }

    static var enabled: Bool { MadeiraConfig.flag("MADEIRA_RUNTIME_RESUME") }

    /// Seconds without data before a try counts as stalled, one for each try in a row that brought nothing new.
    static var idleSeconds: [Double] = [30, 30, 60, 60]
    /// Seconds to wait before the next try.
    static var pauseSeconds: [Double] = [2, 4, 8]
    /// A server that never lets a file finish must not keep the phone busy for ever.
    static let mostTries = 60
    /// Less than this is not counted as "something new".
    static let newBytes: Int64 = 262_144

    static func partFile(_ url: URL) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("madeira-" + url.lastPathComponent + ".part")
    }

    /// Downloads `url` to `target` (replaced if it exists). `bytes` is the pinned size when there is one, `server` the
    /// name used in messages, `accept` checks the address that really answered, after redirects.
    static func fetch(_ url: URL, to target: URL, bytes: Int64? = nil, server: String, wifiOnly: Bool = false,
                      accept: @escaping (URL) -> Bool = { $0.scheme == "https" },
                      log: @escaping (String) -> Void = { _ in },
                      progress: @escaping (Int64) -> Void = { _ in },
                      fraction: @escaping (Double) -> Void = { _ in }) async throws {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        #if !canImport(FoundationNetworking)
        if wifiOnly {
            configuration.allowsExpensiveNetworkAccess = false     // not on cellular or a hotspot
            configuration.allowsConstrainedNetworkAccess = false   // not in Low Data Mode
        }
        #endif
        let fm = FileManager.default
        let part = partFile(url), tag = part.appendingPathExtension("tag")
        func size() -> Int64 { ((try? fm.attributesOfItem(atPath: part.path))?[.size] as? NSNumber)?.int64Value ?? 0 }
        func drop() { try? fm.removeItem(at: part); try? fm.removeItem(at: tag) }

        guard enabled else {
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            let (temp, response) = try await session.download(from: url)
            defer { try? fm.removeItem(at: temp) }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw Failure(text: "\(server)'s server answered \(status) for \(url.lastPathComponent).") }
            guard let from = response.url, accept(from) else { throw Failure(text: "\(url.lastPathComponent) was served from an unexpected address.") }
            try? fm.removeItem(at: target)
            try fm.moveItem(at: temp, to: target)
            return
        }

        if let bytes, size() > bytes { drop() }
        var best = size(), stalls = 0, tries = 0, resumable = false
        var complete = bytes != nil && best == bytes
        while !complete {
            // Only a part whose version on the server is known can be carried on.
            var offset = size()
            let known = (try? String(contentsOf: tag, encoding: .utf8)) ?? ""
            if offset > 0, known.isEmpty { drop(); offset = 0 }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                     timeoutInterval: idleSeconds[min(stalls, idleSeconds.count - 1)])
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if offset > 0 {
                request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
                request.setValue(known, forHTTPHeaderField: "If-Range")
                log("\(url.lastPathComponent): carrying on at \(offset) bytes")
            }
            tries += 1
            let attempt = Attempt(part: part, tag: tag, offset: offset, name: url.lastPathComponent, server: server, accept: accept, progress: progress, fraction: fraction)
            do {
                try await attempt.run(request, configuration)
                complete = true
            } catch let stop as Failure {
                throw stop
            } catch {
                resumable = attempt.resumable ?? resumable
                let have = size()
                if have >= best + newBytes { best = have; stalls = 0 } else { stalls += 1 }
                let code = (error as? URLError).map { " (\($0.code.rawValue))" } ?? ""
                log("\(url.lastPathComponent): try \(tries) stopped at \(have) bytes: \(error.localizedDescription)\(code)")
                guard stalls < idleSeconds.count, tries < mostTries else {
                    throw Failure(text: words(error, server: server, have: resumable ? have : 0, bytes: bytes), cause: error)
                }
                try await Task.sleep(nanoseconds: UInt64(pauseSeconds[min(max(stalls - 1, 0), pauseSeconds.count - 1)] * 1_000_000_000))
            }
        }
        try? fm.removeItem(at: target)
        try fm.moveItem(at: part, to: target)
        try? fm.removeItem(at: tag)
    }

    /// What the player reads when the tries are used up.
    static func words(_ error: Error, server: String, have: Int64, bytes: Int64?) -> String {
        let megabytes = have / 1_048_576
        let total = bytes.map { " of \(Int((Double($0) / 1_048_576).rounded()))" } ?? ""
        let kept = megabytes > 0 ? " The first \(megabytes)\(total) MB are kept, and Try Again carries on from there." : ""
        if let code = (error as? URLError)?.code, code == .notConnectedToInternet || code == .dataNotAllowed {
            return "This device is offline. Connect it to the internet, then tap Try Again." + kept
        }
        return "The connection to \(server)'s server keeps stopping. If a VPN is on, turn it off, or change between Wi-Fi and cellular, then tap Try Again." + kept
    }

    /// Worth another try: the server is busy, or the answer did not fit the part we have.
    private struct Again: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    /// One connection. The session calls its delegate on one serial queue, so nothing here needs a lock.
    private final class Attempt: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let part: URL, tag: URL, name: String, server: String
        private let accept: (URL) -> Bool, progress: (Int64) -> Void, fraction: (Double) -> Void
        private var received: Int64
        private var expected: Int64?          // the whole file, as the server gives it
        private var handle: FileHandle?
        private var fresh: String?            // the version of a file that begins at zero
        private var problem: Error?
        private var told = Date.distantPast
        private var heard = Date()            // when the last answer or bytes came
        private var done: CheckedContinuation<Void, Error>?
        /// Whether the server said the file can be carried on; nil when it did not answer.
        private(set) var resumable: Bool?

        init(part: URL, tag: URL, offset: Int64, name: String, server: String, accept: @escaping (URL) -> Bool, progress: @escaping (Int64) -> Void, fraction: @escaping (Double) -> Void) {
            self.part = part; self.tag = tag; received = offset; self.name = name
            self.server = server; self.accept = accept; self.progress = progress; self.fraction = fraction
        }

        func run(_ request: URLRequest, _ configuration: URLSessionConfiguration) async throws {
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            let task = session.dataTask(with: request), limit = request.timeoutInterval
            // The request's own time limit, watched here too: a server that answers and then sends nothing counts as stalled.
            let watch = Task {
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    session.delegateQueue.addOperation {
                        guard self.problem == nil, abs(Date().timeIntervalSince(self.heard)) > limit else { return }
                        self.problem = URLError(.timedOut)
                        task.cancel()
                    }
                }
            }
            defer { watch.cancel(); session.finishTasksAndInvalidate() }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                done = continuation
                task.resume()
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            heard = Date()
            do { try open(response); completionHandler(.allow) }
            catch { problem = error; completionHandler(.cancel) }
        }

        private func open(_ response: URLResponse) throws {
            guard let http = response as? HTTPURLResponse, let from = http.url else { throw Again(text: "no answer") }
            guard accept(from) else { throw Failure(text: "\(name) was served from an unexpected address.") }
            let fm = FileManager.default
            func clear() { try? fm.removeItem(at: part); try? fm.removeItem(at: tag) }
            switch http.statusCode {
            case 206:
                // "bytes 1000-1999/2000": it must begin where the part ends.
                let range = (http.value(forHTTPHeaderField: "Content-Range") ?? "").dropFirst("bytes ".count)
                guard received > 0, range.split(separator: "-").first.flatMap({ Int64($0) }) == received else {
                    clear(); throw Again(text: "asked for the rest from \(received), the server sent \(range)")
                }
                fresh = nil
                expected = range.split(separator: "/").last.flatMap { Int64($0) }
                resumable = true
            case 200:
                // The kept part is given up only when the new bytes really come (begin).
                expected = http.expectedContentLength > 0 ? http.expectedContentLength : nil
                // If-Range takes a strong ETag or a date.
                let etag = http.value(forHTTPHeaderField: "ETag") ?? ""
                let version = etag.hasPrefix("\"") ? etag : (http.value(forHTTPHeaderField: "Last-Modified") ?? "")
                fresh = version
                resumable = !version.isEmpty && (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased() == "bytes"
            case 416:
                clear(); throw Again(text: "the server refused the rest of the file")
            case 408, 429, 500...599:
                throw Again(text: "the server answered \(http.statusCode)")
            default:
                throw Failure(text: "\(server)'s server answered \(http.statusCode) for \(name).")
            }
        }

        /// The first bytes are here: open the part at its end, or begin a new one.
        private func begin() throws -> FileHandle {
            if let fresh {
                received = 0
                guard FileManager.default.createFile(atPath: part.path, contents: nil) else {
                    throw Failure(text: "\(name) could not be saved. Check the free space on this device.")
                }
                try Data(fresh.utf8).write(to: tag)
            }
            let opened = try FileHandle(forWritingTo: part)
            try opened.seekToEnd()
            handle = opened
            return opened
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard problem == nil else { return }
            do { try (handle ?? begin()).write(contentsOf: data) }
            catch {
                problem = error as? Failure ?? Failure(text: "\(name) could not be saved: \(error.localizedDescription)", cause: error)
                dataTask.cancel(); return
            }
            received += Int64(data.count)
            let now = Date()
            heard = now
            if abs(now.timeIntervalSince(told)) > 0.1 { told = now; report() }
        }

        private func report() {
            progress(received)
            if let expected, expected > 0 { fraction(min(Double(received) / Double(expected), 1)) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            try? handle?.close(); handle = nil
            let short = expected.map { received < $0 } ?? false
            let outcome = problem ?? error ?? (short ? Again(text: "the connection closed early") : nil)
            if let outcome { done?.resume(throwing: outcome) } else { report(); done?.resume() }
            done = nil
        }
    }
}
