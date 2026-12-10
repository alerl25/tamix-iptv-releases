import UIKit

/// The views of the player over the picture: top bar, live banner or film
/// controls, message and options.
final class TamixPlayerScreen: UIView {
    private static let hideAfter: TimeInterval = 5

    let closeButton = TamixUi.iconButton("xmark", TamixPlayerText.close)
    let optionsButton = TamixUi.iconButton("slider.horizontal.3", TamixPlayerText.options)
    /// Whole picture or screen filled, in one tap; also in live, where the
    /// options button above is hidden (the banner has its own).
    let pictureButton = TamixUi.iconButton("aspectratio", TamixPlayerText.resize)
    /// The picture in a window over other apps; only where iOS allows it.
    let pipButton = TamixUi.iconButton("pip.enter", TamixPlayerText.pip)
    /// The signals of the live channel (two or more). In the top bar, the
    /// only part that stays on the failure screen; first in the row, which is
    /// pinned to the right, so the other buttons keep their place.
    let signalButton = TamixUi.iconButton("antenna.radiowaves.left.and.right", "")
    let overlay = TamixLiveOverlay()
    let film = TamixFilmControls()
    let message = TamixMessageView()
    let options = TamixOptionsPanel()

    private let topBar = UIView()
    private let title = TamixUi.label(17, .semibold)
    private let actions = TamixUi.stack(.horizontal, spacing: 4, alignment: .center)
    private let feedback = TamixFeedbackView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private weak var picture: UIView?
    private var hideTimer: Timer?
    private var live = false
    private(set) var controlsVisible = false

    init() {
        super.init(frame: .zero)
        backgroundColor = .black
        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.isUserInteractionEnabled = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        topBar.translatesAutoresizingMaskIntoConstraints = false
        let shade = TamixShade(darkAtTop: true)
        // A hidden button leaves no gap: the stack closes up.
        pipButton.isHidden = !TamixPipController.isSupported
        signalButton.isHidden = true
        [signalButton, pipButton, pictureButton, optionsButton].forEach(actions.addArrangedSubview)
        [shade, closeButton, title, actions].forEach(topBar.addSubview)
        [spinner, film, overlay, topBar, message, feedback, options].forEach(addSubview)

        let guide = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),

            film.topAnchor.constraint(equalTo: topAnchor),
            film.bottomAnchor.constraint(equalTo: bottomAnchor),
            film.leadingAnchor.constraint(equalTo: leadingAnchor),
            film.trailingAnchor.constraint(equalTo: trailingAnchor),

            overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: trailingAnchor),

            topBar.topAnchor.constraint(equalTo: topAnchor),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBar.bottomAnchor.constraint(equalTo: closeButton.bottomAnchor, constant: 16),
            shade.topAnchor.constraint(equalTo: topBar.topAnchor),
            shade.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            shade.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            shade.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            closeButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
            closeButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 12),
            title.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: 8),
            title.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -8),
            actions.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            actions.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -12),

            feedback.centerXAnchor.constraint(equalTo: centerXAnchor),
            feedback.topAnchor.constraint(equalTo: guide.topAnchor, constant: 72),

            message.centerXAnchor.constraint(equalTo: centerXAnchor),
            message.centerYAnchor.constraint(equalTo: centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            message.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 20),
            message.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -20),

            options.topAnchor.constraint(equalTo: topAnchor),
            options.bottomAnchor.constraint(equalTo: bottomAnchor),
            options.trailingAnchor.constraint(equalTo: trailingAnchor),
            options.leadingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -320),
        ])
        hideControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Puts the engine's picture behind everything.
    func adopt(_ surface: UIView) {
        guard surface.superview !== self else { return }
        surface.autoresizingMask = []
        insertSubview(surface, at: 0)
        picture = surface
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Not if another player has already taken it.
        if let picture = picture, picture.superview === self { picture.frame = bounds }
    }

    func setUp(live isLive: Bool, title text: String) {
        live = isLive
        title.text = isLive ? nil : text
        optionsButton.isHidden = isLive
        options.close()
        message.clear()
        hideControls()
    }

    /// Every request says it again (also one that replaces the stream).
    /// `title` comes translated from the web.
    func setSignals(available: Bool, title text: String?) {
        signalButton.isHidden = !available
        signalButton.accessibilityLabel = text
    }

    func setBusy(_ busy: Bool) {
        if busy { spinner.startAnimating() } else { spinner.stopAnimating() }
        // The pause button and the wheel share the middle of the screen.
        film.playButton.alpha = busy ? 0 : 1
        film.playButton.isEnabled = !busy
    }

    /// `stay`: until told otherwise (a paused film, a failure).
    func showControls(canZap: Bool, stay: Bool = false) {
        guard !message.showingFailure else { return }
        controlsVisible = true
        topBar.isHidden = false
        film.isHidden = live
        overlay.isHidden = !live
        overlay.setButtons(visible: true, canZap: canZap)
        scheduleHide(stay: stay)
    }

    /// The banner alone: swipes still change channel.
    func showBanner(keep: Bool) {
        guard live, !options.isOpen else { return }
        if !controlsVisible { overlay.setButtons(visible: false, canZap: false) }
        overlay.isHidden = false
        scheduleHide(stay: keep)
    }

    func showFailure(_ text: String) {
        options.close()
        hideControls()
        setBusy(false)
        message.showFailure(text)
        // The way out stays at hand.
        topBar.isHidden = false
    }

    func hideControls() {
        hideTimer?.invalidate()
        hideTimer = nil
        controlsVisible = false
        film.isHidden = true
        overlay.isHidden = true
        topBar.isHidden = !message.showingFailure
    }

    func scheduleHide(stay: Bool) {
        hideTimer?.invalidate()
        hideTimer = nil
        guard !stay else { return }
        let timer = Timer(timeInterval: TamixPlayerScreen.hideAfter, repeats: false) { [weak self] _ in
            guard let self = self, !self.film.slider.isTracking else { return }
            self.hideControls()
        }
        RunLoop.main.add(timer, forMode: .common)
        hideTimer = timer
    }

    /// A brief word over the picture (the mode a pinch chose), like Android's.
    func showFeedback(_ text: String) {
        feedback.show(text)
    }

    func tearDown() {
        hideTimer?.invalidate()
        hideTimer = nil
        feedback.hide()
        message.clear()
        options.close()
    }
}
