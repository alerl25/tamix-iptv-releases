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
        if let webView = webView { keyboard = TamixKeyboard(webView: webView) }
        bridge?.registerPluginInstance(TamixPlayerPlugin())
        bridge?.registerPluginInstance(TamixDevicePlugin())
        bridge?.registerPluginInstance(TamixNetPlugin())
    }
}
