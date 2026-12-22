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
    /// Pictures VLC has decoded (nil when it does not say), and whether the
    /// stream announces a picture at all: a radio is only sound.
    var decoded: Int64? = nil
    var hasVideo = false
    /// Telemetry only (totals of the connection, nil when VLC does not say):
    /// pictures lost, corrupted data packets, discontinuities.
    var lost: Int64? = nil
    var corrupted: Int64? = nil
    var discontinuities: Int64? = nil
}

/// What one look at a live stream decides.
enum TamixLiveVerdict: Equatable {
    /// Nothing to do (also: it is moving, or VLC is filling its cache).
    case wait
    /// The stream has stopped for good (`TamixLiveRecovery.dropped`).
    case dropped
}

/// How a live stream came to its end.
enum TamixLiveEnd: Equatable {
    /// `look` found it stopped.
    case still
    /// VLC finished it: the provider closed, or a piece of the list failed.
    case closed
    /// The provider answered with this HTTP status.
    case refused(Int)
}

/// What to do about a stream that has stopped for good.
enum TamixLiveStep: Equatable {
    /// The SAME signal again, after this many seconds.
    case reload(after: TimeInterval)
    /// The signal is given up: another one if the web has it, else the slow
    /// retries of TamixReconnectPolicy.
    case giveUp
    /// The channel is not broadcasting: another signal, or say so. Trying the
    /// same one again would only be a loop.
    case offAir
}

/// Who answers a signal that is given up.
enum TamixLiveEscalation: Equatable {
    /// The web may have another signal of the channel: tell it.
    case askWeb
    /// Alone (or the web was already asked): the slow retries and, in the end,
    /// the failure on screen.
    case retryAlone
}

/// What the antifreeze counted in one viewing (log and `closed` event; no UI).
struct TamixAntifreezeStats: Equatable {
    /// Stops of the picture after it had played, and how long they lasted.
    var stalls = 0
    var stalledSeconds: TimeInterval = 0
    /// Reloads of the same signal and signals given up.
    var reloads = 0
    var switches = 0
    /// What VLC counted wrong on the way (sums over the reloads of a viewing;
    /// libvlc may leave the last two at 0 outside stream output).
    var lostPictures = 0
    var corruptedPackets = 0
    var discontinuities = 0

    var stalledMs: Double { stalledSeconds * 1000 }
}

/// The antifreeze of a live stream: what to do, and when, when the picture
/// stops. Foundation only: tests/main.swift runs it without a Mac project.
///
/// The cushion is VLC's (TamixLiveFormat.options) and this only steps in when
/// it has run out (22-dic-2026). There is ONE player and a reload throws away
/// whatever VLC still holds, so reloading "just in case" IS the cut: up to
/// 0.40.14 a silence of 5 s was a reload, and providers are silent for 9-11 s
/// of every 10 while the picture goes on.
///
///   - The picture moves, or VLC's counters are only blind
///     (TamixLiveFormat.blindSeconds): nothing, ever.
///   - It has stopped: VLC gets time to fill its cache (`listStop`, or the
///     provider's silence over `silence`; `longestStop` at most). Then the
///     SAME signal again.
///   - VLC says it ended: that comes after its last picture, so the same
///     signal again at once. `reloadWaits.count` times; the budget comes back
///     after `sustained` of playing.
///   - Sound over black (`soundOnly`): the signal is given up as well.
///   - No picture at all in `startAfter`: the signal is given up, without
///     reloading the same one.
///
/// Whether the channel is on the air at all is looked at before VLC opens it
/// (TamixSignalProbe): VLC alone takes 25 s to give up on a dead server and
/// plays a filler to its end.
struct TamixLiveRecovery {
    /// No picture yet and nothing arriving.
    static let startAfter: TimeInterval = 10
    /// No picture yet but bytes keep coming (a slow network).
    static let startPatience: TimeInterval = 20
    /// Lists: a picture stopped this long. After 20 s of a frozen list VLC
    /// comes back by itself in under 2 s.
    static let listStop: TimeInterval = 6
    /// One connection: the provider silent this long, with the cache empty.
    /// The longest silence of a healthy channel was 10.8 s.
    static let silence: TimeInterval = 12
    /// One connection: how much before its cache runs out a dead one is left
    /// (measured: the picture lasts 6.4 s after the counters stand still).
    static let lastSecond: TimeInterval = 1
    /// Stopped with data trickling in: the most VLC gets to come back.
    static let longestStop: TimeInterval = 25
    /// The time goes on (the sound) and the picture does not.
    static let frozenPicture: TimeInterval = 5
    /// Sound without a single decoded picture, in a stream that announces one:
    /// a copy this phone cannot show (its codec, or scrambled). VLC goes on
    /// with the sound over black and never complains. Longer than the counters
    /// of one connection can be blind, and than a wait for a key frame.
    static let soundOnly: TimeInterval = 8
    /// Waits before each reload of the same signal. The first one has the
    /// picture already stopped: it does not wait.
    static let reloadWaits: [TimeInterval] = [0, 1, 3]
    /// Playing this long without a stop gives the budget back.
    static let sustained: TimeInterval = 30
    /// A still time over this counts as a stop.
    static let noticed: TimeInterval = 1.5
    /// A longer gap between two looks means the screen was away: start over.
    static let awayGap: TimeInterval = 5
    /// A stream that lasts less than this, sent whole in its first seconds
    /// (`fillerBurst`), is the provider's filler and not a channel.
    static let fillerSeconds: TimeInterval = 60
    static let fillerBurst: TimeInterval = 5
    /// Read VLC's lost pictures / corrupted packets / discontinuities (telemetry).
    static let faultCounters = true

