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
    /// iOS is opening the window and has not said yet whether it did.
    var pipStarting: Bool { pip?.isStarting ?? false }

    /// Whether a swipe home may open the window by itself now (the normal
    /// render playing, nothing on its way to replace it). Checked every second
    /// and whenever the stream stops or a change is asked.
    func pipRefreshArm() {
        guard stream.render == .normal else { return }
        let wanted = TamixPipRules.shouldArm(
            supported: TamixPipController.isSupported,
            render: stream.render,
            playing: stream.isPlaying,
            blocked: closed || zapSent || webStopped || screen.message.showingFailure)
        guard wanted, let controller = pipController else {
            pip?.disarm()
            return
        }
        controller.arm(live: request.isLive, ratio: TamixVlcEngine.shared.lastVideoRatio)
        controller.sync(positionMs: stream.positionMs, playing: stream.isPlaying)
    }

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
        guard stream.render == .pip else {
            pipRefreshArm()
            return
        }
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
        if UIApplication.shared.applicationState == .background {
            // As if there had never been a window: nobody watches, so the
            // connection closes now (first: with it closed, the render change
            // below only waits for the next opening, it opens nothing).
            closeForBackground()
            stream.setRender(.normal)
            return
        }
        stream.setRender(.normal)
        screen.message.showBrief(TamixPlayerText.pipFailed)
    }

    /// The gesture: iOS opens the window by itself and the controller already
    /// hands the layer to the PiP render. The stream moves to it (the normal
    /// player closes first: one connection).
    func pipAutoStarting() {
        guard !closed else { return }
        screen.hideControls()
        screen.options.close()
        stream.setRender(.pip)
    }
}
