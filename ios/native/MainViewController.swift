import Capacitor
import UIKit
import WebKit

/// The app's Capacitor screen with Tamix's own native plugins registered
/// (Main.storyboard points here instead of CAPBridgeViewController). The app
/// is always landscape and full screen, like the other Tamix apps.
class MainViewController: CAPBridgeViewController {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }
    override var prefersStatusBarHidden: Bool { true }

    /// An http provider stays http: WebKit must not rewrite known hosts to https.
    override func webViewConfiguration(for instanceConfiguration: InstanceConfiguration) -> WKWebViewConfiguration {
        let configuration = super.webViewConfiguration(for: instanceConfiguration)
        configuration.upgradeKnownHostsToHTTPS = false
        return configuration
    }

    private var keyboard: TamixKeyboard?

    override open func capacitorDidLoad() {
        if let webView = webView {
            keyboard = TamixKeyboard(webView: webView)
            addSwipeBack(to: webView)
        }
        bridge?.registerPluginInstance(TamixPlayerPlugin())
        bridge?.registerPluginInstance(TamixDevicePlugin())
        bridge?.registerPluginInstance(TamixNetPlugin())
    }

    /// An iPhone has no Back button. A swipe from the left edge goes through
    /// the web app's own Back (dialog, menu, drawer, player, then the previous
    /// screen: tamix-tv-navigation.ts), not WebKit's history gesture, which
    /// would leave the page from under an open layer.
    private func addSwipeBack(to webView: WKWebView) {
        let swipe = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(swipedBack(_:)))
        swipe.edges = .left
        webView.addGestureRecognizer(swipe)
        // The page does not scroll under a swipe that starts at the edge.
        webView.scrollView.panGestureRecognizer.require(toFail: swipe)
    }

    @objc private func swipedBack(_ swipe: UIScreenEdgePanGestureRecognizer) {
        // Only a finished, deliberate swipe: a brush of the edge does nothing.
        guard swipe.state == .ended, swipe.translation(in: swipe.view).x > 60 else { return }
        webView?.evaluateJavaScript("window.dispatchEvent(new Event('tamix-swipe-back'))", completionHandler: nil)
    }
}
