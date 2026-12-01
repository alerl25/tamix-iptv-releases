import Foundation

/// How long a live signal may stay still before it is given up on. The same
/// rule as the web's LiveSignalWatchdog and Android's TamixSignalWatchdog
/// (constants and reasons are documented there too). Foundation only.
///
/// With other signals to try (failover) the limits are short: giving up on a
/// signal costs one switch, waiting costs the viewer's evening. Alone, or while
/// reconnecting, slow providers get `patient`.
struct TamixSignalClock {
    /// No picture yet. First frames land in 2-5 s; 7 s leaves margin for a
    /// slow provider (Alejandro, 1-dic-2026: 10 s was too slow). Not measured.
    static let startQuick: TimeInterval = 7
    /// The picture stopped after it had played: over ~1.5 s of a still time the
    /// viewer has noticed. The tick comes once a second, so it fires at 2 s.
    static let stallQuick: TimeInterval = 1.5
    /// When a short limit would be a guess: after too many quick switches in
    /// a row (`TamixSignalFlap`).
    static let steady: TimeInterval = 10
    /// Reconnecting, or a lone signal: slow providers need longer.
    static let patient: TimeInterval = 20

    private(set) var started = false

    /// The connection opens again: no picture yet.
    mutating func reset() { started = false }

    /// The picture moved.
    mutating func moved() { started = true }

    /// The limit for the next look.
    func limit(failover: Bool, attempts: Int, flapAllows: Bool) -> TimeInterval {
        guard failover, attempts == 0 else { return TamixSignalClock.patient }
        guard flapAllows else { return TamixSignalClock.steady }
        return started ? TamixSignalClock.stallQuick : TamixSignalClock.startQuick
    }

    /// A limit shorter than `steady` counts as a quick switch.
    static func isQuick(_ limit: TimeInterval) -> Bool { limit < steady }
}

/// Stops the quick switching from going round in circles. When every signal of
/// a channel cuts in a row it is the viewer's network, not the signals: after
/// `maxSwitches` quick switches within `window` the clock goes back to its
/// steady limit and the player stays on the signal it is on.
struct TamixSignalFlap {
    /// Three hops of a switch (1.5 s of cut, 1.5 s for the provider to release
    /// the account, a few seconds to open) take under 15 s: three inside a
    /// minute is every signal failing at once.
    static let maxSwitches = 3
    static let window: TimeInterval = 60

    private var switches: [TimeInterval] = []

    /// True while another quick switch is justified.
    mutating func allows(_ now: TimeInterval) -> Bool {
        forget(now)
        return switches.count < TamixSignalFlap.maxSwitches
    }

    /// A quick switch was made.
    mutating func record(_ now: TimeInterval) {
        forget(now)
        switches.append(now)
    }

    private mutating func forget(_ now: TimeInterval) {
        switches.removeAll { now - $0 >= TamixSignalFlap.window }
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
