import Capacitor
import Foundation
import UIKit

/// Tamix IPTV on iPhone: the `TamixPlayer` Capacitor plugin, the same contract
/// as the Android one (libs/ui/playback/.../native-player.types.ts):
///
/// play({ url, title, headers, userAgent, startMs, isLive, sessionId, replaces,
///        logo, channels, schedule, signals, signalsTitle })
/// stop({ sessionId })
/// updateLiveInfo({ sessionId, now, next })
/// zapRejected({ sessionId })
///
/// Events, each with its sessionId: started, time, ended, error, closed, zap,
/// signal ({ id }: another signal picked, answered like a zap), unavailable
/// (with an extra `reason`: 'empty' or 'cut'). They never carry stream
/// addresses nor error messages.
@objc(TamixPlayerPlugin)
public class TamixPlayerPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "TamixPlayerPlugin"
    public let jsName = "TamixPlayer"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "play", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stop", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "updateLiveInfo", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "zapRejected", returnType: CAPPluginReturnPromise),
    ]

    /// How long the web may still answer a zap of a player the viewer left.
    private static let leftLife: TimeInterval = 10

    private weak var current: TamixPlayerViewController?
    /// Session the viewer left with Back, and when.
    private var left: (session: String, at: Date)?
    /// Session the web stopped before its screen opened.
    private var cancelled: String?
    /// Guide that came before its screen opened.
    private var early: (session: String, now: TamixProgram?, next: TamixProgram?)?

    @objc func play(_ call: CAPPluginCall) {
        guard let request = TamixPlayRequest(call: call) else {
            call.reject("Missing stream address")
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                call.reject("No view to present the player")
                return
            }
            if let replaced = request.replaces, let left = self.left, left.session == replaced,
               Date().timeIntervalSince(left.at) < TamixPlayerPlugin.leftLife {
                // Back was pressed while the web looked for this channel.
                self.left = nil
                call.resolve()
                self.refuse(request)
                return
            }
            // The open player takes the next stream itself, without a blink.
            if let player = self.current, !player.closed {
                player.load(request)
                call.resolve()
                return
            }
            // Never present over a player that is still closing: wait until the
            // old one is off screen.
            if let old = self.current {
                old.whenDismissed { [weak self] in self?.present(request, call) }
            } else {
                self.present(request, call)
            }
        }
    }

    private func refuse(_ request: TamixPlayRequest) {
        var data: [String: Any] = ["reason": "user", "positionMs": 0.0, "durationMs": -1.0, "playedMs": 0.0]
        if let session = request.session { data["sessionId"] = session }
        notifyListeners("closed", data: data)
    }

    private func present(_ asked: TamixPlayRequest, _ call: CAPPluginCall) {
        if let session = asked.session, session == cancelled {
            call.resolve()
            return
        }
        var request = asked
        if let early = early, early.session == request.session {
            request.live.now = early.now
            request.live.next = early.next
        }
        guard let root = bridge?.viewController else {
            call.reject("No view to present the player")
            return
        }
        var host = root
        while let above = host.presentedViewController, !above.isBeingDismissed {
            host = above
        }
        root.view.endEditing(true)
        let player = TamixPlayerViewController(request: request) { [weak self] event, data in
            if event == "closed", data["reason"] as? String == "user",
               let session = data["sessionId"] as? String {
                self?.left = (session, Date())
            }
            self?.notifyListeners(event, data: data)
        }
        // Over, not instead: iOS suspends a web view taken off the screen, and
        // the web must answer zaps and record the history meanwhile.
        player.modalPresentationStyle = .overFullScreen
        player.modalPresentationCapturesStatusBarAppearance = true
        player.modalTransitionStyle = .crossDissolve
        current = player
        host.present(player, animated: true) { call.resolve() }
    }

    @objc func stop(_ call: CAPPluginCall) {
        let session = call.getString("sessionId")
        DispatchQueue.main.async { [weak self] in
            if let session = session, self?.current?.request.session != session {
                self?.cancelled = session
            }
            self?.current?.stopSession(session)
            call.resolve()
        }
    }

    /// What is on now and next, when the guide arrives after the channel.
    @objc func updateLiveInfo(_ call: CAPPluginCall) {
        let session = call.getString("sessionId")
        let now = TamixProgram(call.getObject("now"))
        let next = TamixProgram(call.getObject("next"))
        DispatchQueue.main.async { [weak self] in
            if let session = session { self?.early = (session, now, next) }
            self?.current?.updateLiveInfo(session, now: now, next: next)
            call.resolve()
        }
    }

    /// The channel of that session's zap cannot be played: locked, gone or failed.
    @objc func zapRejected(_ call: CAPPluginCall) {
        let session = call.getString("sessionId")
        DispatchQueue.main.async { [weak self] in
            self?.current?.zapRejected(session)
            call.resolve()
        }
    }
}
