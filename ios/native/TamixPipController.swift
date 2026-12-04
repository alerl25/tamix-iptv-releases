import AVFoundation
import AVKit
import CoreMedia
import UIKit

/// What the Picture in Picture window asks of the player, and what it needs
/// to know of it (the player screen answers).
protocol TamixPipHost: AnyObject {
    var pipIsLive: Bool { get }
    var pipPositionMs: Int64 { get }
    /// -1 while unknown, and always for live.
    var pipDurationMs: Int64 { get }
    /// The stream is open and not paused.
    var pipPlaying: Bool { get }
    func pipPlayback(_ action: TamixPipRules.Playback)
    func pipSkip(deltaMs: Int64)
    /// The viewer tapped the window to come back: the normal picture again.
    func pipRestored()
    /// The viewer closed the window (or iOS did): the player closes too.
    func pipClosed()
    /// The window could not open.
    func pipFailed()
}

/// A view whose layer shows the pictures the app is handed in the PiP mode.
final class TamixPipView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
}

/// Shows the pictures of the PiP render (TamixVlcEngine.render == .pip) in a
/// layer and hands that layer to iOS, which can move it to a Picture in
/// Picture window that stays over other apps. MobileVLCKit 3 has no PiP of its
/// own: see TamixPipBridge and the README.
///
/// Main thread, except `enqueue`, which runs on VLC's video thread.
final class TamixPipController: NSObject {
    /// iOS lets this app do it and libvlc gave the second player.
    static var isSupported: Bool {
        TamixPipRules.shouldOffer(
            systemSupported: AVPictureInPictureController.isPictureInPictureSupported(),
            bridgeAvailable: TamixVlcEngine.shared.canRenderToApp)
    }

    /// How long a window may take to open before it is given up.
    private static let openLimit: TimeInterval = 10

    private weak var host: TamixPipHost?
    private let engine = TamixVlcEngine.shared
    private let view: TamixPipView
    private let displayLayer: AVSampleBufferDisplayLayer
    private let timebase: CMTimebase?
    private var controller: AVPictureInPictureController?
    private var observation: NSKeyValueObservation?
    private var startWanted = false
    private var openTimeout: DispatchWorkItem?
    /// The window closes because the app asked or the viewer tapped it to come
    /// back, not because the viewer closed it.
    private var returning = false
    private var lastPlaying = true
    /// Whether the window is on screen.
    private(set) var isActive = false

