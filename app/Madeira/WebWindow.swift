// SPDX-License-Identifier: GPL-3.0-or-later
//
// [web-window] Shows the web pages of a program that uses Microsoft Edge WebView2 (Bambu Studio's home page and
// sign-in, launchers, installers) with iOS's own WebKit, over the program's window, at the place the program gave it.
//
// Microsoft's runtime cannot start in a session here: it reserves six 32 GB blocks of address space on 32 GB
// boundaries and there is room for two (measured 2026-12-23). Instead the program gets Madeira's own
// webview2loader.dll (build/webwindow), which talks to this file over 127.0.0.1 (WebWindowCore.swift).
//
// On only when env.MADEIRA_WEB_WINDOW = 1 (TestDefaults.moreGames sets it for Bambu Studio); 0 in a game's own config
// turns it off: then nothing listens, nothing is linked and the program finds its own loader, as before.
//
// PRIVACY: the player types passwords into these pages. iOS's WebKit gets them, not Madeira. Page addresses, messages,
// scripts and cookies pass between the page and the program, as with WebView2, and are never logged or stored by
// Madeira: a log line may hold only WebPaths.logName (a host name) and a number. Cookies stay in WebKit's own store on
// the device, one for each program, so a sign-in lasts.

import CryptoKit
import UIKit
import WebKit

/// Called by WineProcessBridge.m on the session's thread before the program starts. Fills the port and this session's
/// key. 0: not started.
@_cdecl("madeira_web_window_start")
func madeira_web_window_start(_ port: UnsafeMutablePointer<Int32>?, _ key: UnsafeMutablePointer<CChar>?, _ size: Int32) -> Int32 {
    guard let port, let key, let started = WebWindowHost.shared.start(), started.key.utf8.count < Int(size) else { return 0 }
    port.pointee = Int32(started.port)
    _ = started.key.withCString { strlcpy(key, $0, Int(size)) }
    return 1
}

/// The end of a session, or a session without the switch: no page stays, nothing listens.
@_cdecl("madeira_web_window_stop")
func madeira_web_window_stop() { WebWindowHost.shared.stop() }

final class WebWindowHost: @unchecked Sendable {
    static let shared = WebWindowHost()
    private let lock = NSLock()
    private var server: WebServer?
    @MainActor private var pages: [ObjectIdentifier: [UInt32: WebPage]] = [:]
    @MainActor private var timer: Timer?

    static func log(_ s: String) { LogStore.shared.log("[web-window] " + s) }

    func start() -> (port: UInt16, key: String)? {
        stop()
        let s = WebServer(onLink: { link in
            Self.log("\(link.program) uses WebView2: its pages are shown by iOS")
        }, onFrame: { [weak self] link, frame in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.take(frame, link) } }
        }, onEnd: { [weak self] link in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.drop(link) } }
        })
        guard s.start() else { Self.log("not on: no local port (errno \(errno))"); return nil }
        lock.lock(); server = s; lock.unlock()
        return (s.port, s.key)
    }
    func stop() {
        lock.lock(); let old = server; server = nil; lock.unlock()
        old?.stop()
        DispatchQueue.main.async { MainActor.assumeIsolated {
            for page in self.pages.values.flatMap(\.values) { page.link.end(); page.close() }
            self.pages.removeAll()
            self.tick()
        } }
    }

    @MainActor private func drop(_ link: WebLink) {
        pages.removeValue(forKey: ObjectIdentifier(link))?.values.forEach { $0.close() }
        tick()
    }
    @MainActor func page(_ link: WebLink, _ view: UInt32) -> WebPage? { pages[ObjectIdentifier(link)]?[view] }

    @MainActor private func take(_ f: WebFrame, _ link: WebLink) {
        if f.op == .create {
            let page = WebPage(link: link, view: f.view, dataFolder: f.field(0), inPrivate: f.on(1), arguments: f.field(2))
            pages[ObjectIdentifier(link), default: [:]][f.view] = page
            link.send(WebFrame(.result, view: f.view, id: f.id, ["1"]))
            tick()
            return
        }
        guard let page = page(link, f.view) else { return }
        if f.op == .close {
            pages[ObjectIdentifier(link)]?[f.view] = nil
            page.close()
            tick()
        } else {
            page.take(f)
        }
    }

    /// While there are pages: four times a second, put them where the guest's screen is now (rotation, the display
    /// mode, the in-game menu, a session that ended).
    @MainActor private func tick() {
        let any = pages.values.contains { !$0.isEmpty }
        if any, timer == nil {
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pages.values.forEach { $0.values.forEach { $0.layout() } } }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !any {
            timer?.invalidate()
            timer = nil
        }
    }
}

