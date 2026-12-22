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
/// A live channel is looked at before VLC opens it (TamixSignalProbe: is it on
/// the air?) and watched while it plays (TamixLiveRecovery, whose numbers are
/// all in one place): the same signal again when the picture has stopped, and
/// only if that does not hold another signal or the slow retries.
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
    private var recovery = TamixLiveRecovery()
    private let probe = TamixSignalProbe()
    /// The live address is being looked at; VLC opens it afterwards.
    private var probing = false
    /// The address VLC was last given for this channel (a list's is the one
    /// its redirect led to).
    private var liveAddress: URL?
    /// That address was opened again without looking: what it carries (a
    /// session of the provider) may have expired meanwhile.
    private var trusted = false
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
    /// Why, when trying the same signal again would be a loop.
    private var hopeless: (failure: TamixStreamFailure, httpStatus: Int)?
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
    var opened: Bool { suspended || probing || engine.isOpen }
    /// Open, or about to open again by itself.
    var active: Bool { opened || retry != nil }
    var playedMs: Double { playedSeconds * 1000 }
    /// This stream showed a picture at some point (a later failure is a cut,
    /// not a signal that never worked).
    var hasPlayed: Bool { everPlayed && !recovery.pictureless }
    /// -1 while unknown, and always for live.
    var durationMs: Int64 { live || knownDurationMs <= 0 ? -1 : knownDurationMs }

    /// Takes a new stream without opening it; the previous one closes first.
    func prepare(_ next: TamixPlayRequest, inFront front: Bool) {
        release()
        request = next
        engine.owner = self
        policy.reset()
        recovery = TamixLiveRecovery(format: TamixLiveFormat.of(next.url))
        liveAddress = nil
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
        open(atOnce: false)
    }

    /// `atOnce`: a live address that worked a moment ago is not looked at again.
    private func open(atOnce: Bool) {
        cancelRetry()
        guard let request = request, engine.owner === self else { return }
        guard inFront else {
            suspended = true
            return
        }
        resetProgress()
        paused = false
        host?.streamWaiting()
        guard request.isLive else {
            engine.open(request, url: request.url, atMs: positionMs, render: render)
            return
        }
        trusted = atOnce && liveAddress != nil
        if trusted, let address = liveAddress {
            openLive(request, address)
            return
        }
        // One connection: VLC's goes before the look.
        engine.close()
        probing = true
        probe.start(request.url, headers: request.vlcHeaders) { [weak self] result in
            self?.probed(result)
        }
    }

    private func probed(_ result: TamixProbeResult) {
        probing = false
        guard let request = request, live else { return }
        switch result {
        case .ready(let address, let format):
            if format != recovery.format { recovery = TamixLiveRecovery(format: format) }
            openLive(request, address)
        case .offAir:
            recover(.offAir, code: "LIVE_OFF_AIR", httpStatus: 0, end: .still)
        case .refused(let status):
            recover(.classify(httpStatus: status, connectionFailed: false), code: "HTTP_STATUS",
                    httpStatus: status, end: .refused(status))
        case .silent:
            recover(.network, code: "HTTP_TIMEOUT", httpStatus: 0, end: .still)
        }
    }

    private func openLive(_ request: TamixPlayRequest, _ address: URL) {
        liveAddress = address
        recovery.opened(uptime)
        engine.open(request, url: address, atMs: 0, options: recovery.format.options, render: render)
    }

    /// Changes how the picture is shown: the stream in the engine opens again
    /// in the other player (a film where it was, a live channel at its edge).
    /// Nothing is opened for a stream that is closed or paused: the next
    /// opening uses the new render.
    func setRender(_ next: TamixRender) {
        guard render != next else { return }
        render = next
        guard engine.owner === self, request != nil, engine.isOpen else { return }
        open(atOnce: true)
    }

    /// The viewer asked again: the whole budget of attempts is back.
    func retryNow() {
        policy.reset()
        recovery.refill()
        TamixSignalProbe.memory.forget()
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
            if stats.stalls > 0 || stats.reloads > 0 || stats.switches > 0 {
                note("session stalls=\(stats.stalls) stalledMs=\(Int(stats.stalledMs)) "
                    + "reloads=\(stats.reloads) switches=\(stats.switches) lostPictures=\(stats.lostPictures) "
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
        guard engine.owner === self, engine.isOpen || probing || retry != nil else { return }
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
        guard showing, !paused, engine.isPlaying else { return false }
        // A live picture may go on for seconds after VLC's last word of it.
        return live ? recovery.isMoving(uptime) : uptime - lastProgress < TamixStream.moving
    }

    /// Counts what was really watched and notices a stuck connection.
    /// Returns whether it is playing.
    func tick() -> Bool {
        let now = uptime
        let stopped = live && engine.owner === self && engine.isOpen && lookAtLive(now) == .dropped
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
                if stopped {
                    recover(.network, code: "STREAM_TIMEOUT", httpStatus: 0, end: .still)
                } else if showing, !playing {
                    host?.streamWaiting()
                }
            } else {
                knownDurationMs = max(knownDurationMs, engine.lengthMs)
                if !paused, now - lastProgress > TamixStream.filmStall {
                    recover(.network, code: "STREAM_TIMEOUT", httpStatus: 0, end: .still)
                } else if showing, !paused, !playing {
                    host?.streamWaiting()
                }
            }
        }
        return playing
    }

    /// The antifreeze's look at a live channel.
    private func lookAtLive(_ now: TimeInterval) -> TamixLiveVerdict {
        let counters = engine.counters
        var sample = TamixLiveSample(
            now: now, positionMs: lastTime, frames: counters?.frames, bytes: counters?.bytes)
        // Asked of VLC only until the first picture.
        sample.decoded = counters?.decoded
        sample.hasVideo = counters?.decoded == 0 && engine.hasVideo
        if TamixLiveRecovery.faultCounters {
            sample.lost = counters?.lost
            sample.corrupted = counters?.corrupted
            sample.discontinuities = counters?.discontinuities
        }
        let verdict = recovery.look(sample)
        // Sustained playing gives the slow retries their budget back as well.
        if recovery.consumeRefill() { policy.reset() }
        return verdict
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

    func engineEnded(httpStatus: Int, connectionFailed: Bool) {
        if live {
            // VLC also "ends" a channel whose list was refused.
            if httpStatus > 0 {
                engineFailed(httpStatus: httpStatus, connectionFailed: connectionFailed)
                return
            }
            // A live channel never ends: the provider closed the connection,
            // or a piece of the list failed (VLC does not ask for it again).
            recover(.network, code: "LIVE_STREAM_ENDED", httpStatus: 0, end: .closed)
        } else if everPlayed && (knownDurationMs <= 0 || positionMs >= knownDurationMs - TamixStream.endMarginMs) {
            engine.close()
            host?.streamEnded()
        } else {
            // Opened but with nothing to show, or cut halfway.
            recover(everPlayed ? .network : .unknown, code: "STREAM_ENDED_EARLY", httpStatus: 0, end: .closed)
        }
    }

    func engineFailed(httpStatus: Int, connectionFailed: Bool) {
        if live, trusted, httpStatus > 0 {
            // The old address was refused, not the channel: asked anew.
            self.open()
            return
        }
        var failure = TamixStreamFailure.classify(httpStatus: httpStatus, connectionFailed: connectionFailed)
        // It was playing: whatever VLC tripped over, the stream broke. A live
        // signal the web can replace that fails before its first picture is
        // the signal's fault too: the web is asked for the next one
        // (`unavailable`) instead of the player closing with an error; once the
        // web has been asked, the error goes on to it as before (other engines).
        let askable = live && request?.failover == true && !failureReported
        if failure == .unknown && (everPlayed || askable) { failure = .network }
        let code = httpStatus > 0 ? "VLC_HTTP_STATUS" : (connectionFailed ? "VLC_CONNECTION" : "VLC_ERROR")
        recover(failure, code: code, httpStatus: httpStatus, end: httpStatus > 0 ? .refused(httpStatus) : .closed)
    }

    /// Waits and tries again, or tells the host there is no point.
    ///
    /// A live channel that stopped (still, closed by the provider or failed)
    /// first gets the same signal again, its connection closed beforehand.
    /// Only when that does not hold is the signal given up: to the web if it
    /// has another one, else the slow retries. A channel that is not
    /// broadcasting goes straight there, and is never retried.
    private func recover(
        _ reason: TamixStreamFailure, code: String, httpStatus: Int, end: TamixLiveEnd
    ) {
        stop()
        var failure = reason
        if live && !online {
            // Without a connection nothing is the signal's fault, and no attempt is spent.
            host?.streamWaiting()
            schedule(after: TamixStream.offlineRetry)
            return
        }
        if live, failure.signalMayBeDown, failure != .offAir {
            switch recovery.dropped(uptime, end) {
            case .reload(let wait):
                note("same signal again \(recovery.reloads)/\(TamixLiveRecovery.reloadWaits.count) in \(wait)s (\(code))")
                host?.streamWaiting()
                schedule(after: wait, atOnce: recovery.reopensAtOnce)
                return
            case .giveUp:
                note("signal given up (\(code))")
            case .offAir:
                note("not broadcasting (\(code))")
                failure = .offAir
                if let url = request?.url { TamixSignalProbe.memory.channelIsOffAir(url, uptime) }
            }
        }
        let next = TamixLiveRecovery.escalation(
            failover: request?.failover ?? false, alreadyAsked: failureReported)
        // A refused account may be the previous connection still counted: asked
        // again once, and if it is refused again it is this copy.
        let refusedTwice = failure == .account && !hasPlayed && policy.attempts > 0
        if live, next == .askWeb, failure.signalMayBeDown || refusedTwice {
            failureReported = true
            // Nothing reconnects here until the web takes over, says it has no
            // other signal (carryOn) or never answers.
            held = true
            if failure == .offAir || failure == .channel { hopeless = (failure, httpStatus) }
            host?.streamWaiting()
            schedule(after: TamixStream.signalHold)
            host?.streamSignalFailed(failure, httpStatus: httpStatus)
            return
        }
        guard let delay = policy.nextDelay(failure, live: live, played: hasPlayed) else {
            // It is there and shows nothing: not a network failure to the viewer.
            let mute = failure == .network && live && !hasPlayed && liveAddress != nil
            host?.streamGaveUp(mute ? .offAir : failure, code: code, httpStatus: httpStatus)
            return
        }
        host?.streamWaiting()
        if policy.attempts > 1 {
            host?.streamReconnecting(
                policy.attempts, of: policy.maxAttempts(failure, live: live, played: hasPlayed))
        }
        schedule(after: delay)
    }

    /// One line of the antifreeze's log. Never the address of the stream.
    private func note(_ text: String) {
        NSLog("%@", "[antifreeze] " + text)
    }

    private func schedule(after delay: TimeInterval, atOnce: Bool = false) {
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if !self.sayHopeless() { self.open(atOnce: atOnce) }
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The web has no other signal for the one reported: back to reconnecting
    /// it, or the reason on screen if that would be a loop. False when it was
    /// not being held.
    func carryOn() -> Bool {
        guard held else { return false }
        if !sayHopeless() { self.open() }
        return true
    }

    private func sayHopeless() -> Bool {
        guard let why = hopeless else { return false }
        cancelRetry()
        host?.streamGaveUp(why.failure, code: "LIVE_OFF_AIR", httpStatus: why.httpStatus)
        return true
    }

    private func cancelRetry() {
        retry?.cancel()
        retry = nil
        held = false
        hopeless = nil
        probe.cancel()
        probing = false
    }

    private func resetProgress() {
        showing = false
        lastTime = -1
        lastProgress = uptime
        playingSince = 0
    }
}
