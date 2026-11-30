import UIKit

/// Builds the rows of the options panel from what the stream really has.
final class TamixTrackOptions {
    private static let speeds: [Float] = [0.75, 1, 1.25, 1.5, 2]

    private let engine = TamixVlcEngine.shared
    private let stream: TamixStream
    /// Kept from one channel to the next.
    private(set) var picture = TamixPicture.fit

    init(stream: TamixStream) {
        self.stream = stream
    }

    /// After a rotation or a new stream: the shapes depend on the screen.
    func applyPicture(screen: CGSize) {
        engine.setPicture(picture, screen: screen)
    }

    /// `onChange` runs after each choice so the panel can be rebuilt.
    func sections(live: Bool, screen: CGSize, onChange: @escaping () -> Void) -> [TamixOptionsPanel.Section] {
        var result = [
            TamixOptionsPanel.Section(title: TamixPlayerText.audio, options: audio(onChange)),
            TamixOptionsPanel.Section(title: TamixPlayerText.subtitles, options: subtitles(onChange)),
            TamixOptionsPanel.Section(title: TamixPlayerText.picture, options: pictures(screen, onChange)),
        ]
        if !live {
            result.append(TamixOptionsPanel.Section(title: TamixPlayerText.speed, options: speeds(onChange)))
        }
        return result
    }

    private func audio(_ onChange: @escaping () -> Void) -> [TamixOptionsPanel.Option] {
        let current = engine.audioTrack
        return engine.audioTracks.enumerated().map { position, track in
            TamixOptionsPanel.Option(
                label: TamixTrackOptions.label(track, position), chosen: track.id == current
            ) { [weak self] in
                self?.stream.choose(audio: track.id)
                onChange()
            }
        }
    }

    private func subtitles(_ onChange: @escaping () -> Void) -> [TamixOptionsPanel.Option] {
        let tracks = engine.subtitleTracks
        guard !tracks.isEmpty else { return [] }
        let current = engine.subtitleTrack
        let off = TamixOptionsPanel.Option(label: TamixPlayerText.subtitlesOff, chosen: current < 0) { [weak self] in
            self?.stream.choose(subtitle: -1)
            onChange()
        }
        return [off] + tracks.enumerated().map { position, track in
            TamixOptionsPanel.Option(
                label: TamixTrackOptions.label(track, position), chosen: track.id == current
            ) { [weak self] in
                self?.stream.choose(subtitle: track.id)
                onChange()
            }
        }
    }

    private func pictures(_ screen: CGSize, _ onChange: @escaping () -> Void) -> [TamixOptionsPanel.Option] {
        TamixPicture.allCases.map { mode in
            TamixOptionsPanel.Option(label: TamixTrackOptions.label(mode), chosen: mode == picture) { [weak self] in
                self?.picture = mode
                self?.applyPicture(screen: screen)
                onChange()
            }
        }
    }

    private func speeds(_ onChange: @escaping () -> Void) -> [TamixOptionsPanel.Option] {
        let current = engine.rate
        return TamixTrackOptions.speeds.map { speed in
            TamixOptionsPanel.Option(
                label: TamixTrackOptions.label(speed), chosen: abs(current - speed) < 0.01
            ) { [weak self] in
                self?.engine.rate = speed
                onChange()
            }
        }
    }

    private static func label(_ track: TamixTrack, _ position: Int) -> String {
        let name = track.name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? TamixPlayerText.track(position + 1) : name
    }

    private static func label(_ mode: TamixPicture) -> String {
        switch mode {
        case .fit: return TamixPlayerText.pictureFit
        case .zoom: return TamixPlayerText.pictureZoom
        case .fill: return TamixPlayerText.pictureFill
        }
    }

    private static func label(_ speed: Float) -> String {
        speed * 10 == (speed * 10).rounded() ? String(format: "%.1fx", speed) : String(format: "%.2fx", speed)
    }
}