/// Lets touches through where a window of the program lies over the page.
final class WebPageBox: UIView {
    var holes: [CGRect] = [] {
        didSet {
            guard holes != oldValue else { return }
            cut()
        }
    }
    override func layoutSubviews() { super.layoutSubviews(); cut() }
    private func cut() {
        guard !holes.isEmpty else { layer.mask = nil; return }
        let path = UIBezierPath(rect: bounds)
        // (hunt-desktop-windows) env.MADEIRA_HUNT_DESKTOP_WINDOWS = 0: the windows' rectangles as they are
        for h in MadeiraConfig.flag("MADEIRA_HUNT_DESKTOP_WINDOWS") ? WebPlace.disjoint(holes) : holes { path.append(UIBezierPath(rect: h)) }
        let m = CAShapeLayer()
        m.fillRule = .evenOdd
        m.path = path.cgPath
        layer.mask = m
    }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) && !holes.contains { $0.contains(point) }
    }
}

@MainActor final class WebPage: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let link: WebLink
    let view: UInt32
    private let box = WebPageBox()
    private let web: WKWebView
    private let content: WKUserContentController
    private var popups: [WebPopup] = []
    private var place = WebPlace()
    private var watch: [NSKeyValueObservation] = []
    private var scripts: [(id: UInt32, js: String)] = []
    private var asked: [UInt32: (String) -> Void] = [:]   // questions to the program that wait for its answer
    private var nextAsk: UInt32 = 0
    private var navigation: UInt64 = 0
    private var provisional = false
    private var httpStatus = 0
    private var scriptOn = true
    private var dialogsOn = true
    private var closed = false
    private var big = false
    private let sizeButton = UIButton(type: .system)
    private let failure = UILabel()
    private lazy var programFolder: URL? = WebPaths.windowsFile("file:///" + link.folder).flatMap { file($0.path) }
    private static let dialogs = WebDialogs()

    init(link: WebLink, view: UInt32, dataFolder: String, inPrivate: Bool, arguments: String) {
        self.link = link
        self.view = view
        let c = WKWebViewConfiguration()
        content = WKUserContentController()
        c.userContentController = content
        c.websiteDataStore = inPrivate ? .nonPersistent() : Self.store(program: link.program, folder: dataFolder)
        c.defaultWebpagePreferences.preferredContentMode = .mobile   // the page's width is the program's; "desktop" is never under 980
        c.preferences.javaScriptCanOpenWindowsAutomatically = true
        c.allowsInlineMediaPlayback = true
        // Only when the program asked its browser for the same (a Chromium switch): a page read from the program's own
        // folder may read other files there.
        if arguments.contains("--allow-file-access-from-files") || arguments.contains("--disable-web-security"),
           c.preferences.responds(to: NSSelectorFromString("_setAllowFileAccessFromFileURLs:")) {
            c.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        }
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: c)
        super.init()
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = false
        web.allowsLinkPreview = false
        content.add(WebMessageRelay(self), name: WebScript.handler)
        writeScripts()
        box.clipsToBounds = true
        box.backgroundColor = .white
        box.isHidden = true
        box.addSubview(web)
        failure.numberOfLines = 0
        failure.textAlignment = .center
        failure.textColor = .darkGray
        failure.isHidden = true
        box.addSubview(failure)
        sizeButton.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        sizeButton.tintColor = .white
        sizeButton.layer.cornerRadius = 16
        sizeButton.addAction(UIAction { [weak self] _ in self?.big.toggle(); self?.layout() }, for: .touchUpInside)
        box.addSubview(sizeButton)
        watch = [
            web.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.state(fresh: false) } },
            web.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.state(fresh: false) } },
            web.observe(\.canGoBack) { [weak self] _, _ in MainActor.assumeIsolated { self?.state(fresh: false) } },
            web.observe(\.canGoForward) { [weak self] _, _ in MainActor.assumeIsolated { self?.state(fresh: false) } },
        ]
    }

    /// One WebKit store for each program and each data folder it names, so sign-ins last and no program sees
    /// another's cookies or the app's own sign-in pages.
    private static func store(program: String, folder: String) -> WKWebsiteDataStore {
        let d = Array(SHA256.hash(data: Data("madeira-web-window|\(program.lowercased())|\(folder.lowercased())".utf8)))
        let id = UUID(uuid: (d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7], d[8], d[9], d[10], d[11], d[12], d[13], d[14], d[15]))
        return WKWebsiteDataStore(forIdentifier: id)
    }

    func close() {
        guard !closed else { return }
        closed = true
        watch.removeAll()
        let left = asked
        asked.removeAll()
        left.values.forEach { $0("stop") }
        popups.forEach { $0.remove() }
        popups.removeAll()
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        content.removeAllUserScripts()
        content.removeScriptMessageHandler(forName: WebScript.handler)
        web.endEditing(true)
        box.removeFromSuperview()
    }

    // MARK: to the program

    private func send(_ op: WebFrame.Op, id: UInt32 = 0, _ fields: [String] = []) {
        guard !closed else { return }
        link.send(WebFrame(op, view: view, id: id, fields))
    }
    /// Asks the program. It has 10 seconds: WebKit needs an answer for every question, even when the program hangs.
    private func ask(_ op: WebFrame.Op, _ fields: [String], late: String, _ then: @escaping (String) -> Void) {
        nextAsk += 1
        let n = nextAsk
        asked[n] = then
        send(op, id: n, fields)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            MainActor.assumeIsolated { self?.asked.removeValue(forKey: n)?(late) }
        }
    }
    private func address(_ url: URL?) -> String {
        guard let url else { return "about:blank" }
        return url.isFileURL ? WebPaths.toWindows(url.absoluteString, drives: Self.drives) : url.absoluteString
    }
    private func state(fresh: Bool) {
        guard fresh || !provisional else { return }   // a page that is still being asked for is not the page yet
        send(.state, [address(web.url), web.title ?? "", web.canGoBack ? "1" : "0", web.canGoForward ? "1" : "0", fresh ? "1" : "0"])
    }

    // MARK: from the program

    func take(_ f: WebFrame) {
        switch f.op {
        case .bounds:
            if let p = WebPlace(f.fields) { place = p; layout() }
        case .navigate: go(f.field(0))
        case .html:
            failure.isHidden = true
            web.loadHTMLString(f.field(0), baseURL: nil)
        case .script:
            web.evaluateJavaScript(f.field(0)) { [weak self] value, _ in self?.send(.result, id: f.id, [WebScript.json(value)]) }
        case .addScript:
            scripts.append((f.id, f.field(0)))
            writeScripts()
        case .removeScript:
            scripts.removeAll { $0.id == f.id }
            writeScripts()
        case .post:
            let json = f.field(0) == "text" ? WebScript.quote(f.field(1)) : f.field(1)
            if let js = WebScript.give(json: json) { web.evaluateJavaScript(js) { _, _ in } }
        case .go:
            switch f.field(0) {
            case "reload": web.reload()
            case "back": web.goBack()
            case "forward": web.goForward()
            default: web.stopLoading()
            }
        case .setting: set(f.field(0), f.field(1))
        case .answer: asked.removeValue(forKey: f.id)?(f.field(0))
        case .cookies: cookies(f)
        case .focus: web.becomeFirstResponder()
        default: break
        }
    }
    private func set(_ name: String, _ value: String) {
        switch name {
        case "agent": web.customUserAgent = value.isEmpty ? nil : value
        case "script": scriptOn = value == "1"
        case "dialogs": dialogsOn = value == "1"
        case "scheme": web.overrideUserInterfaceStyle = value == "dark" ? .dark : value == "light" ? .light : .unspecified
        default: break
        }
    }
    private func writeScripts() {
        content.removeAllUserScripts()
        let start = [WebScript.bridge, WebScript.domLoaded] + scripts.map(\.js)
        for js in start { content.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true)) }
        content.addUserScript(WKUserScript(source: WebScript.viewport, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    // MARK: pages

    private static var drives: [(letter: String, root: URL)] {
        var out = [(letter: "C", root: LibraryModel.drive)]
        let links = LibraryModel.drive.deletingLastPathComponent().appendingPathComponent("dosdevices")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: links.path)) ?? [] where name.count == 2 && name.hasSuffix(":") {
            let letter = String(name.prefix(1)).uppercased()
            if letter != "C" && letter != "Z" { out.append((letter, links.appendingPathComponent(name).resolvingSymlinksInPath())) }
        }
        return out
    }
    private func file(_ path: String) -> URL? {
        guard let d = Self.drives.first(where: { path.hasPrefix($0.letter) }) else { return nil }
        return WebPaths.resolve(path, drive: d.root)
    }
    private func go(_ address: String) {
        failure.isHidden = true
        if let f = WebPaths.windowsFile(address) {
            guard let page = file(f.path), let url = URL(string: page.absoluteString + f.tail) else {
                WebWindowHost.log("a page of the program was not found on its drive")
                send(.navStart, [address, "0", "0", "1", "\(navigation + 1)"])
                navigation += 1
                send(.navDone, ["0", "0", "0"])
                return
            }
            web.loadFileURL(url, allowingReadAccessTo: WebPaths.readable(page: page, programFolder: programFolder))
            return
        }
        let url = URL(string: address) ?? address.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:))
        guard let url else { send(.navDone, ["0", "0", "0"]); return }
        web.load(URLRequest(url: url))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        preferences.allowsContentJavaScript = scriptOn
        if let popup = popups.first(where: { $0.web === webView }) {
            popup.whenDecided { decisionHandler($0 ? .allow : .cancel, preferences) }
            return
        }
        guard let target = action.targetFrame else { decisionHandler(.allow, preferences); return }   // a new window: createWebViewWith
        let main = target.isMainFrame
        let user = action.navigationType == .linkActivated || action.navigationType == .formSubmitted
        let redirect = main && provisional && action.navigationType == .other
        if main && !redirect { navigation += 1 }
        let shownHere = ["http", "https", "file", "about", "data", "blob"].contains(action.request.url?.scheme?.lowercased() ?? "about")
        ask(.navStart, [address(action.request.url), user ? "1" : "0", redirect ? "1" : "0", main ? "1" : "0", "\(navigation)"], late: "go") { [weak self] answer in
            // An address of another program ("bambustudio://"): the program was told, WebKit cannot open it.
            guard answer == "go", shownHere else {
                decisionHandler(.cancel, preferences)
                if main { self?.done(ok: false, status: WebError.status(NSURLErrorCancelled)) }
                return
            }
            if main { self?.httpStatus = 0 }
            decisionHandler(.allow, preferences)
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if webView === web, response.isForMainFrame { httpStatus = (response.response as? HTTPURLResponse)?.statusCode ?? 0 }
        decisionHandler(response.canShowMIMEType ? .allow : .cancel)   // no downloads: README.md, "Not done"
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === web else { return }
        provisional = true
        failure.isHidden = true
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard webView === web else { popups.first { $0.web === webView }?.showHost(); return }
        provisional = false
        state(fresh: true)
        send(.commit)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === web else { return }
        done(ok: httpStatus < 400, status: 0)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(webView, error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(webView, error) }

    private func fail(_ webView: WKWebView, _ error: Error) {
        guard webView === web else { return }
        provisional = false
        let e = error as NSError
        let cancelled = e.code == NSURLErrorCancelled || (e.domain == "WebKitErrorDomain" && e.code == 102)
        if !cancelled {
            failure.text = "This page could not be opened.\n(\(e.code))"
            failure.isHidden = false
            layout()
        }
        done(ok: false, status: WebError.status(cancelled ? NSURLErrorCancelled : e.code), code: e.code)
    }
    private func done(ok: Bool, status: Int, code: Int = 0) {
        WebWindowHost.log("\(link.program): \(WebPaths.logName(web.url?.absoluteString ?? "")) \(ok ? "opened" : "not opened (error \(code), status \(httpStatus))")")
        send(.navDone, [ok ? "1" : "0", "\(status)", "\(httpStatus)"])
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === web else { popups.first { $0.web === webView }?.remove(); popups.removeAll { $0.web === webView }; return }
        WebWindowHost.log("\(link.program): iOS ended the page's process (usually memory)")
        provisional = false
        send(.failed, ["page"])
    }

    // MARK: messages from the page

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === web, message.frameInfo.isMainFrame, let m = message.body as? [String: Any] else { return }
        if m["dom"] != nil { send(.domLoaded); return }
        if m["close"] != nil { send(.closeAsked); return }
        guard let json = m["json"] as? String else { return }
        let text = m["text"] as? String
        send(.message, [json, text == nil ? "0" : "1", text ?? "", address(web.url)])
    }

    // MARK: new windows

    /// "Sign in with Google" and the like open a second page that talks back to the first. The program is asked first;
    /// when it leaves the new window alone, the page opens over this one with a Close button.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let popup = WebPopup(configuration)
        popup.web.navigationDelegate = self
        popup.web.uiDelegate = self
        popup.web.customUserAgent = web.customUserAgent
        popup.onClose = { [weak self, weak popup] in self?.popups.removeAll { $0 === popup } }
        popups.append(popup)
        let user = action.navigationType == .linkActivated
        ask(.newWindow, [address(action.request.url), "", user ? "1" : "0"], late: "popup") { [weak self, weak popup] answer in
            guard let self, let popup else { return }
            if answer == "popup" {
                popup.show(in: self.box)
                self.layout()
                popup.decide(true)
                return
            }
            popup.decide(false)
            popup.remove()
            self.popups.removeAll { $0 === popup }
            if answer.hasPrefix("view:"), let other = UInt32(answer.dropFirst(5)), let url = action.request.url {
                WebWindowHost.shared.page(self.link, other)?.go(self.address(url))
            }
        }
        return popup.web
    }
    func webViewDidClose(_ webView: WKWebView) {
        guard webView !== web else { send(.closeAsked); return }
        popups.first { $0.web === webView }?.remove()
        popups.removeAll { $0.web === webView }
    }

    // MARK: alert(), confirm(), prompt()

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor () -> Void) {
        guard dialogsOn else { completionHandler(); return }
        Self.dialogs.show(message, from: box.window) { _, _ in completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard dialogsOn else { completionHandler(false); return }
        Self.dialogs.show(message, cancel: true, from: box.window) { ok, _ in completionHandler(ok) }
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (String?) -> Void) {
        guard dialogsOn else { completionHandler(nil); return }
        Self.dialogs.show(prompt, cancel: true, text: defaultText ?? "", from: box.window) { ok, text in completionHandler(ok ? text : nil) }
    }

    // MARK: cookies

    private func cookies(_ f: WebFrame) {
        let jar = web.configuration.websiteDataStore.httpCookieStore
        switch f.field(0) {
        case "get":
            let url = f.field(1).isEmpty ? nil : URL(string: f.field(1))
            jar.getAllCookies { [weak self] all in
                let mine = all.filter { c in url.map { WebCookies.goes(domain: c.domain, path: c.path, secure: c.isSecure, to: $0) } ?? true }
                self?.send(.result, id: f.id, mine.flatMap { c in
                    [c.name, c.value, c.domain, c.path, c.expiresDate.map { String($0.timeIntervalSince1970) } ?? "-1",
                     c.isHTTPOnly ? "1" : "0", c.isSecure ? "1" : "0", c.sameSitePolicy == .sameSiteStrict ? "2" : c.sameSitePolicy == .sameSiteLax ? "1" : "0"]
                })
            }
        case "set":
            var p: [HTTPCookiePropertyKey: Any] = [.name: f.field(1), .value: f.field(2), .domain: f.field(3), .path: f.field(4)]
            if let t = Double(f.field(5)), t >= 0 { p[.expires] = Date(timeIntervalSince1970: t) }
            if f.on(6) { p[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if f.on(7) { p[.secure] = "TRUE" }
            if f.field(8) != "0" { p[.sameSitePolicy] = f.field(8) == "2" ? HTTPCookieStringPolicy.sameSiteStrict : HTTPCookieStringPolicy.sameSiteLax }
            if let c = HTTPCookie(properties: p) { jar.setCookie(c) }
        case "delete", "delete-for", "clear":
            let what = f.field(0)
            jar.getAllCookies { all in
                for c in all {
                    let hit: Bool
                    switch what {
                    case "clear": hit = true
                    case "delete-for":
                        hit = c.name == f.field(1) && (URL(string: f.field(2)).map { WebCookies.goes(domain: c.domain, path: c.path, secure: c.isSecure, to: $0) } ?? true)
                    default:
                        hit = c.name == f.field(1) && (f.field(2).isEmpty || WebCookies.same(c.domain, f.field(2))) && (f.field(3).isEmpty || c.path == f.field(3))
                    }
                    if hit { jar.delete(c) }
                }
            }
        default: break
        }
    }

    // MARK: place

    /// The guest's screen, and where it is shown now, in the coordinates of `host`.
    private func screen() -> (host: UIView, guest: CGRect, area: CGRect)? {
        let game = MetalHostView.shared
        let phone = MetalBackedView.keyboardTarget?.window
        var w: Int32 = 0, h: Int32 = 0
        winios_screen_size(&w, &h)
        guard w > 0, h > 0 else { return nil }
        let all = CGRect(x: 0, y: 0, width: Int(w), height: Int(h))
        if ExternalDisplay.active {   // the game is on a TV, which has no touch: the page stays on the phone
            guard let phone else { return nil }
            return (phone, all, GameSurfaceLayout.rect(guest: all.size, bounds: phone.bounds.inset(by: phone.safeAreaInsets), mode: .fit))
        }
        guard let host = game.superview ?? phone else { return nil }
        if let d = getenv("MADEIRA_DESKTOP"), d.pointee == 49 {   // "1": the desktop compositor placed the windows
            var r: (Double, Double, Double, Double) = (0, 0, 0, 0)
            let p = place.rect
            guard winios_desktop_rect_to_window(Double(p.minX), Double(p.minY), Double(p.width), Double(p.height), &r.0, &r.1, &r.2, &r.3) != 0,
                  p.width > 0, p.height > 0 else { return nil }
            return (host, p, CGRect(x: r.0, y: r.1, width: r.2, height: r.3))
        }
        var x: Int32 = 0, y: Int32 = 0
        var guest = all
        if winios_game_client_rect(&x, &y, &w, &h) != 0 { guest = CGRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h)) }
        return (host, guest, game.frame)
    }

    func layout() {
        guard !closed else { return }
        let session = !LibraryModel.shared.enabled || LibraryModel.shared.current != nil
        guard place.shown, session, !LibraryModel.shared.menu, let s = screen() else {
            if !box.isHidden { web.endEditing(true); popups.forEach { $0.web.endEditing(true) }; box.isHidden = true }
            return
        }
        if box.superview !== s.host { s.host.addSubview(box) }
        if s.host.subviews.last !== box, !s.host.subviews.contains(where: { $0 is WebPageBox && $0 !== box }) { s.host.bringSubviewToFront(box) }
        box.isHidden = false
        let whole = WebPlace.points(place.rect, screen: s.guest, area: s.area)
        let seen = WebPlace.points(place.seen, screen: s.guest, area: s.area)
        let small = whole.width < place.rect.width * 0.75
        if !small { big = false }
        if big {
            // Made bigger by the player: the page in the app's own size, over everything, and laid out for that size.
            box.frame = s.host.bounds.inset(by: s.host.safeAreaInsets)
            box.holes = []
            put(web, size: box.bounds.size, in: box.bounds)
        } else {
            box.frame = seen
            box.holes = place.holes.map { WebPlace.points($0, screen: s.guest, area: s.area).offsetBy(dx: -seen.minX, dy: -seen.minY) }
            put(web, size: place.rect.size, in: whole.offsetBy(dx: -seen.minX, dy: -seen.minY))
        }
        if web.pageZoom != place.zoom { web.pageZoom = place.zoom }
        popups.forEach { $0.place(in: box.bounds) }
        failure.frame = box.bounds.insetBy(dx: 12, dy: 12)
        sizeButton.isHidden = !small || box.bounds.width < 80 || box.bounds.height < 60
        sizeButton.frame = CGRect(x: box.bounds.maxX - 38, y: box.bounds.maxY - 38, width: 32, height: 32)
        sizeButton.setImage(UIImage(systemName: big ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"), for: .normal)
        sizeButton.accessibilityLabel = big ? "Make the page smaller" : "Make the page bigger"
        box.bringSubviewToFront(sizeButton)
    }
    /// The page keeps the size the program gave it and is drawn smaller or larger, so it breaks its lines as on a computer.
    private func put(_ v: UIView, size: CGSize, in r: CGRect) {
        guard size.width >= 1, size.height >= 1, r.width > 0, r.height > 0 else { return }
        let b = CGRect(origin: .zero, size: size)
        if v.bounds.size != b.size { v.bounds = b }
        v.center = CGPoint(x: r.midX, y: r.midY)
        v.transform = CGAffineTransform(scaleX: r.width / size.width, y: r.height / size.height)
    }
}

/// WKUserContentController keeps its handler; without this step a page would never be freed.
private final class WebMessageRelay: NSObject, WKScriptMessageHandler {
    weak var page: WebPage?
    init(_ p: WebPage) { page = p }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) { page?.userContentController(c, didReceive: message) }
}

/// A page a page opened, over it, with a line that shows whose page it is and a Close button.
@MainActor final class WebPopup {
    let web: WKWebView
    var onClose: () -> Void = {}
    private let bar = UIView()
    private let host = UILabel()
    private let button = UIButton(type: .system)
    private var decision: Bool?
    private var waiting: [(Bool) -> Void] = []

    init(_ c: WKWebViewConfiguration) {
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 500), configuration: c)
        bar.backgroundColor = .secondarySystemBackground
        host.font = .preferredFont(forTextStyle: .footnote)
        host.textAlignment = .center
        button.setTitle("Close", for: .normal)
        button.addAction(UIAction { [weak self] _ in self?.remove(); self?.onClose() }, for: .touchUpInside)
        bar.addSubview(host)
        bar.addSubview(button)
    }
    /// Its first address is not asked for until the program has said whether it wants the window: an address with a
    /// one-time code must not be used up by a page nobody sees.
    func whenDecided(_ f: @escaping (Bool) -> Void) { if let decision { f(decision) } else { waiting.append(f) } }
    func decide(_ yes: Bool) {
        decision = yes
        let w = waiting
        waiting.removeAll()
        w.forEach { $0(yes) }
    }
    func show(in box: UIView) { box.addSubview(web); box.addSubview(bar) }
    func showHost() { host.text = WebPaths.logName(web.url?.absoluteString ?? "") }
    func place(in b: CGRect) {
        bar.frame = CGRect(x: 0, y: 0, width: b.width, height: 36)
        button.frame = CGRect(x: 4, y: 0, width: 64, height: 36)
        host.frame = CGRect(x: 72, y: 0, width: max(0, b.width - 144), height: 36)
        web.frame = CGRect(x: 0, y: 36, width: b.width, height: max(0, b.height - 36))
    }
    func remove() {
        if decision == nil { decide(false) }
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        web.endEditing(true)
        web.removeFromSuperview()
        bar.removeFromSuperview()
    }
}

/// alert() and friends, in a window of their own: the game's view lies over everything the app presents normally.
/// One at a time, and every one is answered, or the page's script would wait for good.
@MainActor final class WebDialogs {
    private var window: UIWindow?
    private var queue: [() -> Void] = []

    func show(_ message: String, cancel: Bool = false, text: String? = nil, from: UIWindow?, _ then: @escaping (Bool, String) -> Void) {
        guard let scene = from?.windowScene else { then(false, ""); return }
        guard window == nil else { queue.append { [weak self, weak from] in self?.show(message, cancel: cancel, text: text, from: from, then) }; return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.rootViewController = UIViewController()
        w.isHidden = false
        window = w
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        if let text { a.addTextField { $0.text = text } }
        let end = { [weak self, weak a] (ok: Bool) in
            let typed = a?.textFields?.first?.text ?? ""
            self?.window?.isHidden = true
            self?.window = nil
            then(ok, typed)
            if let self, !self.queue.isEmpty { self.queue.removeFirst()() }
        }
        if cancel { a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in end(false) }) }
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in end(true) })
        w.rootViewController?.present(a, animated: true)
    }
}
