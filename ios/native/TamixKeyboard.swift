import ObjectiveC
import UIKit
import WebKit

/// The keyboard of a landscape iPhone leaves less than half of the screen.
/// The web view shrinks to the part above it, so the page lays out there
/// instead of being panned underneath, and the keyboard loses the bar with
/// the arrows and "Done": its return key does the same (native-keyboard.ts).
final class TamixKeyboard {
    private weak var webView: WKWebView?
    private var observers: [NSObjectProtocol] = []

    init(webView: WKWebView) {
        self.webView = webView
        let center = NotificationCenter.default
        // WebKit's own answer to the keyboard: insets and a pan on top of ours.
        for name in [
            UIResponder.keyboardWillShowNotification,
            UIResponder.keyboardWillHideNotification,
            UIResponder.keyboardWillChangeFrameNotification,
            UIResponder.keyboardDidChangeFrameNotification,
        ] {
            center.removeObserver(webView, name: name, object: nil)
        }
        observers = [
            UIResponder.keyboardWillShowNotification,
            UIResponder.keyboardWillHideNotification,
            UIResponder.keyboardWillChangeFrameNotification,
        ].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                self?.fit(note)
            }
        }
        TamixKeyboard.removeAccessoryBar(of: webView)
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private func fit(_ note: Notification) {
        guard let webView = webView, let window = webView.window else { return }
        var height = window.bounds.height
        if note.name != UIResponder.keyboardWillHideNotification,
           let screen = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
            let keyboard = window.convert(screen, from: nil)
            // A floating or a hardware keyboard's strip leaves the page alone.
            let covers = keyboard.maxY >= height - 1 && keyboard.width >= window.bounds.width - 1
            if covers { height = max(keyboard.minY, 0) }
        }
        let frame = CGRect(x: 0, y: 0, width: window.bounds.width, height: height)
        guard webView.frame != frame else { return }
        webView.frame = frame
        if webView.scrollView.zoomScale != 1 { webView.scrollView.zoomScale = 1 }
        webView.scrollView.setContentOffset(.zero, animated: false)
    }

    private static func removeAccessoryBar(of webView: WKWebView) {
        guard let content = webView.scrollView.subviews.first(where: {
            String(describing: type(of: $0)).hasPrefix("WKContent")
        }), let original = object_getClass(content) else { return }
        let name = "TamixContentWithoutAccessoryBar"
        let replacement: AnyClass
        if let existing = NSClassFromString(name) {
            replacement = existing
        } else {
            guard let created = objc_allocateClassPair(original, name, 0) else { return }
            let none: @convention(block) (AnyObject) -> UIView? = { _ in nil }
            class_addMethod(
                created,
                #selector(getter: UIResponder.inputAccessoryView),
                imp_implementationWithBlock(none),
                "@@:"
            )
            objc_registerClassPair(created)
            replacement = created
        }
        object_setClass(content, replacement)
    }
}
