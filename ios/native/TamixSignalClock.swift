import Foundation

/// What the antifreeze looks at, once a second, of a live stream.
struct TamixLiveSample {
    let now: TimeInterval
    /// The time VLC last reported, in ms; -1 while it has reported none.
    let positionMs: Int64
    /// Pictures VLC has put on the screen; nil when VLC does not say.
    let frames: Int64?
    /// Bytes VLC has read from the provider; nil when VLC does not say.
    let bytes: Int64?
    /// Telemetry only (totals of the connection, nil when VLC does not say):
    /// pictures lost, corrupted data packets, discontinuities.
    var lost: Int64? = nil
    var corrupted: Int64? = nil
    var discontinuities: Int64? = nil
}

/// What one look at a live stream decides.
enum TamixLiveVerdict: Equatable {
    /// Nothing to do yet (also: it is moving).
    case wait
    /// Level 2: nudge the player (play again); keep the connection and the signal.
    case push
    /// The stream has stopped for good: reload it (`TamixLiveRecovery.dropped`).
    case dropped
}

/// What to do about a stream that has stopped for good.
enum TamixLiveStep: Equatable {
    /// Level 3: the SAME signal again, after this many seconds.
    case reload(after: TimeInterval)
    /// Level 4: the reloads did not hold; the signal is given up (another
    /// signal if there is one, else the slow retries of TamixReconnectPolicy).
    case switchSignal
}

/// Who answers level 4.
enum TamixLiveEscalation: Equatable {
    /// The web may have another signal of the channel: tell it.
    case askWeb
    /// Alone (or the web was already asked): the slow retries and, in the end,
    /// the failure on screen.
    case retryAlone
}

/// What the antifreeze counted in one viewing (log and `closed` event; no UI).
struct TamixAntifreezeStats: Equatable {
    /// Stops of the picture after it had played (VLC `.buffering` after
    /// `.playing`, or a stream found still).
    var stalls = 0
    var stalledSeconds: TimeInterval = 0
    /// Level 2 nudges, level 3 reloads and level 4 escalations.
    var pushes = 0
    var reloads = 0
    var switches = 0
    /// The buffer level in force now (0 = the base one).
    var bufferLevel = 0
    /// What VLC counted wrong on the way (sums over the reloads of a viewing;
    /// libvlc may leave the last two at 0 outside stream output).
    var lostPictures = 0
    var corruptedPackets = 0
    var discontinuities = 0

    var stalledMs: Double { stalledSeconds * 1000 }
}

/// What a device remembers of its buffer between channels, in memory for the
/// run of the app (TamixStream keeps it; nothing is written to disk).
struct TamixLiveBufferMemory: Equatable {
    var level = 0
    /// Seconds played without a stop since the last one (counts toward going down).
    var calm: TimeInterval = 0
}

