import Foundation

/// How the picture of the open stream reaches the screen.
enum TamixRender: Equatable {
    /// VLC draws in the player's view (the default: what Tamix always did).
    case normal
    /// VLC hands its pictures to the app, which shows them in a layer that
    /// iOS can move to a Picture in Picture window (TamixPipController).
    case pip
}

/// The decisions of Picture in Picture that need no UIKit, AVKit nor VLC
/// (Foundation only, checked in tests/main.swift).
enum TamixPipRules {
    /// The widest picture handed to the PiP layer. A PiP window is a few
    /// hundred points wide: more would only cost the phone CPU and battery.
    static let maxWidth = 1280
    /// Used until VLC tells the size of the source.
    static let unknownRatio = 16.0 / 9.0
    static let minSide = 16

    /// The size VLC is asked to deliver: the source one, never larger than
    /// `maxWidth`, keeping its shape, with even sides (the converter wants it).
    static func targetSize(sourceWidth: Int, sourceHeight: Int, maxWidth: Int = TamixPipRules.maxWidth)
        -> (width: Int, height: Int)
    {
        var width = sourceWidth
        var height = sourceHeight
        if width <= 0 || height <= 0 {
            width = maxWidth
            height = Int((Double(maxWidth) / unknownRatio).rounded())
        } else if width > maxWidth {
            height = Int((Double(height) * Double(maxWidth) / Double(width)).rounded())
            width = maxWidth
        }
        return (even(width), even(height))
    }

    private static func even(_ value: Int) -> Int {
        max(minSide, value - value % 2)
    }

    /// The pictures the antifreeze sees. In the PiP mode they are the ones the
    /// app was handed (VLC's own counter may stay still when its picture goes
    /// to a callback); in the normal mode, VLC's.
    static func frames(render: TamixRender, vlc: Int64?, delivered: Int64) -> Int64? {
        render == .pip ? delivered : vlc
    }

    /// What the buttons of the PiP window ask of the player.
    enum Playback: Equatable {
        case none
        /// A film plays again / pauses.
        case resume
        case pause
        /// A live channel has no pause: «pause» closes its connection (as an
        /// interruption of the sound does) and «play» opens it again.
        case stopLive
        case restartLive
    }

    static func playback(setPlaying: Bool, live: Bool, active: Bool) -> Playback {
        if live {
            if setPlaying { return active ? .none : .restartLive }
            return active ? .stopLive : .none
        }
        return setPlaying ? .resume : .pause
    }

    /// Where a skip of the PiP window lands (a film), clamped inside it.
    static func skipTarget(positionMs: Int64, durationMs: Int64, deltaMs: Int64) -> Int64 {
        let wanted = positionMs + deltaMs
        guard durationMs > 0 else { return max(0, wanted) }
        return min(max(0, wanted), max(0, durationMs - 2000))
    }

    /// The button is offered when iOS allows PiP and the bridge to VLC exists.
    static func shouldOffer(systemSupported: Bool, bridgeAvailable: Bool) -> Bool {
        systemSupported && bridgeAvailable
    }

    /// Going to another app: PiP is tried only if the pictures already come
    /// to the app (the viewer pressed the button before) and something plays.
    static func shouldStartOnLeave(render: TamixRender, playing: Bool, alreadyActive: Bool) -> Bool {
        render == .pip && playing && !alreadyActive
    }

    /// The app goes to the background: the stream is kept only if PiP shows it.
    static func closesInBackground(pipActive: Bool) -> Bool {
        !pipActive
    }

    /// How a PiP window ends.
    enum Exit: Equatable {
        /// The viewer tapped it to come back: the normal mode again.
        case restore
        /// The viewer closed it (or iOS did): the player closes too.
        case closed
    }

    static func exit(restoreAsked: Bool) -> Exit {
        restoreAsked ? .restore : .closed
    }
}
