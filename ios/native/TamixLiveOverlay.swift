import UIKit

/// Live television has no seek bar nor pause: a banner with the channel and
/// what is on, and the buttons that do make sense.
final class TamixLiveOverlay: UIView {
    let previousButton = TamixUi.pillButton("backward.end.fill", TamixPlayerText.channelPrevious)
    let nextButton = TamixUi.pillButton("forward.end.fill", TamixPlayerText.channelNext)
    let optionsButton = TamixUi.pillButton("slider.horizontal.3", TamixPlayerText.options)

    private let shade = TamixShade(darkAtTop: false)
    private let logo = TamixLogoView(frame: .zero)
    private let name = TamixUi.label(22, .bold)
    private let nowLine = TamixUi.label(17)
    private let nextLine = TamixUi.label(14, color: TamixUi.muted)
    private let buttons = TamixUi.stack(.horizontal, spacing: 12, alignment: .center)
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = TamixPlayerText.locale
        formatter.setLocalizedDateFormatFromTemplate("jmm")
        return formatter
    }()

    var buttonsVisible: Bool { !buttons.isHidden }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        logo.contentMode = .scaleAspectFit
        logo.isHidden = true
        logo.translatesAutoresizingMaskIntoConstraints = false
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleRow = TamixUi.stack(.horizontal, spacing: 12, alignment: .center)
        titleRow.addArrangedSubview(name)
        titleRow.addArrangedSubview(liveBadge())
        let texts = TamixUi.stack(.vertical, spacing: 4, alignment: .leading)
        [titleRow, nowLine, nextLine].forEach(texts.addArrangedSubview)
        let info = TamixUi.stack(.horizontal, spacing: 16, alignment: .center)
        info.addArrangedSubview(logo)
        info.addArrangedSubview(texts)
        [previousButton, nextButton, optionsButton].forEach(buttons.addArrangedSubview)
        let column = TamixUi.stack(.vertical, spacing: 12, alignment: .leading)
        column.addArrangedSubview(info)
        column.addArrangedSubview(buttons)
        addSubview(shade)
        addSubview(column)

        let guide = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            shade.topAnchor.constraint(equalTo: topAnchor),
            shade.bottomAnchor.constraint(equalTo: bottomAnchor),
            shade.leadingAnchor.constraint(equalTo: leadingAnchor),
            shade.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.topAnchor.constraint(equalTo: topAnchor, constant: 40),
            column.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -12),
            column.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 20),
            column.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -20),
            logo.widthAnchor.constraint(equalToConstant: 60),
            logo.heightAnchor.constraint(equalToConstant: 60),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The shade lets taps through to the picture.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        buttons.arrangedSubviews.contains { button in
            !buttons.isHidden && !button.isHidden && button.bounds.contains(convert(point, to: button))
        }
    }

    /// Number 0 = the web gave no list. Unknown programmes leave no empty line.
    func setChannel(number: Int, name channel: String?, logo address: String?, now: TamixProgram?, next: TamixProgram?) {
        let label = channel ?? ""
        if number > 0 {
            name.text = label.isEmpty ? String(number) : "\(number)  \(label)"
        } else {
            name.text = label
        }
        logo.show(address)
        nowLine.text = now.map { line($0) }
        nowLine.isHidden = now == nil
        nextLine.text = next.map { TamixPlayerText.next(line($0)) }
        nextLine.isHidden = next == nil
    }

    func setButtons(visible: Bool, canZap: Bool) {
        buttons.isHidden = !visible
        previousButton.isHidden = !canZap
        nextButton.isHidden = !canZap
    }

    private func line(_ program: TamixProgram) -> String {
        "\(clock.string(from: program.start)) – \(clock.string(from: program.stop))   \(program.title)"
    }

    private func liveBadge() -> UIView {
        let text = TamixUi.label(12, .bold, color: .black)
        text.text = TamixPlayerText.live
        let badge = UIView()
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.backgroundColor = .white
        badge.layer.cornerRadius = 5
        badge.addSubview(text)
        text.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: badge.topAnchor, constant: 3),
            text.bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: -3),
            text.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 7),
            text.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -7),
        ])
        return badge
    }
}

/// Films: pause, ten seconds back and forward, and the time bar.
final class TamixFilmControls: UIView {
    let playButton = TamixUi.iconButton("pause.fill", TamixPlayerText.pause, size: 42)
    let backButton = TamixUi.iconButton("gobackward.10", TamixPlayerText.back10, size: 30)
    let forwardButton = TamixUi.iconButton("goforward.10", TamixPlayerText.forward10, size: 30)
    let slider = UISlider()

    private let shade = TamixShade(darkAtTop: false)
    private let time = TamixUi.label(13, .medium)
    private var shown = ""
    private var shownPaused = false

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor(white: 1, alpha: 0.3)
        slider.thumbTintColor = .white
        slider.accessibilityLabel = TamixPlayerText.position
        slider.translatesAutoresizingMaskIntoConstraints = false
        time.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let row = TamixUi.stack(.horizontal, spacing: 44, alignment: .center)
        [backButton, playButton, forwardButton].forEach(row.addArrangedSubview)
        [shade, row, slider, time].forEach(addSubview)

        let guide = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            shade.heightAnchor.constraint(equalToConstant: 140),
            shade.bottomAnchor.constraint(equalTo: bottomAnchor),
            shade.leadingAnchor.constraint(equalTo: leadingAnchor),
            shade.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            time.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -16),
            time.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -20),
            slider.centerYAnchor.constraint(equalTo: time.centerYAnchor),
            slider.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 20),
            slider.trailingAnchor.constraint(equalTo: time.leadingAnchor, constant: -14),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Only its controls take touches; the rest is the picture.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        [playButton, backButton, forwardButton, slider].contains { control in
            control.bounds.insetBy(dx: -8, dy: -8).contains(convert(point, to: control))
        }
    }

    func setTime(positionMs: Int64, durationMs: Int64) {
        let text = durationMs > 0
            ? "\(TamixPlayerText.clock(positionMs)) / \(TamixPlayerText.clock(durationMs))"
            : TamixPlayerText.clock(positionMs)
        // A tick that changes nothing visible does no work.
        guard text != shown else { return }
        shown = text
        time.text = text
        slider.isHidden = durationMs <= 0
        slider.accessibilityValue = text
        if durationMs > 0, !slider.isTracking {
            slider.value = Float(Double(positionMs) / Double(durationMs))
        }
    }

    func setPaused(_ paused: Bool) {
        guard paused != shownPaused else { return }
        shownPaused = paused
        playButton.setImage(UIImage(systemName: paused ? "play.fill" : "pause.fill"), for: .normal)
        playButton.accessibilityLabel = paused ? TamixPlayerText.play : TamixPlayerText.pause
    }
}
