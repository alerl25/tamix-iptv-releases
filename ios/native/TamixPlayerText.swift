import Foundation

/// The words of the native player: Spanish, or English on an English iPhone
/// (the same two languages and texts as Android's). Never an address nor a
/// credential.
enum TamixPlayerText {
    private static let english = (Locale.preferredLanguages.first ?? "es").lowercased().hasPrefix("en")

    private static func pick(_ spanish: String, _ other: String) -> String { english ? other : spanish }

    static let locale = Locale(identifier: english ? "en" : "es")
    static let live = pick("EN DIRECTO", "LIVE")
    static let livePaused = pick("El directo está parado.", "Live playback is stopped.")
    static let channelPrevious = pick("Canal anterior", "Previous channel")
    static let channelNext = pick("Canal siguiente", "Next channel")
    static let switching = pick("Cambiando a otra señal…", "Switching to another signal…")
    static let zapFailed = pick("No se ha podido cambiar de canal", "The channel could not be changed")
    static let options = pick("Audio, subtítulos e imagen", "Audio, subtitles and picture")
    static let audio = pick("Audio", "Audio")
    static let subtitles = pick("Subtítulos", "Subtitles")
    static let subtitlesOff = pick("Sin subtítulos", "No subtitles")
    static let picture = pick("Imagen", "Picture")
    static let pictureFit = pick("Entera", "Whole picture")
    static let pictureZoom = pick("Ampliada, sin bandas", "Zoomed, no bars")
    static let pictureFill = pick("Estirada", "Stretched")
    static let pip = pick("Imagen en imagen", "Picture in Picture")
    static let pipFailed = pick(
        "No se ha podido abrir la imagen en imagen", "Picture in Picture could not be opened")
    static let resize = pick("Ajustar o llenar la pantalla", "Fit or fill the screen")
    static let fillScreen = pick("Llenar la pantalla", "Fill the screen")
    static let wholePicture = pick("Imagen completa", "Whole picture")
    static let speed = pick("Velocidad", "Speed")
    static let close = pick("Cerrar", "Close")
    static let play = pick("Reproducir", "Play")
    static let pause = pick("Pausa", "Pause")
    static let back10 = pick("Atrás 10 segundos", "Back 10 seconds")
    static let forward10 = pick("Adelante 10 segundos", "Forward 10 seconds")
    static let position = pick("Posición", "Position")
    static let hint = pick("Toca la pantalla para reintentar", "Tap the screen to try again")

    static func next(_ line: String) -> String { pick("Después: ", "Next: ") + line }

    static func track(_ number: Int) -> String { pick("Pista ", "Track ") + String(number) }

    static func reconnecting(_ attempt: Int, _ attempts: Int) -> String {
        english ? "Reconnecting… (\(attempt) of \(attempts))" : "Reconectando… (\(attempt) de \(attempts))"
    }

    static func reason(_ failure: TamixStreamFailure, httpStatus: Int) -> String {
        let text: String
        switch failure {
        case .server:
            text = pick("El servidor del proveedor no responde.", "The provider's server does not answer.")
        case .accountBusy:
            text = pick(
                "Tu cuenta ya se está usando en otro aparato. Ciérrala allí y vuelve a intentarlo.",
                "Your account is already in use on another device. Close it there and try again."
            )
        case .account:
            text = pick(
                "El proveedor rechaza la cuenta: puede haber caducado, estar en uso o no incluir este canal.",
                "The provider rejects the account: it may have expired, be in use or not include this channel."
            )
        case .channel, .offAir:
            text = pick("Este canal no está emitiendo ahora.", "This channel is not broadcasting now.")
        case .network, .unknown:
            text = pick("Se ha cortado la conexión con el canal.", "The connection to the channel was lost.")
        }
        return httpStatus > 0 ? "\(text) (Error \(httpStatus))" : text
    }

    static func clock(_ ms: Int64) -> String {
        let total = Int(max(0, ms) / 1000)
        let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
