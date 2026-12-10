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
///
/// A live channel that stops is handled by the antifreeze (TamixLiveRecovery,
/// whose numbers are all in one place): a nudge, then the same signal again,
/// and only if that does not hold another signal or the slow retries.
final class TamixStream: TamixVlcEngineOwner {
    // A film playing this long starts its next cut from a full budget (a live
    // channel's budget has its own, TamixLiveRecovery.sustained).
    private static let stablePlayback: TimeInterval = 10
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
    /// The antifreeze of the live signal that is loaded.
    private var recovery = TamixLiveRecovery(memory: TamixStream.bufferMemory)
    /// The buffer level this device has needed, for every channel until the
    /// app closes (main thread only; nothing is written to disk).
    private static var bufferMemory = TamixLiveBufferMemory()
    private var retry: DispatchWorkItem?
    private var inFront = true
    /// Closed because nobody watches; opens again on the way back.
    private var suspended = false
    private(set) var paused = false
    /// How the picture reaches the screen. Picture in Picture changes it
    /// (`setRender`); it stays through reconnections and channel changes, and
    /// the player puts it back when PiP ends.
    var render: TamixRender = .normal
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
    /// This stream showed a picture at some point (a later failure is a cut,
    /// not a signal that never worked).
    var hasPlayed: Bool { everPlayed }
    /// -1 while unknown, and always for live.
    var durationMs: Int64 { live || knownDurationMs <= 0 ? -1 : knownDurationMs }

    /// Takes a new stream without opening it; the previous one closes first.
    func prepare(_ next: TamixPlayRequest, inFront front: Bool) {
        release()
        request = next
        engine.owner = self
        policy.reset()
        recovery = TamixLiveRecovery(memory: TamixStream.bufferMemory)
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
        // First what this opening asks for, then the connection counts as open.
        let caching = recovery.cachingMs
        recovery.opened(uptime)
        paused = false
        host?.streamWaiting()
        engine.open(request, atMs: request.isLive ? 0 : positionMs, cachingMs: caching, render: render)
    }

    /// Changes how the picture is shown: the stream in the engine opens again
    /// in the other player (a film where it was, a live channel at its edge).
    /// Nothing is opened for a stream that is closed or paused: the next
    /// opening uses the new render.
    func setRender(_ next: TamixRender) {
        guard render != next else { return }
        render = next
        guard engine.owner === self, request != nil, engine.isOpen else { return }
        self.open()
    }

    /// The viewer asked again: the whole budget of attempts is back.
    func retryNow() {
        policy.reset()
        recovery.refill()
        self.open()
    }

    /// Closes the connection; the place of a film is kept.
    func stop() {
        cancelRetry()
        if engine.owner === self { engine.close() }
        resetProgress()
    }

    /// What the antifreeze counted of this viewing (live only is of interest).
    func antifreezeSummary() -> TamixAntifreezeStats {
        recovery.finish(uptime)
        return recovery.stats
    }

