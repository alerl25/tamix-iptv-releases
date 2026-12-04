import CoreVideo
import Foundation
import MobileVLCKit
import UIKit

protocol TamixVlcEngineOwner: AnyObject {
    func engineTime(_ ms: Int64)
    func enginePlayingChanged()
    func engineEnded()
    func engineFailed(httpStatus: Int, connectionFailed: Bool)
    /// VLC went back to buffering (the picture stops until it is full).
    func engineBuffering()
}

/// What VLC counts of the open stream (`VLCMedia.statistics`): lets the
/// antifreeze tell a stream that is only quiet from one that is dead.
struct TamixVlcCounters {
    /// Pictures put on the screen.
    let frames: Int64
    /// Bytes read from the provider.
    let bytes: Int64
    /// Telemetry: pictures lost, corrupted packets and discontinuities.
    let lost: Int64
    let corrupted: Int64
    let discontinuities: Int64
}

struct TamixTrack {
    let id: Int32
    let name: String
}

/// The app's VLC player. VLCKit 3.6 stops asynchronously, but one player
/// closes its old connection completely before opening the next (libvlc's
/// worker thread): two players would overlap, and the account admits one
/// connection. It is never released: VLCKit asserts it has stopped first.
///
/// There is a second one, idle until the viewer asks for Picture in Picture
/// (`render == .pip`, TamixPipBridge): it hands its pictures to the app
/// instead of drawing them. They never play together: a change of player
/// first stops the old one and waits for its `stopped` before opening the new.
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

    /// The player VLC draws with (the default).
    private let normalPlayer = VLCMediaPlayer()
    /// The player whose pictures go to the app; nil if libvlc could not make it.
    private var bridge: TamixPipBridge?
    private(set) var render: TamixRender = .normal
    /// The player of the stream in the engine.
    private var player: VLCMediaPlayer { (render == .pip ? bridge?.player : nil) ?? normalPlayer }
    private let log = TamixVlcLog()
    private var media: VLCMedia?
    private var generation = 0
    /// False while events of the previous stream may still be queued.
    private var armed = false
    /// The player asked to stop whose `stopped` has not come yet.
    private var stopping: VLCMediaPlayer?
    /// What waits for it (a change of player).
    private var handover: (() -> Void)?
    private var handoverTimeout: DispatchWorkItem?
    /// The longest wait for a `stopped` event before opening anyway.
    private static let handoverLimit: TimeInterval = 1.5

    /// Whether the pictures can go to the app at all (Picture in Picture).
    var canRenderToApp: Bool { bridge != nil }
    private let sinkLock = NSLock()
    private var sink: ((CVPixelBuffer) -> Void)?
    /// What takes the pictures of the PiP mode; called on VLC's video thread.
    func setPictureSink(_ next: ((CVPixelBuffer) -> Void)?) {
        sinkLock.lock()
        sink = next
        sinkLock.unlock()
    }

    override private init() {
        super.init()
        surface.backgroundColor = .black
        surface.isUserInteractionEnabled = false
        canvas.frame = surface.bounds
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.addSubview(canvas)
        // Errors only, and into memory: VLC's messages can hold the address.
        let library = normalPlayer.libraryInstance
        library.debugLoggingTarget = log
        library.debugLoggingLevel = 0
        normalPlayer.delegate = self
        normalPlayer.drawable = canvas
        makeBridge(library)
    }

    private func makeBridge(_ library: VLCLibrary) {
        guard let made = TamixPipBridge(library: library) else { return }
        made.targetSize = { width, height in
            let size = TamixPipRules.targetSize(sourceWidth: Int(width), sourceHeight: Int(height))
            return CGSize(width: size.width, height: size.height)
        }
        made.onFrame = { [weak self] buffer in
            guard let self = self else { return }
            self.sinkLock.lock()
            let take = self.sink
            self.sinkLock.unlock()
            take?(buffer)
        }
        made.onSource = { [weak self] width, height in
            DispatchQueue.main.async { self?.pipSourceKnown(width: Int(width), height: Int(height)) }
        }
        made.player.delegate = self
        bridge = made
    }

    /// `cachingMs`: the `network-caching` of a live channel (TamixLiveRecovery).
    /// `render`: how the picture reaches the screen; another one than the
    /// stream in the engine has changes the player (see the class comment).
    func open(_ request: TamixPlayRequest, atMs: Int64, cachingMs: Int, render wanted: TamixRender = .normal) {
        disarm()
        cancelHandover()
        let next: TamixRender = wanted == .pip && bridge != nil ? .pip : .normal
        let old = player
        if next == render {
            old.stop()
            begin(request, atMs: atMs, cachingMs: cachingMs)
            return
        }
        // Another player: this one closes its connection first.
        let busy = isOpen || stopping === old || !TamixVlcEngine.isStopped(old)
        old.stop()
        stopping = old
        media = nil
        render = next
        isOpen = true
        guard busy else {
            begin(request, atMs: atMs, cachingMs: cachingMs)
            return
        }
        handover = { [weak self] in self?.begin(request, atMs: atMs, cachingMs: cachingMs) }
        let timeout = DispatchWorkItem { [weak self] in self?.runHandover() }
        handoverTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + TamixVlcEngine.handoverLimit, execute: timeout)
    }

    private static func isStopped(_ player: VLCMediaPlayer) -> Bool {
        player.state == .stopped || player.state == .ended || player.state == .error
    }

    private func cancelHandover() {
        handover = nil
        handoverTimeout?.cancel()
        handoverTimeout = nil
    }

    private func runHandover() {
        handoverTimeout?.cancel()
        handoverTimeout = nil
        let run = handover
        handover = nil
        run?()
    }

    /// Opens the stream in the player of the current render.
    private func begin(_ request: TamixPlayRequest, atMs: Int64, cachingMs: Int) {
        if stopping === player { stopping = nil }
        let next = makeMedia(request, atMs: atMs, cachingMs: cachingMs)
        media = next
        player.media = next
        log.reset()
        bridge?.resetCount()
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
        cancelHandover()
        media = nil
        guard isOpen else { return }
        isOpen = false
        let current = player
        stopping = current
        current.stop()
    }

    private func disarm() {
        generation += 1
        armed = false
    }

    /// VLC only lets a stream set these two headers; it has no Origin.
    private func makeMedia(_ request: TamixPlayRequest, atMs: Int64, cachingMs: Int) -> VLCMedia {
        let media = VLCMedia(url: request.url)
        if let agent = request.userAgent, !agent.isEmpty {
            media.addOption(":http-user-agent=\(agent)")
        }
        if let referer = request.headers.first(where: { $0.key.lowercased() == "referer" })?.value {
            media.addOption(":http-referrer=\(referer)")
        }
        // Live: the antifreeze's cache (level 0 of its defences), which VLC
        // fills before it shows a picture; films keep a quick start. Checked in
        // the source of VLC 3.0.x (3-dic-2026), not on a device: the http
        // access takes its PTS delay from `network-caching` alone, so
        // `live-caching` (capture devices) and `file-caching` do nothing here.
        media.addOption(":network-caching=\(request.isLive ? cachingMs : 1200)")
        // Of the two http modules in 3.0.x, `http-reconnect` belongs to the old
        // one (score 0), which the new one (score 2, the one whose errors
        // TamixVlcLog reads) outbids for http://: no effect on live channels.
        // Kept for films, as before.
        media.addOption(":http-reconnect")
        // Live read mode of the new http access (`http-continuous`): OFF by default
        // (TamixLiveRecovery.httpContinuous). Measured with libvlc 3.0.21 on real
        // channels it stales VLC's time and picture counters for 1-4 s at a time.
        if request.isLive && TamixLiveRecovery.httpContinuous {
            media.addOption(":http-continuous")
        }
        // `clock-jitter` is left at VLC's 5000 (see TamixLiveRecovery.clockJitterMs).
        if request.isLive, let jitter = TamixLiveRecovery.clockJitterMs {
            media.addOption(":clock-jitter=\(jitter)")
        }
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

    /// VLC's counters of the open stream; nil when there is none.
    var counters: TamixVlcCounters? {
        guard isOpen, let media = media else { return nil }
        let stats = media.statistics
        // In the PiP mode VLC's own picture counter may not move: the antifreeze
        // counts the pictures the app was handed instead.
        let frames = TamixPipRules.frames(
            render: render, vlc: Int64(stats.displayedPictures), delivered: bridge?.framesDelivered ?? 0)
        return TamixVlcCounters(
            frames: frames ?? 0,
            bytes: Int64(max(stats.readBytes, stats.demuxReadBytes)),
            lost: Int64(stats.lostPictures),
            corrupted: Int64(stats.demuxCorrupted),
            discontinuities: Int64(stats.demuxDiscontinuity))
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
        // Only the picture VLC draws itself: the PiP window has its own shape.
        normalPlayer.videoAspectRatio = picture == .fill ? ratio : nil
        normalPlayer.videoCropGeometry = picture == .zoom ? ratio : nil
        // libvlc keeps its own copy.
        free(ratio)
    }

    /// The source size of the video (crop and aspect settings do not change
    /// it; nor does it apply a non-square pixel shape, so anamorphic SD reads
    /// as ~1.25 and is shown whole).
    private func reportVideoRatio() {
        guard !ratioKnown else { return }
        var size = player.videoSize
        if render == .pip, let known = bridge?.sourceSize, known.width > 0, known.height > 0 { size = known }
        guard size.width > 0, size.height > 0 else { return }
        ratioKnown = true
        lastVideoRatio = Double(size.width / size.height)
        onVideoRatio?(lastVideoRatio)
    }

    /// The PiP player told the size of the source (as `videoSize` may not).
    private func pipSourceKnown(width: Int, height: Int) {
        guard armed, render == .pip, width > 0, height > 0 else { return }
        reportVideoRatio()
    }

    // MARK: - VLCMediaPlayerDelegate

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        if let from = aNotification.object as? VLCMediaPlayer {
            if from === stopping, TamixVlcEngine.isStopped(from) {
                stopping = nil
                if handover != nil { runHandover() }
            }
            // The player that is not in use says nothing to anybody.
            if from !== player { return }
        }
        guard armed else { return }
        switch player.state {
        case .playing, .paused:
            reportVideoRatio()
            owner?.enginePlayingChanged()
        case .buffering:
            owner?.engineBuffering()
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
        if let from = aNotification.object as? VLCMediaPlayer, from !== player { return }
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
