import AVFoundation
import UIKit

/// Full-screen VLC player for Tamix on iPhone: plays what the iPhone's own
/// player cannot (MPEG-TS live channels, MKV films) and reports to the web app
/// like Android's TamixPlayerActivity.
///
/// Live: reconnects by itself, swiping up or down changes channel and there is
/// neither time bar nor pause. Films: a double tap jumps ten seconds, swiping
/// down leaves. See TamixStream (opening and reconnecting), TamixVlcEngine (the
/// only connection) and TamixPlayerGestures.
final class TamixPlayerViewController: UIViewController {
    typealias Emit = (String, [String: Any]) -> Void

    /// The web closes one channel and opens the next: the screen waits for it.
    private static let handover: TimeInterval = 0.6
    /// A zap the web never answers.
    private static let zapAnswer: TimeInterval = 8
    /// After a failure the web may be opening another signal.
    private static let sourceHandover: TimeInterval = 3

    let screen = TamixPlayerScreen()
    let stream = TamixStream()
    private(set) lazy var zap = TamixZapController(overlay: screen.overlay)
    private(set) lazy var trackOptions = TamixTrackOptions(stream: stream)
    private(set) var request: TamixPlayRequest
    private(set) var closed = false
    var seeker = TamixSeekAccumulator()
    var seekSettling: DispatchWorkItem?

    private let emitRaw: Emit
    private(set) var zapSent = false
    /// What the change on its way is: another channel or another signal of
    /// this one (both wait for the same answer from the web).
    private var signalSent = false
    /// The web was told this signal failed: its next play may replace it.
    private var signalFailed = false
    private(set) var webStopped = false
    private var handoverEnd: DispatchWorkItem?
    private var zapTimeout: DispatchWorkItem?
    private var ticker: Timer?
    private var lifecycle: TamixPlayerLifecycle?
    private var dismissed = false
    private var dismissWaiters: [() -> Void] = []
    /// Picture in Picture (TamixPlayerPip.swift); nil until it is first needed.
    var pip: TamixPipController?

    init(request: TamixPlayRequest, emit: @escaping Emit) {
        self.request = request
        emitRaw = emit
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .landscapeRight }

    override func loadView() { view = screen }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityViewIsModal = true
        stream.host = self
        zap.host = self
        lifecycle = TamixPlayerLifecycle(self)
        screen.adopt(TamixVlcEngine.shared.surface)
        wireControls()
        load(request)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        trackOptions.applyPicture(screen: view.bounds.size)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    override func accessibilityPerformEscape() -> Bool {
        close(reason: "user")
        return true
    }

    // MARK: - What the web asks

    func load(_ next: TamixPlayRequest) {
        cancelTimers()
        dropSeek()
        stream.release()
        request = next
        zapSent = false
        signalSent = false
        webStopped = false
        let switching = signalFailed
        signalFailed = false
        screen.setUp(live: next.isLive, title: next.title)
        // Every request brings its list again, also the one that replaces this
        // stream (the active signal has changed).
        screen.setSignals(
            available: TamixSignalRules.offers(live: next.isLive, next.signals), title: next.signalsTitle)
        zap.setData(next.live, title: next.title)
        lifecycle?.activateAudio()
        stream.prepare(next, inFront: UIApplication.shared.applicationState != .background)
        startTicker()
        if next.isLive {
            // Already on the way to another channel: this one never connects.
            if zap.choosing {
                screen.setBusy(true)
                return
            }
            screen.showBanner(keep: false)
        }
        stream.open()
        if switching && next.isLive {
            screen.message.showBrief(TamixPlayerText.switching)
        }
    }

    /// The web is done with that session: the connection goes now, the screen a
    /// moment later unless the web opens the next channel meanwhile.
    func stopSession(_ session: String?) {
        if let asked = session, let mine = request.session, asked != mine { return }
        guard !closed else { return }
        webStopped = true
        stopTicker()
        stream.stop()
        pipRefreshArm()
        guard !zapSent else { return }
        handoverEnd?.cancel()
        let wait = signalFailed || screen.message.showingFailure
            ? TamixPlayerViewController.sourceHandover
            : TamixPlayerViewController.handover
        handoverEnd = after(wait) { $0.close(reason: "stopped") }
    }