    let format: TamixLiveFormat
    /// Reloads spent since the budget was last full.
    private(set) var reloads = 0
    private(set) var stats = TamixAntifreezeStats()
    /// Something played in this viewing (survives reloads).
    private(set) var playedOnce = false
    private var lastLost: Int64?
    private var lastCorrupted: Int64?
    private var lastDiscontinuities: Int64?

    private var openedAt: TimeInterval = 0
    private var lookedAt: TimeInterval?
    /// Last time bytes arrived from the provider.
    private var dataAt: TimeInterval = 0
    /// Last time VLC's time or its pictures moved, and only its pictures.
    private var aliveAt: TimeInterval = 0
    private var videoAt: TimeInterval = 0
    private var position: Int64 = -1
    private var frames: Int64?
    private var bytes: Int64?
    /// This connection has shown something.
    private var started = false
    /// Pictures have been seen moving on this connection.
    private var videoSeen = false
    private var healthySince: TimeInterval?
    private var stallSince: TimeInterval?
    private var refilled = false
    private var startedAt: TimeInterval = 0
    /// The signal was only sound over black (`soundOnly`): it never played.
    private(set) var pictureless = false

    init(format: TamixLiveFormat = .hls) {
        self.format = format
    }

    /// A signal that is given up belongs to the web when it may have another.
    static func escalation(failover: Bool, alreadyAsked: Bool) -> TamixLiveEscalation {
        failover && !alreadyAsked ? .askWeb : .retryAlone
    }

    /// The first reload of a stream that was playing: the address worked a
    /// moment ago, so it opens at once instead of being looked at first.
    var reopensAtOnce: Bool { playedOnce && reloads == 1 }

