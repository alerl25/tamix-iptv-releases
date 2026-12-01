import Foundation
import MobileVLCKit
import UIKit

protocol TamixVlcEngineOwner: AnyObject {
    func engineTime(_ ms: Int64)
    func enginePlayingChanged()
    func engineEnded()
    func engineFailed(httpStatus: Int, connectionFailed: Bool)
}

struct TamixTrack {
    let id: Int32
    let name: String
}

/// The app's only VLC player. VLCKit 3.6 stops asynchronously, but one player
/// closes its old connection completely before opening the next (libvlc's
/// worker thread): two players would overlap, and the account admits one
/// connection. It is never released: VLCKit asserts it has stopped first.
///
/// Main thread only. VLCKit delivers its events there too, asynchronously.
final class TamixVlcEngine: NSObject, VLCMediaPlayerDelegate {
    static let shared = TamixVlcEngine()

    /// What the player screen on display adopts. VLC hangs a tap recogniser of
    /// its own (for DVD menus) on the view AROUND the one it draws in, where it
    /// took every tap from the player's: no controls and no way out while the
    /// picture moved. That view is this one, which no touch ever reaches.
    let surface = UIView()
    /// Where VLC draws.
    private let canvas = UIView()
    weak var owner: TamixVlcEngineOwner?
    private(set) var isOpen = false
    /// Goes up with every stream opened.
    private(set) var streams = 0
    /// Width / height of the last video whose size VLC told (0: none yet).
    private(set) var lastVideoRatio: Double = 0
    /// Once per stream, when the size of its video is first known.
    var onVideoRatio: ((Double) -> Void)?
    private var ratioKnown = false

    private let player = VLCMediaPlayer()
    private let log = TamixVlcLog()
    private var media: VLCMedia?
    private var generation = 0
    /// False while events of the previous stream may still be queued.
    private var armed = false

    override private init() {
        super.init()
        surface.backgroundColor = .black
        surface.isUserInteractionEnabled = false
        canvas.frame = surface.bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.addSubview(canvas)
        // Errors only, and into memory: VLC's messages can hold the address.
        let library = player.libraryInstance
        library.debugLoggingTarget = log
        library.debugLoggingLevel = 0
        player.delegate = self
        player.drawable = canvas
    }

