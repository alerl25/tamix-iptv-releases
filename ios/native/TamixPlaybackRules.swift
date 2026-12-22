import Foundation

/// Why a stream stopped. VLC only says "error", so the HTTP status and the
/// connection failures come from its log (see TamixVlcLog).
enum TamixStreamFailure {
    /// The connection dropped, timed out or the live stream just ended.
    case network
    /// The provider's server failed (5xx).
    case server
    /// Another device (or the previous channel) still holds the connection.
    case accountBusy
    /// The account may not watch this: expired, wrong or not included.
    case account
    /// The channel itself is down (404).
    case channel
    /// The provider answers and there is nothing to watch: its filler, or a
    /// server that takes no connections (live channels only).
    case offAir
    case unknown

    /// Same table as Android's TamixStreamFailure.
    static func classify(httpStatus: Int, connectionFailed: Bool) -> TamixStreamFailure {
        switch httpStatus {
        case 0: return connectionFailed ? .network : .unknown
        case 401, 402, 403: return .account
        // Panels answer these while the line's only connection is taken.
        case 406, 423, 429, 456, 458, 509: return .accountBusy
        case 408: return .network
        case 500..<600: return .server
        default: return .channel
        }
    }

    /// Another signal of the channel is worth trying at once. A refused or busy
    /// account is often the previous connection still counted: those wait.
    var signalMayBeDown: Bool {
        self == .network || self == .server || self == .channel || self == .offAir
    }

    /// The kind the web understands (`NativePlayerErrorKind`).
    var kind: String { self == .unknown ? "unknown" : "network" }
}

/// How long to wait before each new attempt, and when to give up: the waits
/// grow so a provider that is down is not hammered, and an account that is
/// still releasing its only connection gets time to do it.
struct TamixReconnectPolicy {
    private(set) var attempts = 0

    /// Seconds before the next attempt; nil to give up. `played`: it showed a
    /// picture in this viewing.
    mutating func nextDelay(_ failure: TamixStreamFailure, live: Bool, played: Bool) -> TimeInterval? {
        let delays = TamixReconnectPolicy.delays(failure, live: live, played: played)
        guard attempts < delays.count else { return nil }
        attempts += 1
        return delays[attempts - 1]
    }

    func maxAttempts(_ failure: TamixStreamFailure, live: Bool, played: Bool) -> Int {
        TamixReconnectPolicy.delays(failure, live: live, played: played).count
    }

    /// Playback has been stable for a while, or the viewer asked again.
    mutating func reset() { attempts = 0 }

    private static func delays(_ failure: TamixStreamFailure, live: Bool, played: Bool) -> [TimeInterval] {
        switch failure {
        case .network, .server:
            guard live else { return [1.5, 3] }
            // A channel that was playing comes back; one that never showed a
            // picture gets a second chance and then the reason on screen.
            return played ? [1, 2, 4, 8, 15, 20, 30, 30] : [2]
        case .accountBusy: return live ? [3, 6, 10, 15] : [3, 6]
        // A 403 right after a zap is often the previous connection still counted.
        case .account: return live ? [3, 8] : []
        case .channel: return live && played ? [1.5, 4] : []
        case .offAir: return []
        case .unknown: return live ? [1, 3] : []
        }
    }
}

/// Which channel the viewer is heading to: bursts of swipes move a target
/// without opening anything.
struct TamixZapper {
    private(set) var window = TamixChannelWindow(nil)
    private var current = 0
    private var target: Int?

    var hasTarget: Bool { target != nil }

    /// New list from the web. A target the viewer is still choosing survives.
    mutating func setWindow(_ next: TamixChannelWindow) {
        window = next
        current = next.current
        if let chosen = target, chosen >= next.total { target = nil }
    }

    /// Moves the target; wraps at both ends. Nil without a list.
    mutating func step(_ delta: Int) -> Int? {
        guard window.canZap else { return nil }
        let moved = ((target ?? current) + delta) % window.total
        let index = moved < 0 ? moved + window.total : moved
        target = index
        return index
    }

    /// The target becomes the current channel.
    mutating func commit() -> Int? {
        guard let chosen = target else { return nil }
        current = chosen
        target = nil
        return chosen
    }

    mutating func cancel() { target = nil }

    /// A zap that did not happen: back to the channel that was playing.
    mutating func revert() {
        target = nil
        current = window.current
    }
}

/// Double taps pile up and only the final position is asked: every seek is a
/// new request to a provider that admits one connection.
struct TamixSeekAccumulator {
    static let stepMs: Int64 = 10_000
    // Never land on the very end: it would finish the film.
    private static let endMarginMs: Int64 = 2_000
    private var target: Int64?

    var pending: Bool { target != nil }

    /// Returns the position it would land on. A duration of 0 or less is unknown.
    mutating func press(_ direction: Int, positionMs: Int64, durationMs: Int64) -> Int64 {
        var next = (target ?? positionMs) + Int64(direction) * TamixSeekAccumulator.stepMs
        if durationMs > 0 { next = min(next, max(0, durationMs - TamixSeekAccumulator.endMarginMs)) }
        next = max(0, next)
        target = next
        return next
    }

    mutating func commit() -> Int64? {
        let result = target
        target = nil
        return result
    }
}
