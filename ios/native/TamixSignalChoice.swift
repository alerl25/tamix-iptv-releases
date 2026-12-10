import Foundation

/// One signal of the live channel on screen (native-player.types.ts,
/// `NativeLiveSignal`). The texts come already translated from the web.
struct TamixSignal: Equatable {
    let id: String
    /// «Señal 2 · FHD».
    let label: String
    /// Where it comes from; may be empty.
    let detail: String
    let active: Bool
}

/// The decisions of the signal picker that need no UIKit (Foundation only,
/// checked in tests/main.swift).
enum TamixSignalRules {
    /// What the web sent, without the entries that cannot be shown or asked
    /// for (no id or no label).
    static func usable(_ signals: [TamixSignal]) -> [TamixSignal] {
        signals.filter {
            !$0.id.trimmingCharacters(in: .whitespaces).isEmpty
                && !$0.label.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    /// The button exists for a live channel with two signals or more.
    static func offers(live: Bool, _ signals: [TamixSignal]) -> Bool {
        live && usable(signals).count >= 2
    }

    /// What picking a row asks of the web: the id of another signal, or nil
    /// (the one already playing, or one the list does not have).
    static func pick(_ id: String, in signals: [TamixSignal]) -> String? {
        guard let signal = usable(signals).first(where: { $0.id == id }), !signal.active else { return nil }
        return signal.id
    }

    /// The second line of a row; nil when there is nothing to say.
    static func detail(_ signal: TamixSignal) -> String? {
        let text = signal.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Why a live signal was given up, for the web (`unavailable.reason`,
    /// the web's `LiveSwitchReason`): it never showed a picture, or it did and
    /// then dropped.
    static func failureReason(everPlayed: Bool) -> String {
        everPlayed ? "cut" : "empty"
    }
}