    /// The web has nothing to open for that zap, or no other signal for the one
    /// reported: no need to wait for it.
    func zapRejected(_ session: String?) {
        guard !closed, let session = session, session == request.session else { return }
        if !zapSent {
            if stream.carryOn() { signalFailed = false }
            return
        }
        zapTimeout?.cancel()
        zapUnanswered()
    }

    func updateLiveInfo(_ session: String?, now: TamixProgram?, next: TamixProgram?) {
        guard !closed, let session = session, session == request.session else { return }
        zap.setPrograms(now: now, next: next)
    }

    /// Runs `block` once this player is off screen (right away if it already is).
    func whenDismissed(_ block: @escaping () -> Void) {
        if dismissed { block() } else { dismissWaiters.append(block) }
    }

    // MARK: - Leaving

    /// The connection goes first; the web is back where it was before the
    /// screen has finished fading.
    func close(reason: String) {
        guard !closed else { return }
        closed = true
        cancelTimers()
        zap.cancel()
        dropSeek()
        lifecycle?.stop()
        pipTearDown()
        let position = stream.positionMs
        let duration = stream.durationMs
        let played = stream.playedMs
        let antifreeze = request.isLive ? stream.antifreezeSummary() : nil
        stream.release()
        screen.tearDown()
        var closing: [String: Any] = [
            "reason": reason,
            "positionMs": Double(position),
            "durationMs": Double(duration),
            "playedMs": played,
        ]
        // What the live antifreeze counted (no screen shows it): extra to the
        // contract, which the web may ignore.
        if let stats = antifreeze {
            closing["antifreeze"] = [
                "stalls": stats.stalls,
                "stalledMs": stats.stalledMs,
                "reloads": stats.reloads,
                "switches": stats.switches,
                "lostPictures": stats.lostPictures,
                "corruptedPackets": stats.corruptedPackets,
                "discontinuities": stats.discontinuities,
            ] as [String: Any]
        }
        emit("closed", closing)
        if presentingViewController != nil {
            dismiss(animated: true) { self.finishDismiss() }
        } else {
            finishDismiss()
        }
    }

    private func finishDismiss() {
        dismissed = true
        let waiters = dismissWaiters
        dismissWaiters = []
        waiters.forEach { $0() }
    }

    private func fail(_ failure: TamixStreamFailure, code: String, httpStatus: Int) {
        var data: [String: Any] = ["kind": failure.kind, "code": code]
        if httpStatus > 0 { data["httpStatus"] = httpStatus }
        emit("error", data)
        close(reason: "error")
    }

    /// Every event says whose it is: a late one must not reach the next channel.
    private func emit(_ event: String, _ data: [String: Any]) {
        var payload = data
        if let session = request.session { payload["sessionId"] = session }
        emitRaw(event, payload)
    }

    // MARK: - Timers