/// The antifreeze of a live stream: what to do, and when, when the picture
/// stops. The same levels, numbers and reasons as the web's
/// LiveSignalWatchdog and Android's TamixSignalWatchdog (the TS `.ts` live
/// of a provider cuts now and then; the viewer must see a blink, not a stop).
/// Foundation only: tests/main.swift runs it without a Mac project.
///
/// A stop is a stream that does not move: no new time, and no new pictures
/// (bytes while nothing has been shown yet).
///
///   N0 prevention: a big, adaptive network cache (`bufferLevelsMs`).
///   N1 under `pushAfter` of stop: nothing.
///   N2 `pushAfter`: play again. Nothing is closed, nothing changes.
///   N3 `reloadAfter` (`startReloadAfter` before the first picture), or the
///      server closed the stream, or VLC said error: the SAME signal again,
///      its connection and media closed first (the provider admits a few),
///      after `reloadWaits`; `maxReloads` times.
///   N4 only when those reloads did not hold: another signal, or the slow
///      retries and the failure that were already there. An explicit refusal
///      of the provider (HTTP 404, 5xx...) goes straight here (`refused`).
///
/// Before the first picture of a viewing there is ONE reload, `startReloadAfter`
/// (7 s) into a silent start, and a second silent `startRetryAfter` (2 s) later
/// the signal is given up: about 10 s in all.
///
/// The budget of reloads comes back after `sustained` of playing.
///
/// The buffer: VLC shows nothing until it has `network-caching` of stream, so
/// a big cache is a late start and no freezes. It has three levels; two stops
/// within `raiseWindow`, or the second reload of a channel, raise it (the next
/// (re)load uses it); `calmToLower` of playing without a stop lowers it. The
/// full level is used from the first opening (`quickStartCachingMs` is 0: the
/// start may take up to the cache; set it to a small cache to start sooner at
/// the price of an unprotected first stretch).
///
/// The picture is never reloaded while VLC's cache still serves it: nothing
/// here acts on the server closing before VLC says `.ended` (only after its
/// decoders have emptied), only on a picture that has stopped. A stop whose
/// data is still arriving is VLC refilling its cache: it is left alone up to
/// the cache plus `refillMargin`.
struct TamixLiveRecovery {
    /// A stop of this long gets a nudge. Not measured: adjust here.
    static let pushAfter: TimeInterval = 2
    /// A stop of this long gets a reload (the viewer has waited long enough).
    static let reloadAfter: TimeInterval = 5
    /// No picture yet and nothing arriving: first frames land in 2-5 s, 7 s
    /// leaves margin (the first try).
    static let startReloadAfter: TimeInterval = 7
    /// The same, for the try after the one reload before the first picture.
    static let startRetryAfter: TimeInterval = 2
    /// Reloads of the same signal before its first picture (then it is given up).
    static let maxStartReloads = 1
    /// No picture yet but bytes keep coming (the cache fills): at least this
    /// long (and the cache plus 10 s), then it is given up as stuck.
    static let startPatience: TimeInterval = 20
    /// Waits before each reload; it grows so a provider that is down is not
    /// hammered. `maxReloads` of them are used, the rest is headroom.
    static let reloadWaits: [TimeInterval] = [0.5, 1, 2, 4]
    /// Reloads of the same signal before it is given up.
    static let maxReloads = 3
    /// Playing this long without a stop gives the budget back.
    static let sustained: TimeInterval = 30
    /// A still time over this counts as a stall (telemetry only).
    static let noticed: TimeInterval = 1
    /// A longer gap between two looks means the screen was away: start over.
    static let awayGap: TimeInterval = 5
    /// `network-caching` of live channels by level, in ms (films keep their
    /// own). 2000 before the antifreeze. VLC 3.0.x holds the picture until
    /// that much stream has arrived (es_out.c), and its limit is 60000.
    /// Alejandro (3-dic-2026) accepts ~10 s behind the live if it ends the stops.
    static let bufferLevelsMs = [10_000, 15_000, 20_000]
    /// First opening of a channel at the base level: a small cache, so the
    /// picture does not wait for the big one (0: no, the full level from the
    /// start; Alejandro, 3-dic-2026: the start may be slow, the cuts may not).
    static let quickStartCachingMs = 0
    /// The first reload of a series (the picture had stopped, the cache is
    /// empty anyway) asks for this small cache, so the picture is back in
    /// seconds instead of after a full refill; the next reload, and the next
    /// opening, have the full level again. The price is a small cache until
    /// then. 0: reloads ask for the full level.
    static let reloadCachingMs = 0
    /// Stopped picture, data still arriving: VLC is refilling its cache; it
    /// gets the cache's time plus this many seconds before it is called stuck.
    static let refillMargin: TimeInterval = 10
    /// `clock-jitter` of live channels, ms; nil leaves VLC's 5000. NOT
    /// raised: in es_out.c a late PCR inside this margin flushes the cache
    /// and rebuffers (ES_OUT_RESET_PCR), beyond it the clock just resets; a
    /// bigger margin sends more late PCRs to the flushing branch. Only for
    /// trying it on a device.
    static let clockJitterMs: Int? = nil
    /// Read VLC's lost pictures / corrupted packets / discontinuities (telemetry).
    static let faultCounters = true
    /// This many stops within `raiseWindow` raise the buffer one level...
    static let stallsToRaise = 2
    static let raiseWindow: TimeInterval = 60
    /// ...and so does entering a reload for this many times in a channel.
    static let raiseOnReload = 2
    /// Playing this long without a stop lowers it one level (never below 0).
    static let calmToLower: TimeInterval = 300
    /// `:http-continuous` on live channels: OFF. In VLC 3.0.x it makes the http
    /// access read in its live mode, and measured with libvlc 3.0.21 on real
    /// channels (4-dic-2026) the player's time, its `displayedPictures` and its
    /// TimeChanged events then refresh only every 1-4 s (0.3 s without it) while
    /// the picture itself plays: this watchdog read that as a stop every 2 s
    /// (nudge, stall count, spinner) and the iPhone cut all the time (0.40.3).
    static let httpContinuous = false