    init(host: TamixPipHost) {
        self.host = host
        let pipView = TamixPipView()
        view = pipView
        displayLayer = pipView.layer as! AVSampleBufferDisplayLayer
        var made: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &made)
        timebase = made
        super.init()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.isHidden = true
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        displayLayer.videoGravity = .resizeAspect
        if let timebase = timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
            displayLayer.controlTimebase = timebase
        }
    }

    // MARK: - Starting

    /// The viewer asked for Picture in Picture: the layer goes in the player's
    /// picture and the pictures start to come to it (the host changes the
    /// render of the stream right after). The window opens by itself once
    /// iOS finds the layer playing.
    func begin() {
        guard let host = host else { return }
        if view.superview !== engine.surface {
            view.frame = engine.surface.bounds
            engine.surface.addSubview(view)
        }
        view.isHidden = false
        displayLayer.flush()
        engine.setPictureSink { [weak self] buffer in self?.enqueue(buffer) }
        makeController(live: host.pipIsLive)
        startWanted = true
        returning = false
        openTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.gaveUp() }
        openTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + TamixPipController.openLimit, execute: timeout)
    }

    private func makeController(live: Bool) {
        if let existing = controller {
            existing.requiresLinearPlayback = live
            return
        }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        let made = AVPictureInPictureController(contentSource: source)
        made.delegate = self
        made.requiresLinearPlayback = live
        // Leaving the app while the pictures come here opens the window by itself.
        made.canStartPictureInPictureAutomaticallyFromInline = true
        observation = made.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.tryStart() }
        }
        controller = made
    }

    /// A picture of the stream is on screen (the host tells): the window may open.
    func pictureShown() {
        tryStart()
    }

    private func tryStart() {
        guard startWanted, !isActive, let controller = controller, controller.isPictureInPicturePossible else { return }
        startWanted = false
        controller.startPictureInPicture()
    }

    private func gaveUp() {
        openTimeout = nil
        guard startWanted, !isActive else { return }
        startWanted = false
        host?.pipFailed()
    }

    /// The app is about to lose the screen: if the pictures already come here
    /// and nothing shows them in a window, try to open it now.
    func leaving(playing: Bool) {
        guard TamixPipRules.shouldStartOnLeave(
            render: engine.render, playing: playing, alreadyActive: isActive),
            let controller = controller, controller.isPictureInPicturePossible else { return }
        controller.startPictureInPicture()
    }

    // MARK: - Ending

    /// Back to the normal picture: the window closes (if open), the layer goes
    /// away and VLC draws again. The host changes the render itself.
    func end() {
        startWanted = false
        openTimeout?.cancel()
        openTimeout = nil
        if isActive {
            returning = true
            controller?.stopPictureInPicture()
        }
        engine.setPictureSink(nil)
        view.isHidden = true
        displayLayer.flushAndRemoveImage()
    }

    /// The player closes: nothing of PiP stays.
    func teardown() {
        end()
        observation = nil
        controller = nil
        view.removeFromSuperview()
    }

    // MARK: - While it plays

    /// Once a second: where a film is, for the window's bar, and whether the
    /// buttons of the window show play or pause.
    func sync(positionMs: Int64, playing: Bool) {
        guard isActive || startWanted else { return }
        if let timebase = timebase, host?.pipIsLive == false {
            CMTimebaseSetTime(timebase, time: CMTime(value: positionMs, timescale: 1000))
            CMTimebaseSetRate(timebase, rate: playing ? 1 : 0)
        }
        if playing != lastPlaying {
            lastPlaying = playing
            controller?.invalidatePlaybackState()
        }
    }

    // MARK: - The pictures (VLC's video thread)

    private func enqueue(_ pixels: CVPixelBuffer) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescriptionOut: &format)
        guard let description = format else { return }
        let now = timebase.map { CMTimebaseGetTime($0) } ?? CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: now, decodeTimeStamp: .invalid)
        var made: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescription: description,
            sampleTiming: &timing, sampleBufferOut: &made)
        guard let sample = made else { return }
        // Live and already late by nature: show it as soon as it arrives.
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(list) > 0 {
            let attachments = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                attachments,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if #available(iOS 17.0, *) {
            let renderer = displayLayer.sampleBufferRenderer
            if renderer.status == .failed { renderer.flush() }
            if renderer.isReadyForMoreMediaData { renderer.enqueue(sample) }
        } else {
            if displayLayer.status == .failed { displayLayer.flush() }
            if displayLayer.isReadyForMoreMediaData { displayLayer.enqueue(sample) }
        }
    }
}

// MARK: - AVPictureInPictureControllerDelegate

extension TamixPipController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = true
        openTimeout?.cancel()
        openTimeout = nil
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        isActive = false
        guard startWanted || openTimeout != nil else { return }
        startWanted = false
        openTimeout?.cancel()
        openTimeout = nil
        host?.pipFailed()
    }

    /// The viewer tapped the window: iOS asks the app to bring the picture back.
    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        returning = true
        host?.pipRestored()
        completionHandler(true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = false
        let exit = TamixPipRules.exit(restoreAsked: returning)
        returning = false
        if exit == .closed { host?.pipClosed() }
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension TamixPipController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        guard let host = host else { return }
        host.pipPlayback(TamixPipRules.playback(setPlaying: playing, live: host.pipIsLive, active: host.pipPlaying))
        controller.invalidatePlaybackState()
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        let duration = host?.pipDurationMs ?? -1
        if host?.pipIsLive == false, duration > 0 {
            return CMTimeRange(start: .zero, duration: CMTime(value: duration, timescale: 1000))
        }
        // Live: no beginning and no end.
        return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        !(host?.pipPlaying ?? true)
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    func pictureInPictureController(
        _ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        let seconds = CMTimeGetSeconds(skipInterval)
        if seconds.isFinite { host?.pipSkip(deltaMs: Int64(seconds * 1000)) }
        completionHandler()
    }
}
