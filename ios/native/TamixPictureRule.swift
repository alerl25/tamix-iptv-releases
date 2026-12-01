import Foundation

/// «Entera», «Ampliada, sin bandas» and «Estirada». The raw values are what
/// UserDefaults keeps, the same words as Android's SharedPreferences.
enum TamixPicture: String, CaseIterable {
    case fit, zoom, fill
}

/// Which picture a stream gets. Foundation only, so it can be tested apart; it
/// is Android's TamixPictureRule.java line for line (same limits, same cases,
/// tested there in TamixPictureRuleTest).
///
/// - A remembered «Entera» or «Estirada» is kept as it is.
/// - A remembered «Ampliada» zooms whenever that crops at most `maxCrop` of the
///   picture; past that (a 4:3 channel after a 16:9 one) it shows it whole.
/// - Nothing remembered: zoom only on a phone in landscape whose screen is
///   wider than the video (a 16:9 channel on a ~19.5:9 iPhone) and only up to
///   `maxCrop`. Never on an iPad, never in portrait, never while the shape of
///   the video is unknown.
enum TamixPictureRule {
    /// At most this share of the picture may be cut away by zooming.
    static let maxCrop = 0.22
    /// Shapes closer than 1 % look the same: zooming would change nothing.
    static let sameShape = 1.01

    /// `screenRatio`, `videoRatio`: width / height, 0 while unknown.
    static func decide(
        stored: TamixPicture?, tablet: Bool, screenRatio: Double, videoRatio: Double
    ) -> TamixPicture {
        guard let stored = stored else {
            return !tablet && removesSideBars(screenRatio, videoRatio) ? .zoom : .fit
        }
        switch stored {
        case .fit, .fill:
            return stored
        case .zoom:
            return screenRatio > 1 && videoRatio > 0 && crop(screenRatio, videoRatio) <= maxCrop ? .zoom : .fit
        }
    }

    /// Landscape, a screen wider than the video and a reasonable crop.
    static func removesSideBars(_ screenRatio: Double, _ videoRatio: Double) -> Bool {
        screenRatio > 1
            && videoRatio > 0
            && screenRatio > videoRatio * sameShape
            && crop(screenRatio, videoRatio) <= maxCrop
    }

    /// Share of the picture that zooming to the screen's shape cuts away.
    static func crop(_ screenRatio: Double, _ videoRatio: Double) -> Double {
        guard screenRatio > 0, videoRatio > 0 else { return 0 }
        return 1 - min(screenRatio, videoRatio) / max(screenRatio, videoRatio)
    }
}
