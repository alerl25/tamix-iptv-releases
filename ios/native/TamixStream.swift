import Foundation
import Network

protocol TamixStreamHost: AnyObject {
    /// Picture on screen. `first`: for the first time in this session.
    func streamPlaying(first: Bool)
    /// Opening or buffering again.
    func streamWaiting()
    func streamPaused()
    /// A film finished. Live channels never do.
    func streamEnded()
    func streamReconnecting(_ attempt: Int, of attempts: Int)
    /// The live signal just failed; the web may have another one.
    func streamSignalFailed(_ failure: TamixStreamFailure, httpStatus: Int)
    /// Nothing left to try.
    func streamGaveUp(_ failure: TamixStreamFailure, code: String, httpStatus: Int)
}

/// One stream in the engine: opens it, opens it again when it drops, remembers
/// where a film was and closes the connection whenever nobody needs it.
final class TamixStream: TamixVlcEngineOwner {
    private static let stablePlayback: TimeInterval = 10
    // Time without the picture moving that counts as a dropped connection:
    // a live one has its limits in TamixSignalClock (shorter with other
    // signals to try).
    private static let offlineRetry: TimeInterval = 3
    // A reported signal stays closed this long waiting for the web.
    private static let signalHold: TimeInterval = 15
    private static let filmStall: TimeInterval = 40
    // VLC reports the time a few times per second while the picture moves.
    private static let moving: TimeInterval = 2
    // A film that "ends" further than this from its end has been cut.
    private static let endMarginMs: Int64 = 60_000

    weak var host: TamixStreamHost?

    private let engine = TamixVlcEngine.shared
    private var request: TamixPlayRequest?
    private var policy = TamixReconnectPolicy()
    private var clock = TamixSignalClock()
    /// Outlives each signal: counts the quick switches of the whole viewing.
    private var flap = TamixSignalFlap()
    private var retry: DispatchWorkItem?
    private var inFront = true
    /// Closed because nobody watches; opens again on the way back.
    private var suspended = false
    private(set) var paused = false
    private var everPlayed = false
    private var failureReported = false
    /// Closed after the report: the account's connection is the web's to use.
    private var held = false
    private let network = NWPathMonitor()
    private var online = true
    private var showing = false
    private var lastTime: Int64 = -1
    private var lastProgress: TimeInterval = 0
    private var lastTick: TimeInterval = 0
    private var playingSince: TimeInterval = 0
    private var playedSeconds: TimeInterval = 0
    private var knownDurationMs: Int64 = 0
    private(set) var positionMs: Int64 = 0

    // What the viewer chose in the options; a reconnection keeps it.
    private var chosenAudio: Int32?
    private var chosenSubtitle: Int32?

    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var live: Bool { request?.isLive ?? true }