    func release() {
        if request != nil, live {
            let stats = antifreezeSummary()
            rememberBuffer()
            if stats.stalls > 0 || stats.reloads > 0 || stats.switches > 0 {
                note("session stalls=\(stats.stalls) stalledMs=\(Int(stats.stalledMs)) "
                    + "pushes=\(stats.pushes) reloads=\(stats.reloads) switches=\(stats.switches) "
                    + "bufferLevel=\(stats.bufferLevel) lostPictures=\(stats.lostPictures) "
                    + "corruptedPackets=\(stats.corruptedPackets) discontinuities=\(stats.discontinuities)")
            }
        }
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
            } else if !live, now - playingSince >= TamixStream.stablePlayback {
                // Stable for a while: the next cut starts from a full budget.
                policy.reset()
            }
        } else {
            playingSince = 0
        }
        lastTick = now
        if engine.owner === self, engine.isOpen {
            if live {
                watchLive(now, playing: playing)
            } else {
                knownDurationMs = max(knownDurationMs, engine.lengthMs)
                if !paused, now - lastProgress > TamixStream.filmStall {
                    recover(.network, code: "STREAM_TIMEOUT", httpStatus: 0)
                } else if showing, !paused, !playing {
                    host?.streamWaiting()
                }
            }
        }
        return playing
    }

    /// The antifreeze's look at a live channel (levels 1 and 2 here; the
    /// reload and what follows are in `recover`).
    private func watchLive(_ now: TimeInterval, playing: Bool) {
        let counters = engine.counters
        var sample = TamixLiveSample(
            now: now, positionMs: lastTime, frames: counters?.frames, bytes: counters?.bytes)
        if TamixLiveRecovery.faultCounters {
            sample.lost = counters?.lost
            sample.corrupted = counters?.corrupted
            sample.discontinuities = counters?.discontinuities
        }
        let verdict = recovery.look(sample)
        rememberBuffer()
        // Sustained playing gives the slow retries their budget back as well.
        if recovery.consumeRefill() { policy.reset() }
        switch verdict {
        case .wait:
            if showing, !playing { host?.streamWaiting() }
        case .push:
            note("N2 push (play again)")
            engine.play()
        case .dropped:
            recover(.network, code: "STREAM_TIMEOUT", httpStatus: 0)
        }
    }

    // MARK: - Engine

    func engineTime(_ ms: Int64) {
        let moved = lastTime >= 0 && ms != lastTime
        lastTime = ms
        guard moved, !paused else { return }
        lastProgress = uptime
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

    func engineBuffering() {
        guard live else { return }
        recovery.buffering(uptime)
        rememberBuffer()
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
        // It was playing: whatever VLC tripped over, the stream broke. A live
        // signal the web can replace that fails before its first picture is
        // the signal's fault too: the web is asked for the next one
        // (`unavailable`) instead of the player closing with an error; once the
        // web has been asked, the error goes on to it as before (other engines).
        let askable = live && request?.failover == true && !failureReported
        if failure == .unknown && (everPlayed || askable) { failure = .network }
        let code = httpStatus > 0 ? "VLC_HTTP_STATUS" : (connectionFailed ? "VLC_CONNECTION" : "VLC_ERROR")
        // The provider said no (404, 5xx): the same address will say it again.
        let refused = httpStatus > 0 && (failure == .channel || failure == .server)
        recover(failure, code: code, httpStatus: httpStatus, refused: refused)
    }

    /// Waits and tries again, or tells the host there is no point.
    ///
    /// A live channel that stopped (still, closed by the server or failed)
    /// first gets the same signal again, its connection closed beforehand
    /// (level 3). Only when that does not hold (level 4) is the signal given
    /// up: to the web if it has another one, else the slow retries.
    private func recover(
        _ failure: TamixStreamFailure, code: String, httpStatus: Int, refused: Bool = false
    ) {
        stop()
        if live && !online {
            // Without a connection nothing is the signal's fault, and no attempt is spent.
            host?.streamWaiting()
            schedule(after: TamixStream.offlineRetry)
            return
        }
        if live, failure.signalMayBeDown {
            let step = refused ? recovery.refused(uptime) : recovery.dropped(uptime)
            rememberBuffer()
            switch step {
            case .reload(let wait):
                note("N3 reload \(recovery.reloads)/\(TamixLiveRecovery.maxReloads) in \(wait)s "
                    + "(\(code), buffer level \(recovery.bufferLevel))")
                host?.streamWaiting()
                schedule(after: wait)
                return
            case .switchSignal:
                note("N4 signal given up (\(code))")
            }
        }
        let level4 = TamixLiveRecovery.escalation(
            failover: request?.failover ?? false, alreadyAsked: failureReported)
        if live, level4 == .askWeb, failure.signalMayBeDown {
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

    /// One line of the antifreeze's log. Never the address of the stream.
    private func rememberBuffer() {
        TamixStream.bufferMemory = recovery.memory
    }

    private func note(_ text: String) {
        NSLog("%@", "[antifreeze] " + text)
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
        lastTime = -1
        lastProgress = uptime
        playingSince = 0
    }
}