    private func after(
        _ seconds: TimeInterval, _ action: @escaping (TamixPlayerViewController) -> Void
    ) -> DispatchWorkItem {
        let work = DispatchWorkItem { [weak self] in
            if let self = self { action(self) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        return work
    }

    private func cancelTimers() {
        handoverEnd?.cancel()
        zapTimeout?.cancel()
        stopTicker()
    }

    private func dropSeek() {
        seekSettling?.cancel()
        _ = seeker.commit()
    }

    func startTicker() {
        stopTicker()
        guard !closed else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func tick() {
        let playing = stream.tick()
        guard !closed else { return }
        // VLC turns this off in every stop, also while it reconnects.
        UIApplication.shared.isIdleTimerDisabled = !stream.paused && !screen.message.showingFailure
        pipTick()
        if !request.isLive, !seeker.pending, !screen.film.slider.isTracking {
            screen.film.setTime(positionMs: stream.positionMs, durationMs: stream.durationMs)
        }
        emit("time", [
            "positionMs": Double(stream.positionMs),
            "durationMs": Double(stream.durationMs),
            "playing": playing,
        ])
    }

    // MARK: - Asked by the viewer

    func retryNow() {
        screen.message.clear()
        screen.hideControls()
        if webStopped {
            // The web let it go (another page, the parental lock).
            close(reason: "stopped")
            return
        }
        // First: a dropped choice must not open it a second time.
        stream.retryNow()
        zap.cancel()
    }

    func step(_ delta: Int) {
        guard request.isLive else { return }
        screen.options.close()
        zap.step(delta)
    }

    func openOptions() {
        guard stream.opened, !screen.message.showingFailure, !zapSent else { return }
        screen.hideControls()
        refreshOptions()
    }

    private func refreshOptions() {
        screen.options.show(trackOptions.sections(live: request.isLive, screen: view.bounds.size) { [weak self] in
            self?.refreshOptions()
        })
    }

    // MARK: - Signals

    /// The list of the channel's signals, in the options panel. Also from the
    /// failure screen: another signal is the way out of a dead one.
    @objc func signalsTapped() {
        guard !closed, !zapSent, TamixSignalRules.offers(live: request.isLive, request.signals) else { return }
        if screen.options.isOpen {
            screen.options.close()
            return
        }
        screen.hideControls()
        let rows: [TamixOptionsPanel.Option] = request.signals.map { signal in
            TamixOptionsPanel.Option(
                label: signal.label, chosen: signal.active, detail: TamixSignalRules.detail(signal)
            ) { [weak self] in
                self?.signalPicked(signal.id)
            }
        }
        screen.options.show([TamixOptionsPanel.Section(title: request.signalsTitle ?? "", options: rows)])
    }

    /// Another signal: asked to the web like a zap (the screen stays, the
    /// next `play` replaces this session, or `zapRejected` brings this one back).
    private func signalPicked(_ id: String) {
        screen.options.close()
        guard !closed, !zapSent else { return }
        guard let wanted = TamixSignalRules.pick(id, in: request.signals) else {
            // The one already chosen: a dead one is tried again.
            if screen.message.showingFailure || !stream.opened { retryNow() }
            return
        }
        askWeb("signal", ["id": wanted], signal: true)
        // After: a channel half chosen must not open anything meanwhile.
        zap.cancel()
    }

    /// A change only the web can make (another channel, another signal): this
    /// connection closes first (one connection), the screen waits for the
    /// `play` that replaces this session, `zapRejected` or 8 s.
    private func askWeb(_ event: String, _ data: [String: Any], signal: Bool) {
        stream.stop()
        signalFailed = false
        screen.message.clear()
        screen.setBusy(true)
        zapSent = true
        signalSent = signal
        pipRefreshArm()
        emit(event, data)
        handoverEnd?.cancel()
        zapTimeout?.cancel()
        zapTimeout = after(TamixPlayerViewController.zapAnswer) { $0.zapUnanswered() }
    }

    /// The app is in the background and Picture in Picture could not open:
    /// the connection closes as it does without it.
    func closeForBackground() {
        lifecycle?.closeInBackground()
    }

    // MARK: - Background and other apps' sound

    func toBack() {
        stopTicker()
        screen.hideControls()
        // First: whatever the dropped choice opens must wait for toFront.
        stream.toBack()
        zap.cancel()
    }

    func toFront() {
        guard !closed else { return }
        lifecycle?.activateAudio()
        if !webStopped { startTicker() }
        stream.toFront(mayOpen: !screen.message.showingFailure && !zapSent && !webStopped)
    }

    /// Another app took the sound, or the headphones came off.
    func soundLost() {
        guard !closed else { return }
        if request.isLive {
            guard stream.active, !zapSent else { return }
            stream.stop()
            screen.showFailure(TamixPlayerText.livePaused)
        } else {
            stream.pause()
        }
        pipRefreshArm()
    }

    private func zapUnanswered() {
        let wasSignal = signalSent
        zapSent = false
        signalSent = false
        if webStopped {
            close(reason: "stopped")
            return
        }
        stream.retryNow()
        // A signal that cannot be had: the one playing comes back, with no
        // words (the texts of signals are the web's, and none came for this).
        guard !wasSignal else { return }
        zap.revert()
        screen.message.showBrief(TamixPlayerText.zapFailed)
    }
}

// MARK: - TamixStreamHost

extension TamixPlayerViewController: TamixStreamHost {
    func streamPlaying(first: Bool) {
        pipPictureShown()
        screen.setBusy(false)
        if first {
            // What is on screen is not a failure any more.
            screen.message.clear()
            emit("started", [:])
        } else if !seeker.pending && !screen.film.slider.isTracking {
            screen.message.clearWorking()
        }
        screen.film.setPaused(false)
        // Several times a second: only until armed (the ticker keeps it right).
        if !(pip?.isArmed ?? false) { pipRefreshArm() }
    }

    func streamWaiting() {
        screen.setBusy(true)
        screen.film.setPaused(false)
        pipRefreshArm()
    }

    func streamPaused() {
        screen.setBusy(false)
        screen.film.setPaused(true)
        screen.showControls(canZap: false, stay: true)
        pipRefreshArm()
    }

    func streamEnded() {
        emit("ended", [:])
        close(reason: "ended")
    }

    func streamReconnecting(_ attempt: Int, of attempts: Int) {
        screen.setBusy(false)
        screen.message.showWorking(TamixPlayerText.reconnecting(attempt, attempts))
    }

    func streamGaveUp(_ failure: TamixStreamFailure, code: String, httpStatus: Int) {
        guard !zapSent, !closed else { return }
        guard request.isLive, failure != .unknown else {
            // The web still has other engines and sources for this.
            fail(failure, code: code, httpStatus: httpStatus)
            return
        }
        screen.showFailure(TamixPlayerText.reason(failure, httpStatus: httpStatus))
        pipRefreshArm()
        // After every wait, a refused account too: another list may play it.
        reportUnavailable(failure, httpStatus: httpStatus)
    }

    func streamSignalFailed(_ failure: TamixStreamFailure, httpStatus: Int) {
        guard !zapSent, !closed else { return }
        // The stream is held closed until the web answers (TamixStream).
        reportUnavailable(failure, httpStatus: httpStatus)
    }

    private func reportUnavailable(_ failure: TamixStreamFailure, httpStatus: Int) {
        signalFailed = true
        let offAir = failure == .offAir
        var data: [String: Any] = ["kind": failure == .channel || offAir ? "channel" : "network"]
        if httpStatus > 0 { data["httpStatus"] = httpStatus }
        // Extra to the contract (the web may ignore them): the signal never
        // showed a picture ('empty', also the provider's filler) or did and
        // dropped ('cut'); the channel is not broadcasting, whatever its format.
        data["reason"] = TamixSignalRules.failureReason(everPlayed: stream.hasPlayed && !offAir)
        if offAir { data["offAir"] = true }
        emit("unavailable", data)
    }
}

// MARK: - TamixZapHost

extension TamixPlayerViewController: TamixZapHost {
    func zapChosen(_ index: Int, channel: TamixChannel?) {
        guard !closed else { return }
        if zap.isPlaying(index) && !zapSent {
            if screen.message.showingFailure || !stream.opened { retryNow() }
            return
        }
        // One connection: this channel closes before the next one is asked for.
        var data: [String: Any] = ["number": index + 1]
        if let id = channel?.id { data["id"] = id }
        askWeb("zap", data, signal: false)
    }

    /// The channel of a skipped load was never opened: now it is the one.
    func zapDropped() {
        guard !closed, !zapSent, !webStopped, stream.isLoaded, !stream.active,
              !screen.message.showingFailure else { return }
        stream.open()
    }

    func zapShowBanner(keep: Bool) {
        screen.showBanner(keep: keep)
    }
}