    /// Reloads spent since the budget was last full.
    private(set) var reloads = 0
    private(set) var stats = TamixAntifreezeStats()
    /// 0...`bufferLevelsMs.count - 1`.
    private(set) var bufferLevel = 0
    private var calm: TimeInterval = 0
    private var recentStalls: [TimeInterval] = []
    /// Reloads made before the first picture.
    private var startReloads = 0
    /// A reload was decided and has not opened yet.
    private var reloadPending = false
    /// Last time bytes arrived from the provider.
    private var dataAt: TimeInterval = 0
    private var lastLost: Int64?
    private var lastCorrupted: Int64?
    private var lastDiscontinuities: Int64?

    private var openedAt: TimeInterval = 0
    private var lookedAt: TimeInterval?
    private var aliveAt: TimeInterval = 0
    private var videoAt: TimeInterval = 0
    private var position: Int64 = -1
    private var frames: Int64?
    private var bytes: Int64?
    /// This connection has shown something.
    private var started = false
    /// Pictures have been seen moving on this connection.
    private var videoSeen = false
    private var pushed = false
    /// Something played in this viewing (survives reloads).
    private var playedOnce = false
    private var healthySince: TimeInterval?
    private var stallSince: TimeInterval?
    private var refilled = false

    init(memory: TamixLiveBufferMemory = TamixLiveBufferMemory()) {
        bufferLevel = min(max(memory.level, 0), TamixLiveRecovery.bufferLevelsMs.count - 1)
        calm = memory.calm
        stats.bufferLevel = bufferLevel
    }

    /// What to remember for the next channel.
    var memory: TamixLiveBufferMemory {
        TamixLiveBufferMemory(level: bufferLevel, calm: calm)
    }

    /// `network-caching` for the next (re)load, in ms.
    var cachingMs: Int {
        let full = TamixLiveRecovery.bufferLevelsMs[bufferLevel]
        let quick = TamixLiveRecovery.quickStartCachingMs
        if !playedOnce && bufferLevel == 0 && quick > 0 { return min(full, quick) }
        let small = TamixLiveRecovery.reloadCachingMs
        if playedOnce && reloadPending && reloads == 1 && small > 0 { return min(full, small) }
        return full
    }

    /// Level 4 belongs to the web when it may have another signal.
    static func escalation(failover: Bool, alreadyAsked: Bool) -> TamixLiveEscalation {
        failover && !alreadyAsked ? .askWeb : .retryAlone
    }

    /// A connection opens (or opens again): no picture yet.
    mutating func opened(_ now: TimeInterval) {
        openedAt = now
        lookedAt = nil
        aliveAt = now
        videoAt = now
        position = -1
        frames = nil
        bytes = nil
        started = false
        videoSeen = false
        pushed = false
        healthySince = nil
        reloadPending = false
        dataAt = now
        lastLost = nil
        lastCorrupted = nil
        lastDiscontinuities = nil
    }

    /// The viewer asked again: the whole budget is back.
    mutating func refill() {
        reloads = 0
    }

    /// True once after the budget came back by itself (the caller resets what
    /// else counts attempts).
    mutating func consumeRefill() -> Bool {
        defer { refilled = false }
        return refilled
    }

