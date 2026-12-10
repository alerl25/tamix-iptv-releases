import AVFoundation
import UIKit

/// Taps, swipes and buttons of the player.
extension TamixPlayerViewController: UIGestureRecognizerDelegate {
    private static let seekSettle: TimeInterval = 0.7

    func wireControls() {
        screen.closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        screen.optionsButton.addTarget(self, action: #selector(optionsTapped), for: .touchUpInside)
        screen.pictureButton.addTarget(self, action: #selector(pictureTapped), for: .touchUpInside)
        screen.pipButton.addTarget(self, action: #selector(pipTapped), for: .touchUpInside)
        screen.signalButton.addTarget(self, action: #selector(signalsTapped), for: .touchUpInside)
        screen.overlay.optionsButton.addTarget(self, action: #selector(optionsTapped), for: .touchUpInside)
        screen.overlay.previousButton.addTarget(self, action: #selector(previousTapped), for: .touchUpInside)
        screen.overlay.nextButton.addTarget(self, action: #selector(nextTapped), for: .touchUpInside)
        screen.film.playButton.addTarget(self, action: #selector(playTapped), for: .touchUpInside)
        screen.film.backButton.addTarget(self, action: #selector(backTapped), for: .touchUpInside)
        screen.film.forwardButton.addTarget(self, action: #selector(forwardTapped), for: .touchUpInside)
        let slider = screen.film.slider
        slider.addTarget(self, action: #selector(sliderMoved), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderEnded), for: [.touchUpInside, .touchUpOutside])
        slider.addTarget(self, action: #selector(sliderCancelled), for: .touchCancel)

        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        double.delegate = self
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        single.require(toFail: double)
        single.delegate = self
        screen.addGestureRecognizer(double)
        screen.addGestureRecognizer(single)
        for direction in [UISwipeGestureRecognizer.Direction.up, .down] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = direction
            swipe.delegate = self
            screen.addGestureRecognizer(swipe)
        }
        // Two fingers: the taps and swipes above all want one, so they never
        // compete with it (and nothing waits for it to fail).
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.delegate = self
        screen.addGestureRecognizer(pinch)
    }

    /// Buttons, the time bar and the options keep their own touches.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var touched = touch.view
        while let view = touched, view !== screen {
            if view is UIControl || view === screen.options { return false }
            touched = view.superview
        }
        // Live has no double tap: the single one need not wait for it.
        if let tap = gestureRecognizer as? UITapGestureRecognizer, tap.numberOfTapsRequired == 2 {
            return !request.isLive
        }
        // Live has no swipe either: a channel changes only with its own
        // «previous» and «next» buttons, never by brushing the screen.
        if gestureRecognizer is UISwipeGestureRecognizer {
            return !request.isLive
        }
        return true
    }

    /// A recogniser that is not the player's never takes its touches away.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        other.delegate !== self
    }

    // MARK: - Gestures

    @objc private func tapped(_ sender: UITapGestureRecognizer) {
        if screen.options.isOpen {
            screen.options.close()
        } else if screen.message.showingFailure {
            retryNow()
        } else if seeker.pending {
            // Still jumping: every other tap on that side counts too.
            jump(side(of: sender))
        } else if screen.controlsVisible {
            screen.hideControls()
        } else {
            screen.showControls(canZap: zap.canZap, stay: stream.paused)
        }
    }

    @objc private func doubleTapped(_ sender: UITapGestureRecognizer) {
        guard !screen.options.isOpen, !screen.message.showingFailure else { return }
        jump(side(of: sender))
    }

    @objc private func swiped(_ sender: UISwipeGestureRecognizer) {
        // Live never changes channel by swiping (the recogniser does not even
        // receive the touch); only a film closes with a swipe down.
        guard !screen.options.isOpen, !request.isLive else { return }
        if sender.direction == .down {
            close(reason: "user")
        }
    }

    /// Like Android: opening fills the screen, closing shows the whole picture.
    @objc private func pinched(_ sender: UIPinchGestureRecognizer) {
        guard sender.state == .ended, !screen.options.isOpen, !screen.message.showingFailure else { return }
        if sender.scale > 1.15, !trackOptions.filled {
            setFill(true)
        } else if sender.scale < 0.87, trackOptions.filled {
            setFill(false)
        }
    }

    /// The same setting as «Imagen» in the options, remembered too.
    private func setFill(_ fill: Bool) {
        trackOptions.choose(fill ? .zoom : .fit, screen: view.bounds.size)
        screen.showFeedback(fill ? TamixPlayerText.fillScreen : TamixPlayerText.wholePicture)
    }

    private func side(of sender: UIGestureRecognizer) -> Int {
        sender.location(in: screen).x < screen.bounds.midX ? -1 : 1
    }

    // MARK: - Buttons

    @objc private func closeTapped() { close(reason: "user") }

    @objc private func optionsTapped() { openOptions() }

    @objc private func pictureTapped() {
        setFill(!trackOptions.filled)
        // The tap counts as use: the controls stay up their usual time from it.
        screen.scheduleHide(stay: !request.isLive && stream.paused)
    }

    @objc private func previousTapped() { step(-1) }

    @objc private func nextTapped() { step(1) }

    @objc private func playTapped() {
        stream.togglePause()
        screen.film.setPaused(stream.paused)
        if !stream.paused { screen.showControls(canZap: false) }
    }

    @objc private func backTapped() {
        jump(-1)
        screen.showControls(canZap: false, stay: stream.paused)
    }

    @objc private func forwardTapped() {
        jump(1)
        screen.showControls(canZap: false, stay: stream.paused)
    }

    // MARK: - Jumps

    private func jump(_ direction: Int) {
        guard !request.isLive, stream.isLoaded else { return }
        let duration = stream.durationMs
        let target = seeker.press(direction, positionMs: stream.positionMs, durationMs: duration)
        showTarget(target)
        seekSettling?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settleSeek() }
        seekSettling = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + TamixPlayerViewController.seekSettle, execute: work
        )
    }

    private func settleSeek() {
        let target = seeker.commit()
        screen.message.clear()
        if let target = target { stream.seek(target) }
    }

    private func showTarget(_ target: Int64) {
        let duration = stream.durationMs
        let text = TamixPlayerText.clock(target)
        screen.message.showWorking(duration > 0 ? "\(text) / \(TamixPlayerText.clock(duration))" : text)
        screen.film.setTime(positionMs: target, durationMs: duration)
    }

    private func sliderTarget() -> Int64 {
        Int64(Double(screen.film.slider.value) * Double(max(0, stream.durationMs)))
    }

    @objc private func sliderMoved() {
        guard stream.durationMs > 0 else { return }
        showTarget(sliderTarget())
    }

    @objc private func sliderEnded() {
        screen.message.clear()
        if stream.durationMs > 0 { stream.seek(min(sliderTarget(), stream.durationMs - 2000)) }
        screen.showControls(canZap: false, stay: stream.paused)
    }

    @objc private func sliderCancelled() {
        screen.message.clear()
        screen.showControls(canZap: false, stay: stream.paused)
    }
}

/// What happens around the player: background, calls, headphones, other apps.
final class TamixPlayerLifecycle {
    private weak var player: TamixPlayerViewController?
    private var tokens: [NSObjectProtocol] = []
    private var inBackground = false
    private var resumeAfterInterruption = false
    private var closingTask = UIBackgroundTaskIdentifier.invalid
    private var closingRound = 0

    init(_ player: TamixPlayerViewController) {
        self.player = player
        observe(UIApplication.willResignActiveNotification) { me, _ in me.player?.pipLeaving() }
        observe(UIApplication.didEnterBackgroundNotification) { me, _ in me.enteredBackground() }
        observe(UIApplication.willEnterForegroundNotification) { me, _ in me.enteringForeground() }
        observe(AVAudioSession.interruptionNotification) { me, note in me.interrupted(note) }
        observe(AVAudioSession.routeChangeNotification) { me, note in me.routeChanged(note) }
    }

    private func observe(
        _ name: Notification.Name, _ action: @escaping (TamixPlayerLifecycle, Notification) -> Void
    ) {
        tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            if let self = self { action(self, note) }
        })
    }

    /// Plays with the silent switch on and tells other apps' audio to step
    /// aside. A failure here must never stop the video, so errors are ignored.
    func activateAudio() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }

    func stop() {
        for token in tokens { NotificationCenter.default.removeObserver(token) }
        tokens = []
        // VLC is still closing its sound: wait, and only if nothing else plays.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard TamixVlcEngine.shared.owner == nil else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func enteredBackground() {
        inBackground = true
        if let player = player, !TamixPipRules.closesInBackground(
            pipActive: player.pipActive, pipStarting: player.pipStarting) {
            // The window of Picture in Picture keeps showing the stream. While
            // it is still opening (the gesture: the players are changing hands
            // and nothing sounds) the app is kept awake until iOS answers; if
            // it says no, pipFailed closes the connection.
            if !player.pipActive { holdWhileOpening() }
            return
        }
        closeInBackground()
    }

    /// Nobody watches: the connection closes. iOS freezes the app at once, so
    /// VLC is given the time to close it.
    func closeInBackground() {
        keepAwake(for: 3)
        player?.toBack()
    }

    /// Longer than the controller's 10 s limit for a window to open.
    private func holdWhileOpening() {
        keepAwake(for: 12)
    }

    /// One background task at a time; a later one is not cut by the end of
    /// an earlier one's wait.
    private func keepAwake(for seconds: TimeInterval) {
        endClosingTask()
        closingRound += 1
        let round = closingRound
        closingTask = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endClosingTask() }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self = self, self.closingRound == round else { return }
            self.endClosingTask()
        }
    }

    private func endClosingTask() {
        guard closingTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(closingTask)
        closingTask = .invalid
    }

    private func enteringForeground() {
        inBackground = false
        guard let player = player else { return }
        player.toFront()
        // A call stopped the channel before iOS hid the app: live again.
        if resumeAfterInterruption {
            resumeAfterInterruption = false
            if player.request.isLive && player.screen.message.showingFailure { player.retryNow() }
        }
    }

    private func interrupted(_ note: Notification) {
        guard let player = player, !inBackground || player.pipActive,
              let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if type == .began {
            resumeAfterInterruption = player.stream.active && !player.stream.paused
            player.soundLost()
            return
        }
        let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
        guard resumeAfterInterruption,
              AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) else { return }
        resumeAfterInterruption = false
        activateAudio()
        if player.request.isLive {
            player.retryNow()
        } else {
            player.stream.resume()
        }
    }

    private func routeChanged(_ note: Notification) {
        guard !inBackground || player?.pipActive == true,
              let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        player?.soundLost()
    }
}