    func open(_ request: TamixPlayRequest, atMs: Int64) {
        disarm()
        player.stop()
        let next = makeMedia(request, atMs: atMs)
        media = next
        player.media = next
        log.reset()
        streams += 1
        ratioKnown = false
        // Whatever the old stream left in the main queue runs before this.
        let mine = generation
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.generation == mine else { return }
            self.armed = true
        }
        isOpen = true
        player.play()
    }

    /// Closes the connection.
    func close() {
        disarm()
        media = nil
        guard isOpen else { return }
        isOpen = false
        player.stop()
    }

    private func disarm() {
        generation += 1
        armed = false
    }

    /// VLC only lets a stream set these two headers; it has no Origin.
    private func makeMedia(_ request: TamixPlayRequest, atMs: Int64) -> VLCMedia {
        let media = VLCMedia(url: request.url)
        if let agent = request.userAgent, !agent.isEmpty {
            media.addOption(":http-user-agent=\(agent)")
        }
        if let referer = request.headers.first(where: { $0.key.lowercased() == "referer" })?.value {
            media.addOption(":http-referrer=\(referer)")
        }
        // A steadier start on live channels, a quicker one on films.
        media.addOption(":network-caching=\(request.isLive ? 2000 : 1200)")
        media.addOption(":http-reconnect")
        if atMs >= 1000 {
            media.addOption(":start-time=\(atMs / 1000)")
        }
        return media
    }

    // MARK: - Playing

    var isPlaying: Bool { isOpen && player.isPlaying }

    func play() {
        if isOpen { player.play() }
    }

    func pause() {
        if isOpen { player.pause() }
    }

    func seek(_ ms: Int64) {
        if isOpen { player.time = VLCTime(int: Int32(clamping: ms)) }
    }

    /// 0 while unknown.
    var lengthMs: Int64 {
        guard let media = media else { return 0 }
        return max(0, Int64(media.length.intValue))
    }

    var rate: Float {
        get { player.rate }
        set { player.rate = newValue }
    }

    // MARK: - Tracks and picture

    var audioTracks: [TamixTrack] {
        TamixVlcEngine.tracks(player.audioTrackIndexes, player.audioTrackNames)
    }

    var subtitleTracks: [TamixTrack] {
        TamixVlcEngine.tracks(player.videoSubTitlesIndexes, player.videoSubTitlesNames)
    }

    var audioTrack: Int32 {
        get { player.currentAudioTrackIndex }
        set { player.currentAudioTrackIndex = newValue }
    }

    /// -1: none.
    var subtitleTrack: Int32 {
        get { player.currentVideoSubTitleIndex }
        set { player.currentVideoSubTitleIndex = newValue }
    }

    /// VLC's own "Disable" row (-1) is left out.
    private static func tracks(_ ids: [Any], _ names: [Any]) -> [TamixTrack] {
        var result: [TamixTrack] = []
        for (id, name) in zip(ids, names) {
            guard let number = id as? NSNumber, number.int32Value >= 0 else { continue }
            result.append(TamixTrack(id: number.int32Value, name: (name as? String) ?? ""))
        }
        return result
    }

    func setPicture(_ picture: TamixPicture, screen: CGSize) {
        guard let ratio = strdup("\(max(1, Int(screen.width))):\(max(1, Int(screen.height)))") else { return }
        player.videoAspectRatio = picture == .fill ? ratio : nil
        player.videoCropGeometry = picture == .zoom ? ratio : nil
        // libvlc keeps its own copy.
        free(ratio)
    }

    /// The source size of the video (crop and aspect settings do not change
    /// it; nor does it apply a non-square pixel shape, so anamorphic SD reads
    /// as ~1.25 and is shown whole).
    private func reportVideoRatio() {
        guard !ratioKnown else { return }
        let size = player.videoSize
        guard size.width > 0, size.height > 0 else { return }
        ratioKnown = true
        lastVideoRatio = Double(size.width / size.height)
        onVideoRatio?(lastVideoRatio)
    }

    // MARK: - VLCMediaPlayerDelegate

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        guard armed else { return }
        switch player.state {
        case .playing, .paused:
            reportVideoRatio()
            owner?.enginePlayingChanged()
        case .ended, .stopped:
            // `stopped` unasked: VLC's input died without saying `ended`.
            owner?.engineEnded()
        case .error:
            owner?.engineFailed(httpStatus: log.httpStatus, connectionFailed: log.connectionFailed)
        default:
            break
        }
    }

    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        guard armed else { return }
        reportVideoRatio()
        owner?.engineTime(Int64(player.time.intValue))
    }
}

/// Keeps the HTTP status of the last refusal from VLC's error messages
/// ("HTTP 403 error", modules/access/http/access.c) and nothing else of them.
final class TamixVlcLog: NSObject, VLCLibraryLogReceiverProtocol {
    private let lock = NSLock()
    private var status = 0
    private var failed = false

    var httpStatus: Int {
        lock.lock()
        defer { lock.unlock() }
        return status
    }

    var connectionFailed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failed
    }

    func reset() {
        lock.lock()
        status = 0
        failed = false
        lock.unlock()
    }

    /// Called on VLC's threads, only for errors (debugLoggingLevel 0).
    @objc(handleMessage:debugLevel:)
    func handleMessage(_ message: String, debugLevel level: Int32) {
        let words = message.split(separator: " ")
        lock.lock()
        defer { lock.unlock() }
        if words.count == 3, words[0] == "HTTP", words[2] == "error" {
            status = Int(words[1]) ?? status
        } else if message.hasPrefix("HTTP connection failure") {
            failed = true
        }
    }
}