    init() {
        network.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.online = path.status == .satisfied }
        }
        network.start(queue: DispatchQueue(label: "tamix.stream.network"))
    }

    deinit { network.cancel() }

    var isLoaded: Bool { request != nil }
    /// False until open(): a channel skipped in a burst never connects.
    var opened: Bool { suspended || engine.isOpen }
    /// Open, or about to open again by itself.
    var active: Bool { opened || retry != nil }
    var playedMs: Double { playedSeconds * 1000 }
    /// -1 while unknown, and always for live.
    var durationMs: Int64 { live || knownDurationMs <= 0 ? -1 : knownDurationMs }

    /// Takes a new stream without opening it; the previous one closes first.
    func prepare(_ next: TamixPlayRequest, inFront front: Bool) {
        release()
        request = next
        engine.owner = self
        policy.reset()
        inFront = front
        suspended = false
        paused = false
        everPlayed = false
        failureReported = false
        chosenAudio = nil
        chosenSubtitle = nil
        playedSeconds = 0
        knownDurationMs = 0
        positionMs = next.startMs
        lastTick = uptime
        if engine.rate != 1 { engine.rate = 1 }
    }

    /// Opens (or opens again) the stream: live at its edge, a film where it was.
    func open() {
        cancelRetry()
        guard let request = request, engine.owner === self else { return }
        guard inFront else {
            suspended = true
            return
        }
        resetProgress()
        paused = false
        host?.streamWaiting()
        engine.open(request, atMs: request.isLive ? 0 : positionMs)
    }

    /// The viewer asked again: the whole budget of attempts is back.
    func retryNow() {
        policy.reset()
        self.open()
    }

    /// Closes the connection; the place of a film is kept.
    func stop() {
        cancelRetry()
        if engine.owner === self { engine.close() }
        resetProgress()
    }

    func release() {
        stop()
        suspended = false
        request = nil
        if engine.owner === self { engine.owner = nil }
    }

    /// Back on screen. `mayOpen` is false when there is a failure to read.
    func toFront(mayOpen: Bool) {
        inFront = true
        lastTick = uptime
        guard suspended else { return }
        suspended = false
        // A paused film waits for the viewer, without a connection.
        if mayOpen && !paused { self.open() }
    }

    /// Nobody watches: the account's only connection is free for another device.
    func toBack() {
        inFront = false
        guard engine.owner === self, engine.isOpen || retry != nil else { return }
        stop()
        suspended = true
    }

    // MARK: - Films

    func togglePause() {
        if paused { resume() } else { pause() }
    }

    func pause() {
        guard !live, request != nil, !paused else { return }
        paused = true
        cancelRetry()
        // Not showing yet: opening it later is safer than pausing VLC now.
        if showing { engine.pause() } else { engine.close() }
        host?.streamPaused()
    }

    func resume() {
        guard !live, paused else { return }
        if engine.isOpen {
            paused = false
            lastProgress = uptime
            engine.play()
        } else {
            self.open()
        }
    }

    func seek(_ ms: Int64) {
        guard !live else { return }
        positionMs = ms
        lastTime = -1
        lastProgress = uptime
        if showing { engine.seek(ms) } else if !paused { self.open() }
    }

    func choose(audio: Int32) {
        chosenAudio = audio
        engine.audioTrack = audio
    }

    func choose(subtitle: Int32) {
        chosenSubtitle = subtitle
        engine.subtitleTrack = subtitle
    }

    // MARK: - Every second

    var isPlaying: Bool {
        showing && !paused && engine.isPlaying && uptime - lastProgress < TamixStream.moving
    }

    /// Counts what was really watched and notices a stuck connection.
    /// Returns whether it is playing.
    func tick() -> Bool {
        let now = uptime
        let playing = isPlaying
        if playing {
            playedSeconds += now - lastTick
            if playingSince == 0 {
                playingSince = now
            } else if now - playingSince >= TamixStream.stablePlayback {
                // Stable for a while: the next cut starts from a full budget.
                policy.reset()
            }
        } else {
            playingSince = 0
        }
        lastTick = now
        if engine.owner === self, engine.isOpen {
            if !live { knownDurationMs = max(knownDurationMs, engine.lengthMs) }
            let liveLimit = clock.limit(
                failover: request?.failover ?? false,
                attempts: policy.attempts,
                flapAllows: flap.allows(now))
            let limit = live ? liveLimit : TamixStream.filmStall
            if !paused, now - lastProgress > limit {
                if live, TamixSignalClock.isQuick(limit) { flap.record(now) }
                recover(.network, code: "STREAM_TIMEOUT", httpStatus: 0)
            } else if showing, !paused, !playing {
                host?.streamWaiting()
            }
        }
        return playing
    }

    // MARK: - Engine

    func engineTime(_ ms: Int64) {
        let moved = lastTime >= 0 && ms != lastTime
        lastTime = ms
        guard moved, !paused else { return }
        lastProgress = uptime
        clock.moved()
        if live || ms > 0 { positionMs = ms }
        if !showing {
            showing = true
            if let audio = chosenAudio { engine.audioTrack = audio }
            if let subtitle = chosenSubtitle { engine.subtitleTrack = subtitle }
        }
        let first = !everPlayed
        everPlayed = true
        host?.streamPlaying(first: first)
    }

    func enginePlayingChanged() {
        if paused { host?.streamPaused() }
    }

    func engineEnded() {
        if live {
            // A live channel never ends: the provider dropped the connection.
            recover(.network, code: "LIVE_STREAM_ENDED", httpStatus: 0)
        } else if everPlayed && (knownDurationMs <= 0 || positionMs >= knownDurationMs - TamixStream.endMarginMs) {
            engine.close()
            host?.streamEnded()
        } else {
            // Opened but with nothing to show, or cut halfway.
            recover(everPlayed ? .network : .unknown, code: "STREAM_ENDED_EARLY", httpStatus: 0)
        }
    }

    func engineFailed(httpStatus: Int, connectionFailed: Bool) {
        var failure = TamixStreamFailure.classify(httpStatus: httpStatus, connectionFailed: connectionFailed)
        // It was playing: whatever VLC tripped over, the stream broke.
        if failure == .unknown && everPlayed { failure = .network }
        let code = httpStatus > 0 ? "VLC_HTTP_STATUS" : (connectionFailed ? "VLC_CONNECTION" : "VLC_ERROR")
        recover(failure, code: code, httpStatus: httpStatus)
    }

    /// Waits and tries again, or tells the host there is no point.
    private func recover(_ failure: TamixStreamFailure, code: String, httpStatus: Int) {
        stop()
        if live && !online {
            // Without a connection nothing is the signal's fault, and no attempt is spent.
            host?.streamWaiting()
            schedule(after: TamixStream.offlineRetry)
            return
        }
        if live, request?.failover == true, !failureReported, failure.signalMayBeDown {
            failureReported = true
            // Nothing reconnects here until the web takes over, says it has no
            // other signal (carryOn) or never answers.
            held = true
            host?.streamWaiting()
            schedule(after: TamixStream.signalHold)
            host?.streamSignalFailed(failure, httpStatus: httpStatus)
            return
        }
        guard let delay = policy.nextDelay(failure, live: live) else {
            host?.streamGaveUp(failure, code: code, httpStatus: httpStatus)
            return
        }
        host?.streamWaiting()
        if policy.attempts > 1 {
            host?.streamReconnecting(policy.attempts, of: policy.maxAttempts(failure, live: live))
        }
        schedule(after: delay)
    }

    private func schedule(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in self?.open() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The web has no other signal for the one reported: back to reconnecting
    /// it. False when it was not being held.
    func carryOn() -> Bool {
        guard held else { return false }
        self.open()
        return true
    }

    private func cancelRetry() {
        retry?.cancel()
        retry = nil
        held = false
    }

    private func resetProgress() {
        showing = false
        clock.reset()
        lastTime = -1
        lastProgress = uptime
        playingSince = 0
    }
}
