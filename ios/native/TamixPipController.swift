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
    /// iOS is opening the window by itself (the viewer swiped home while the
    /// normal render played): the stream has to move to the PiP render now.
    func pipAutoStarting()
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
    /// iOS said it opens the window (`willStart`) and has not said yet whether
    /// it did.
    private(set) var isStarting = false
    /// The layer waits under VLC's picture, fed black pictures, so that iOS
    /// may open the window by itself on the way home (the gesture).
    private(set) var isArmed = false
    private var placeholder: CVPixelBuffer?
    private var placeholderSize = (width: 0, height: 0)
    private var placeholderTimer: Timer?
    /// How often the waiting layer gets its black picture.
    private static let placeholderEvery: TimeInterval = 0.5

    /// The window is open or opening: the stream must not be closed when the
    /// app goes to the background.
    var keepsStream: Bool { isActive || isStarting }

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
        stopPlaceholder()
        isArmed = false
        placeInFront()
        displayLayer.flush()
        engine.setPictureSink { [weak self] buffer in self?.enqueue(buffer) }
        makeController(live: host.pipIsLive)
        startWanted = true
        returning = false
        armOpenTimeout()
    }

    /// The layer over VLC's picture: what the PiP render shows in the app.
    private func placeInFront() {
        if view.superview !== engine.surface {
            view.frame = engine.surface.bounds
            engine.surface.addSubview(view)
        } else {
            // It may be waiting under VLC's picture (armed).
            engine.surface.bringSubviewToFront(view)
        }
        view.isHidden = false
    }

    private func armOpenTimeout() {
        openTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.gaveUp() }
        openTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + TamixPipController.openLimit, execute: timeout)
    }

    private func makeController(live: Bool) {
        if let existing = controller {
            if existing.requiresLinearPlayback != live { existing.requiresLinearPlayback = live }
            return
        }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        let made = AVPictureInPictureController(contentSource: source)
        made.delegate = self
        made.requiresLinearPlayback = live
        // Going home while this layer plays inline opens the window by itself:
        // with the button (PiP render) and with the gesture (armed).
        made.canStartPictureInPictureAutomaticallyFromInline = true
        observation = made.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] observed, _ in
            let possible = observed.isPictureInPicturePossible
            DispatchQueue.main.async {
                // What only an iPhone can tell: whether iOS accepts the waiting layer.
                NSLog("%@", "[pip] possible=\(possible) armed=\(self?.isArmed ?? false)")
                self?.tryStart()
            }
        }
        controller = made
    }

    // MARK: - Waiting for the gesture

    /// The normal render plays: the layer waits under VLC's picture (never
    /// seen: VLC's opaque picture covers it), fed small black pictures, so
    /// that iOS finds an inline layer playing when the viewer swipes home.
    /// Nothing of the normal picture changes. Called again every second while
    /// it plays (the shape of the video may have become known).
    func arm(live: Bool, ratio: Double) {
        guard host != nil, !isActive, !isStarting, !startWanted, engine.render == .normal else { return }
        makeController(live: live)
        makePlaceholder(ratio: ratio)
        guard !isArmed else { return }
        if view.superview !== engine.surface {
            view.frame = engine.surface.bounds
            engine.surface.insertSubview(view, at: 0)
        } else {
            engine.surface.sendSubviewToBack(view)
        }
        view.isHidden = false
        displayLayer.flush()
        isArmed = true
        returning = false
        feedPlaceholder()
        let timer = Timer(timeInterval: TamixPipController.placeholderEvery, repeats: true) { [weak self] _ in
            self?.feedPlaceholder()
        }
        RunLoop.main.add(timer, forMode: .common)
        placeholderTimer = timer
        controller?.invalidatePlaybackState()
    }

    /// Nothing plays any more (a failure, a pause, a change of channel): no
    /// window may open by itself.
    func disarm() {
        guard isArmed else { return }
        isArmed = false
        stopPlaceholder()
        view.isHidden = true
        displayLayer.flushAndRemoveImage()
        controller?.invalidatePlaybackState()
    }

    private func stopPlaceholder() {
        placeholderTimer?.invalidate()
        placeholderTimer = nil
    }

    private func feedPlaceholder() {
        guard isArmed, let picture = placeholder else { return }
        enqueue(picture)
    }

    /// One black picture with the shape of the video, made once per shape.
    private func makePlaceholder(ratio: Double) {
        let size = TamixPipRules.placeholderSize(ratio: ratio)
        guard placeholder == nil || size != placeholderSize else { return }
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var made: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault, size.width, size.height, kCVPixelFormatType_32BGRA,
            attributes as CFDictionary, &made)
        guard let buffer = made else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(buffer) * size.height)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelIsOpaque, kCFBooleanTrue, .shouldPropagate)
        placeholder = buffer
        placeholderSize = size
    }

    /// iOS opens the window by itself (the gesture): from now on the pictures
    /// of the PiP render come to this layer, over VLC's view. The window keeps
    /// the last black picture until the first one arrives.
    private func takePictures() {
        isArmed = false
        stopPlaceholder()
        placeInFront()
        engine.setPictureSink { [weak self] buffer in self?.enqueue(buffer) }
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

    /// The window never opened (asked with the button, or begun by iOS).
    private func gaveUp() {
        openTimeout = nil
        guard startWanted || isStarting, !isActive else { return }
        startWanted = false
        isStarting = false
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
        isStarting = false
        isArmed = false
        stopPlaceholder()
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
        // Armed too: a film's range must hold the layer's time when iOS asks.
        guard isActive || startWanted || isStarting || isArmed else { return }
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
    /// iOS opens the window: asked by the button, or by itself on the way home.
    /// May come before or after `didEnterBackground`; the stream is kept
    /// (`keepsStream`) until iOS says whether it opened, 10 s at most.
    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        let switches = TamixPipRules.switchesOnStart(render: engine.render, armed: isArmed)
        isStarting = true
        armOpenTimeout()
        guard switches else { return }
        // The gesture: one connection, so the normal player closes and the
        // PiP one opens (the engine's handover) while iOS animates.
        takePictures()
        host?.pipAutoStarting()
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = true
        isStarting = false
        openTimeout?.cancel()
        openTimeout = nil
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        isActive = false
        let wanted = startWanted || isStarting || openTimeout != nil
        startWanted = false
        isStarting = false
        openTimeout?.cancel()
        openTimeout = nil
        guard wanted else { return }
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
        isStarting = false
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
