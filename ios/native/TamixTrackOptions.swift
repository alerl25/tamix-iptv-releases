import UIKit

/// Builds the rows of the options panel from what the stream really has.
final class TamixTrackOptions {
    private static let speeds: [Float] = [0.75, 1, 1.25, 1.5, 2]
    /// Same words as Android's SharedPreferences: fit, zoom or fill.
    private static let pictureKey = "tamix.player.picture"

    private let engine = TamixVlcEngine.shared
    private let stream: TamixStream
    /// On screen now: the viewer's remembered choice, or what TamixPictureRule
    /// decides for each stream from the shape of its video.
    private(set) var picture = TamixPicture.fit
    /// The engine's stream on which the viewer chose: nothing automatic on it.
    private var chosenOnStream = -1
    private var screen = CGSize.zero
    private var appliedPicture: TamixPicture?
    private var appliedScreen = CGSize.zero

    init(stream: TamixStream) {
        self.stream = stream
        engine.onVideoRatio = { [weak self] _ in
            // A new stream: VLC gets the setting again even if it is the same.
            self?.appliedPicture = nil
            self?.decide()
        }
    }

    var filled: Bool { picture != .fit }

    /// After a layout or a rotation: the shapes depend on the screen. Decides
    /// again only when the screen's size changes.
    func applyPicture(screen size: CGSize) {
        guard size != screen else {
            apply()
            return
        }
        screen = size
        decide()
    }

    /// The viewer's choice (options, button or pinch): shown and remembered.
    func choose(_ mode: TamixPicture, screen size: CGSize) {
        UserDefaults.standard.set(mode.rawValue, forKey: TamixTrackOptions.pictureKey)
        chosenOnStream = engine.streams
        picture = mode
        if size.width > 0, size.height > 0 { screen = size }
        apply()
    }

    private func decide() {
        if chosenOnStream != engine.streams {
            let stored = UserDefaults.standard.string(forKey: TamixTrackOptions.pictureKey)
                .flatMap { TamixPicture(rawValue: $0) }
            picture = TamixPictureRule.decide(
                stored: stored,
                tablet: UIDevice.current.userInterfaceIdiom != .phone,
                screenRatio: screen.height > 0 ? Double(screen.width / screen.height) : 0,
                // Until this stream's is known, the last one's: most channels share it.
                videoRatio: engine.lastVideoRatio
            )
        }
        apply()
    }

    /// iOS crops to the screen's shape: never with a size not yet laid out.
    private func apply() {
        guard screen.width > 0, screen.height > 0,
              appliedPicture != picture || appliedScreen != screen else { return }
        appliedPicture = picture
        appliedScreen = screen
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
                self?.choose(mode, screen: screen)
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
