import UIKit

/// Picture in Picture of the player: a button that moves the picture to a
/// window over other apps. The stream keeps playing in the same connection:
/// the engine opens it again in its second player, whose pictures go to the
/// window (TamixPipController, TamixPipBridge).
extension TamixPlayerViewController {
    /// Nil where PiP is not possible (iOS says no, or libvlc gave no player).
    var pipController: TamixPipController? {
        if pip == nil && TamixPipController.isSupported {
            pip = TamixPipController(host: self)
        }
        return pip
    }

    /// The window is on screen: the app may go to the background.
    var pipActive: Bool { pip?.isActive ?? false }

    @objc func pipTapped() {
        guard !closed, let controller = pipController else { return }
        if stream.render == .pip {
            // Back to the normal picture, from the app.
            leavePip(controller)
            return
        }
        guard stream.isLoaded, stream.opened, !screen.message.showingFailure, !zapSent, !webStopped else { return }
        screen.hideControls()
        controller.begin()
        // The picture is shown by the window from now on.
        stream.setRender(.pip)
    }

    private func leavePip(_ controller: TamixPipController) {
        controller.end()
        stream.setRender(.normal)
    }

    /// The pictures of a stream in the PiP render are on screen.
    func pipPictureShown() {
        pip?.pictureShown()
    }

    /// Every second (the player's ticker).
    func pipTick() {
        guard stream.render == .pip else { return }
        pip?.sync(positionMs: stream.positionMs, playing: stream.isPlaying)
    }

    /// The app is about to lose the screen.
    func pipLeaving() {
        pip?.leaving(playing: stream.isPlaying)
    }

    /// The player closes: nothing of PiP stays.
    func pipTearDown() {
        pip?.teardown()
        pip = nil
        stream.render = .normal
    }
}

// MARK: - TamixPipHost

extension TamixPlayerViewController: TamixPipHost {
    var pipIsLive: Bool { request.isLive }
    var pipPositionMs: Int64 { stream.positionMs }
    var pipDurationMs: Int64 { stream.durationMs }
    var pipPlaying: Bool { stream.active && !stream.paused }

    func pipPlayback(_ action: TamixPipRules.Playback) {
        switch action {
        case .none:
            break
        case .resume:
            stream.resume()
        case .pause:
            stream.pause()
        case .stopLive:
            // A live channel has no pause: it stops, like when another app
            // takes the sound; the viewer opens it again from the app.
            soundLost()
        case .restartLive:
            retryNow()
        }
    }

    func pipSkip(deltaMs: Int64) {
        guard !request.isLive, stream.isLoaded else { return }
        stream.seek(TamixPipRules.skipTarget(
            positionMs: stream.positionMs, durationMs: stream.durationMs, deltaMs: deltaMs))
    }

    func pipRestored() {
        stream.setRender(.normal)
        pip?.end()
    }

    func pipClosed() {
        // The window is gone, maybe with the app in the background: the
        // connection must not outlive it.
        close(reason: "user")
    }

    func pipFailed() {
        pip?.end()
        stream.setRender(.normal)
        screen.message.showBrief(TamixPlayerText.pipFailed)
    }
}