    /// VLC said `.buffering`: a stop if it had played.
    mutating func buffering(_ now: TimeInterval) {
        if playedOnce { beginStall(now) }
    }

    /// The viewing ends: a stall still open is closed.
    mutating func finish(_ now: TimeInterval) {
        endStall(now)
    }

    /// One look at the stream. Call it once a second while it is open.
    mutating func look(_ sample: TamixLiveSample) -> TamixLiveVerdict {
        let now = sample.now
        let previous = lookedAt
        let away = previous.map { now - $0 > TamixLiveRecovery.awayGap } ?? false
        lookedAt = now
        let positionMoved = sample.positionMs >= 0 && sample.positionMs != position
        let framesMoved = frames != nil && sample.frames != nil && sample.frames != frames
        let bytesMoved = bytes != nil && sample.bytes != nil && sample.bytes != bytes
        if sample.positionMs >= 0 { position = sample.positionMs }
        frames = sample.frames
        bytes = sample.bytes
        if bytesMoved { dataAt = now }
        let lostNow = TamixLiveRecovery.growth(sample.lost, &lastLost)
        let corruptedNow = TamixLiveRecovery.growth(sample.corrupted, &lastCorrupted)
        let breaksNow = TamixLiveRecovery.growth(sample.discontinuities, &lastDiscontinuities)
        stats.lostPictures += lostNow
        stats.corruptedPackets += corruptedNow
        stats.discontinuities += breaksNow
        if framesMoved {
            videoSeen = true
            videoAt = now
        }
        if away {
            // The screen was off: nothing is known about the gap.
            aliveAt = now
            videoAt = now
            dataAt = now
            healthySince = nil
            return .wait
        }
        // Shown so far: time or pictures. Bytes alone prove a picture only
        // before the first one (a slow start) or when VLC counts no pictures.
        let shown = positionMoved || framesMoved
        if shown && !started {
            started = true
            playedOnce = true
        }
        if started {
            if shown || (sample.frames == nil && bytesMoved) { aliveAt = now }
        } else if shown || bytesMoved {
            aliveAt = now
        }
        // With pictures counted, audio that goes on over a frozen picture is
        // still a stop: the picture's own clock decides.
        let quiet = started && videoSeen ? now - videoAt : now - aliveAt

        if started && quiet < TamixLiveRecovery.noticed {
            endStall(now)
            // It moves again: the next stop gets its nudge too.
            pushed = false
            if let before = previous, bufferLevel > 0 {
                calm += now - before
                if calm >= TamixLiveRecovery.calmToLower {
                    bufferLevel -= 1
                    stats.bufferLevel = bufferLevel
                    calm = 0
                }
            }
            if let since = healthySince {
                if now - since >= TamixLiveRecovery.sustained {
                    reloads = 0
                    refilled = true
                    healthySince = now
                }
            } else {
                healthySince = now
            }
        } else {
            healthySince = nil
            if started { beginStall(now - quiet) }
        }

        if !started {
            let limit = startReloads == 0
                ? TamixLiveRecovery.startReloadAfter : TamixLiveRecovery.startRetryAfter
            let patience = max(TamixLiveRecovery.startPatience, Double(cachingMs) / 1000 + 10)
            let slow = quiet >= limit
            let hopeless = now - openedAt >= patience
            return slow || hopeless ? .dropped : .wait
        }
        if quiet >= TamixLiveRecovery.reloadAfter {
            // Everything stopped but data still arriving: VLC is refilling its
            // cache, and a reload would only start that again.
            let refilling = now - aliveAt >= TamixLiveRecovery.noticed
                && now - dataAt < TamixLiveRecovery.reloadAfter
            let stuck = quiet >= Double(cachingMs) / 1000 + TamixLiveRecovery.refillMargin
            if !refilling || stuck { return .dropped }
        }
        if quiet >= TamixLiveRecovery.pushAfter && !pushed {
            pushed = true
            stats.pushes += 1
            return .push
        }
        return .wait
    }

