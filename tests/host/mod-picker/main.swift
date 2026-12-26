// Stand-ins for UIKit around the app's own ModFilePicker (check-mod-picker.py puts it in front of this file).
// The picker holds its delegate weakly, as UIKit does, and a run decides whether the file or the closing comes first.
import Foundation
@MainActor class UIViewController {
    var presentedViewController: UIViewController?
    weak var presentingViewController: UIViewController?
    var isBeingDismissed = false
    func present(_ c: UIViewController, animated: Bool) { presentedViewController = c; c.presentingViewController = self }
    func dismiss(animated: Bool, completion: (() -> Void)? = nil) { gone(); completion?() }
    func gone() { presentingViewController?.presentedViewController = nil; presentingViewController = nil }
}
@MainActor protocol Answers: AnyObject { func picked(_ url: URL?) }
final class UIDocumentPickerViewController: UIViewController { weak var delegate: Answers? }
enum ModDocumentPicker {
    @MainActor static func controller(folder: Bool) -> UIDocumentPickerViewController { UIDocumentPickerViewController() }
    @MainActor final class Coordinator: Answers {
        let done: (URL?) -> Void
        init(folder: Bool, done: @escaping (URL?) -> Void) { self.done = done }
        func picked(_ url: URL?) { done(url) }
    }
}
class UIScene {}
@MainActor final class UIWindow { var isKeyWindow = true; var rootViewController: UIViewController? = UIViewController() }
final class UIWindowScene: UIScene { @MainActor var windows: [UIWindow] = [UIWindow()] }
@MainActor final class UIApplication { static let shared = UIApplication(); let phoneScenes: [UIScene] = [UIWindowScene()] }
enum MadeiraConfig { static func flag(_ name: String) -> Bool { true } }
final class LogStore: @unchecked Sendable { static let shared = LogStore(); func log(_ s: String) {} }

@main @MainActor struct Run {
    static var failed = false
    static func check(_ ok: Bool, _ what: String) { print((ok ? "PASS: " : "FAIL: ") + what); if !ok { failed = true } }
    static let root = (UIApplication.shared.phoneScenes[0] as! UIWindowScene).windows[0].rootViewController!
    static var up: UIDocumentPickerViewController? { root.presentedViewController as? UIDocumentPickerViewController }
    static func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
    static func main() async {
        let file = URL(fileURLWithPath: "/tmp/mod.zip")
        var got: [URL?] = [], stillUp = false
        func show() { ModFilePicker.show(folder: false) { got.append($0); stillUp = up != nil } }
        show(); var p = up!
        p.delegate?.picked(file); await wait(80)
        check(got.isEmpty, "file first: waits while the picker is still closing")
        p.gone(); await wait(150)
        check(got == [file] && !stillUp, "file first: one answer, once the picker is gone")
        got = []; show(); p = up!
        p.gone(); await wait(300)
        check(p.delegate != nil, "picker closes first: the delegate is still there")
        p.delegate?.picked(file); await wait(100)
        check(got == [file], "picker closes first: the late file still arrives on the first try")
        got = []; show(); p = up!; show()
        check(up === p, "a second tap does not open a second picker")
        p.delegate?.picked(nil); p.gone(); await wait(150)
        check(got == [nil], "cancel: nothing chosen")
        got = []; show(); up!.gone(); show()
        check(up != nil, "a picker that closed without an answer does not block the next one")
        p = up!; p.delegate?.picked(file); p.delegate?.picked(file); await wait(2400)
        check(got == [file] && up == nil, "a picker iOS leaves open is closed, and answers once")
        exit(failed ? 1 : 0)
    }
}