    /// A connection opens (or opens again): no picture yet.
    mutating func opened(_ now: TimeInterval) {
        openedAt = now
        lookedAt = nil
        aliveAt = now
        videoAt = now
        dataAt = now
        position = -1
        frames = nil
        bytes = nil
        started = false
        videoSeen = false
        healthySince = nil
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

    /// The viewing ends: a stop still open is closed.
    mutating func finish(_ now: TimeInterval) {
        endStall(now)
    }

    /// Whether the picture is going, as far as VLC lets it be known: its
    /// counters standing still is not a stop until the blind time is over.
    func isMoving(_ now: TimeInterval) -> Bool {
        started && stopped(now) < TamixLiveRecovery.noticed
    }

    /// The sound goes on over a picture that does not: VLC is publishing its
    /// counters, so nothing is blind. (Both move in the same look when all is
    /// well; one look apart is only the timing of VLC's thread.)
    private var pictureFrozen: Bool {
        videoSeen && aliveAt - videoAt >= TamixLiveRecovery.noticed
    }

    /// Seconds the picture has been stopped (0 while it may still be moving).
    private func stopped(_ now: TimeInterval) -> TimeInterval {
        pictureFrozen ? now - videoAt : max(0, now - aliveAt - format.blindSeconds)
    }

    /// One look at the stream. Call it once a second while it is open.
    mutating func look(_ sample: TamixLiveSample) -> TamixLiveVerdict {
        let now = sample.now
        let away = lookedAt.map { now - $0 > TamixLiveRecovery.awayGap } ?? false
        lookedAt = now
        let positionMoved = sample.positionMs >= 0 && sample.positionMs != position
        let framesMoved = frames != nil && sample.frames != nil && sample.frames != frames
        let bytesMoved = bytes != nil && sample.bytes != nil && sample.bytes != bytes
        if sample.positionMs >= 0 { position = sample.positionMs }
        frames = sample.frames
        bytes = sample.bytes
        stats.lostPictures += TamixLiveRecovery.growth(sample.lost, &lastLost)
        stats.corruptedPackets += TamixLiveRecovery.growth(sample.corrupted, &lastCorrupted)
        stats.discontinuities += TamixLiveRecovery.growth(sample.discontinuities, &lastDiscontinuities)
        if framesMoved { videoSeen = true }
        if away {
            // The screen was off: nothing is known about the gap.
            aliveAt = now
            videoAt = now
            dataAt = now
            healthySince = nil
            return .wait
        }
        if bytesMoved { dataAt = now }
        if positionMoved || framesMoved {
            aliveAt = now
            if !started { startedAt = now }
            started = true
            playedOnce = true
        }
        if positionMoved, sample.hasVideo, sample.decoded == 0, !videoSeen,
           now - startedAt >= TamixLiveRecovery.soundOnly {
            pictureless = true
            return .dropped
        }
        if framesMoved { videoAt = now }

        guard started else {
            let waited = now - max(openedAt, dataAt)
            return waited >= TamixLiveRecovery.startAfter
                || now - openedAt >= TamixLiveRecovery.startPatience ? .dropped : .wait
        }
        if format == .ts, !pictureFrozen, now - dataAt >= TamixLiveRecovery.silence,
           now - aliveAt >= format.blindSeconds - TamixLiveRecovery.lastSecond {
            // The connection is dead and the picture is at its last second:
            // the new one repeats more than that, so waiting only adds a stop.
            return .dropped
        }
        let still = stopped(now)
        guard still >= TamixLiveRecovery.noticed else {
            endStall(now)
            if let since = healthySince {
                if now - since >= TamixLiveRecovery.sustained {
                    reloads = 0
                    refilled = true
                    healthySince = now
                }
            } else {
                healthySince = now
            }
            return .wait
        }
        healthySince = nil
        beginStall(now - still)
        if still >= TamixLiveRecovery.longestStop { return .dropped }
        if pictureFrozen {
            return still >= TamixLiveRecovery.frozenPicture ? .dropped : .wait
        }
        switch format {
        case .hls: return still >= TamixLiveRecovery.listStop ? .dropped : .wait
        case .ts: return now - dataAt >= TamixLiveRecovery.silence ? .dropped : .wait
        }
    }

    /// The stream stopped for good.
    mutating func dropped(_ now: TimeInterval, _ end: TamixLiveEnd = .still) -> TamixLiveStep {
        if case .refused(let status) = end, !TamixLiveRecovery.mayPass(status) || !playedOnce {
            // The same address will say it again.
            stats.switches += 1
            return .giveUp
        }
        if end == .closed, format == .ts, now - openedAt < TamixLiveRecovery.fillerSeconds,
           bytes != nil, dataAt - openedAt < TamixLiveRecovery.fillerBurst {
            stats.switches += 1
            return .offAir
        }
        if pictureless {
            // The same copy would be as black again, in its other format too:
            // nothing to watch, so it is told like a channel off the air.
            stats.switches += 1
            return .offAir
        }
        if playedOnce { beginStall(now) }
        guard playedOnce, reloads < TamixLiveRecovery.reloadWaits.count else {
            stats.switches += 1
            return .giveUp
        }
        reloads += 1
        stats.reloads += 1
        return .reload(after: TamixLiveRecovery.reloadWaits[reloads - 1])
    }

    /// A refusal a channel that was playing may come back from: the provider
    /// is restarting (5xx) or asks to wait.
    private static func mayPass(_ status: Int) -> Bool {
        status == 408 || status == 429 || (500..<600).contains(status)
    }

    /// How much a VLC counter grew since the last look (counters belong to one
    /// connection; a smaller value starts over). Unknown counts nothing.
    private static func growth(_ now: Int64?, _ last: inout Int64?) -> Int {
        defer { last = now }
        guard let value = now, let before = last, value >= before else { return 0 }
        return Int(value - before)
    }

    private mutating func beginStall(_ since: TimeInterval) {
        guard stallSince == nil else { return }
        stallSince = since
        stats.stalls += 1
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