    /// The stream stopped for good: found still by `look`, closed by the
    /// server (VLC `.ended` on a live channel, which never ends) or failed.
    mutating func dropped(_ now: TimeInterval) -> TamixLiveStep {
        let waits = TamixLiveRecovery.reloadWaits
        if !playedOnce {
            // No picture yet in this viewing: one reload, then the signal is given up.
            guard startReloads < TamixLiveRecovery.maxStartReloads else {
                stats.switches += 1
                return .switchSignal
            }
            startReloads += 1
            countReload()
            reloadPending = true
            return .reload(after: waits[0])
        }
        beginStall(now)
        if reloads < TamixLiveRecovery.maxReloads {
            let wait = waits[min(reloads, waits.count - 1)]
            reloads += 1
            countReload()
            reloadPending = true
            return .reload(after: wait)
        }
        stats.switches += 1
        return .switchSignal
    }

    /// How much a VLC counter grew since the last look (counters belong to one
    /// connection; a smaller value starts over). Unknown counts nothing.
    private static func growth(_ now: Int64?, _ last: inout Int64?) -> Int {
        defer { last = now }
        guard let value = now, let before = last, value >= before else { return 0 }
        return Int(value - before)
    }

    /// The provider refused outright (HTTP 404, 5xx...): reloading the same
    /// address will not change it. Straight to level 4.
    mutating func refused(_ now: TimeInterval) -> TamixLiveStep {
        if playedOnce { beginStall(now) }
        stats.switches += 1
        return .switchSignal
    }

    private mutating func countReload() {
        stats.reloads += 1
        if stats.reloads == TamixLiveRecovery.raiseOnReload { raiseBuffer() }
    }

    private mutating func raiseBuffer() {
        calm = 0
        if bufferLevel < TamixLiveRecovery.bufferLevelsMs.count - 1 {
            bufferLevel += 1
            stats.bufferLevel = bufferLevel
        }
    }

    private mutating func beginStall(_ since: TimeInterval) {
        guard stallSince == nil else { return }
        stallSince = since
        stats.stalls += 1
        calm = 0
        recentStalls.removeAll { since - $0 >= TamixLiveRecovery.raiseWindow }
        recentStalls.append(since)
        if recentStalls.count >= TamixLiveRecovery.stallsToRaise {
            recentStalls.removeAll()
            raiseBuffer()
        }
    }

    private mutating func endStall(_ now: TimeInterval) {
        guard let since = stallSince else { return }
        stats.stalledSeconds += max(0, now - since)
        stallSince = nil
    }
}

/// Tells a channel whose own broadcast is a "channel under maintenance" loop
/// from a real one: it plays, but sends very little (measured on the Fire TV,
/// ~47 KB/s while a normal HD channel takes 4-8 Mbps). Same rule as Android's
/// TamixEmptyBroadcast. NOT wired on the iPhone yet: it needs VLC's input
/// bitrate and its unit confirmed on a Mac (see the 0.40 report).
struct TamixEmptyBroadcast {
    /// Below this height the channel is SD: legitimately low bitrates.
    static let minHeight = 720
    /// Above the 380 kbps measured on a loop, far below the lowest HD ladders.
    static let maxBitsPerSecond = 500_000.0
    /// Playing time to average over.
    static let minPlayed: TimeInterval = 60

    private var bitSeconds = 0.0
    private var played: TimeInterval = 0

    mutating func reset() {
        bitSeconds = 0
        played = 0
    }

    /// One look at a playing picture, `seconds` after the previous one.
    mutating func add(bitsPerSecond: Double?, seconds: TimeInterval) {
        guard let bits = bitsPerSecond, bits >= 0, seconds > 0 else { return }
        bitSeconds += bits * seconds
        played += seconds
    }

    func detected(height: Int) -> Bool {
        guard height >= TamixEmptyBroadcast.minHeight, played >= TamixEmptyBroadcast.minPlayed else {
            return false
        }
        return bitSeconds / played <= TamixEmptyBroadcast.maxBitsPerSecond
    }
}
