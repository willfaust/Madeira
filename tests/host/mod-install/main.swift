// Stand-ins for UIKit around the app's own ModInstallWindow (check-mod-install.py puts it in front of this file).
import Foundation
@MainActor class UIViewController {
    var presentedViewController: UIViewController?
    weak var presentingViewController: UIViewController?
    var isModalInPresentation = false
    func present(_ c: UIViewController, animated: Bool) { Run.opens += 1; presentedViewController = c; c.presentingViewController = self }
    func dismiss(animated: Bool, completion: (() -> Void)? = nil) { gone(); completion?() }
    func gone() { presentingViewController?.presentedViewController = nil; presentingViewController = nil }
}
struct ModGame { let id: String }
struct ModInstallRequest { let source: URL }
@MainActor struct ModInstallSheet {
    let close: () -> Void, finished: ([String]) -> Void
    init(request: ModInstallRequest, game: ModGame, store: URL, close: (() -> Void)?, finished: @escaping ([String]) -> Void) {
        self.close = close!; self.finished = finished
    }
}
final class UIHostingController: UIViewController { let rootView: ModInstallSheet; init(rootView: ModInstallSheet) { self.rootView = rootView } }
@MainActor final class BepInExBusy { static let shared = BepInExBusy(); var installSheet: String? }
@MainActor enum ModFilePicker { static let page = UIViewController(); static var top: UIViewController? { page.presentedViewController ?? page } }
enum MadeiraConfig { static func flag(_ name: String) -> Bool { true } }
enum LogLevel { case error, info }
final class LogStore: @unchecked Sendable { static let shared = LogStore(); func log(_ s: String, level: LogLevel = .info) {} }

@main @MainActor struct Run {
    static var opens = 0, failed = false
    static func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { failed = true } }
    static var up: UIHostingController? { ModFilePicker.page.presentedViewController as? UIHostingController }
    static func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
    static func main() async {
        let busy = BepInExBusy.shared
        func show() { ModInstallWindow.show(ModInstallRequest(source: URL(fileURLWithPath: "/tmp/a.zip")), game: ModGame(id: "g"), store: URL(fileURLWithPath: "/tmp")) { _ in } }
        show(); await wait(100)
        let first = up
        check(first != nil && opens == 1 && first!.isModalInPresentation && busy.installSheet == "g", "one file, one sheet, not swiped away")
        show(); await wait(700)
        check(opens == 1 && up === first, "it stays, and is not opened twice")
        first?.gone(); await wait(700)
        check(opens == 2 && up === first, "taken down with no button: the same sheet comes back")
        first?.rootView.close(); await wait(700)
        check(up == nil && opens == 2 && busy.installSheet == nil, "its button closes it for good, and the page is told")
        opens = 0; show(); await wait(100)
        check(up != nil && up !== first, "the next file gets a new sheet")
        for _ in 0..<5 { up?.gone(); await wait(400) }
        check(opens == 4 && up == nil && busy.installSheet == nil, "it gives up after three more tries and lets the next one open")
        exit(failed ? 1 : 0)
    }
}
