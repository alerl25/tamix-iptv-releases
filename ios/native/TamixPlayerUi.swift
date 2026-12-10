import UIKit

/// Small pieces shared by the views of the player. White on black: no red.
enum TamixUi {
    static let muted = UIColor(white: 1, alpha: 0.72)
    static let panel = UIColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 0.94)

    static func label(_ size: CGFloat, _ weight: UIFont.Weight = .regular, color: UIColor = .white) -> UILabel {
        let label = UILabel()
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    static func iconButton(_ symbol: String, _ text: String, size: CGFloat = 20) -> UIButton {
        let button = UIButton(type: .system)
        button.tintColor = .white
        button.accessibilityLabel = text
        button.setImage(UIImage(systemName: symbol), for: .normal)
        button.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: size, weight: .semibold), forImageIn: .normal
        )
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        return button
    }

    /// A rounded button with an icon and words.
    static func pillButton(_ symbol: String, _ text: String) -> UIButton {
        let button = UIButton(type: .system)
        button.tintColor = .white
        button.setTitleColor(.white, for: .normal)
        button.setTitle("  " + text, for: .normal)
        button.accessibilityLabel = text
        button.setImage(UIImage(systemName: symbol), for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        button.backgroundColor = UIColor(white: 1, alpha: 0.16)
        button.layer.cornerRadius = 22
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        // On a narrow iPhone the words shrink before anything is cut.
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.6
        let width = button.widthAnchor.constraint(equalToConstant: button.intrinsicContentSize.width + 36)
        width.priority = .defaultHigh
        width.isActive = true
        return button
    }

    static func stack(
        _ axis: NSLayoutConstraint.Axis, spacing: CGFloat, alignment: UIStackView.Alignment = .fill
    ) -> UIStackView {
        let stack = UIStackView()
        stack.axis = axis
        stack.spacing = spacing
        stack.alignment = alignment
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }
}

/// Black at one edge, clear at the other, under the controls.
final class TamixShade: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    init(darkAtTop: Bool) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        translatesAutoresizingMaskIntoConstraints = false
        if let gradient = layer as? CAGradientLayer {
            let dark = UIColor(white: 0, alpha: 0.82).cgColor
            let clear = UIColor(white: 0, alpha: 0).cgColor
            gradient.colors = darkAtTop ? [dark, clear] : [clear, dark]
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// The one message on screen: working on it, a position, or why it does not play.
final class TamixMessageView: UIView {
    private let title = TamixUi.label(17, .medium)
    private let hint = TamixUi.label(14, color: TamixUi.muted)
    private var clearing: DispatchWorkItem?
    /// A tap retries while this is true.
    private(set) var showingFailure = false

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        backgroundColor = TamixUi.panel
        layer.cornerRadius = 14
        isHidden = true
        title.numberOfLines = 4
        title.textAlignment = .center
        hint.numberOfLines = 2
        hint.textAlignment = .center
        let stack = TamixUi.stack(.vertical, spacing: 8)
        stack.addArrangedSubview(title)
        stack.addArrangedSubview(hint)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func showWorking(_ text: String) { show(text, hint: nil, failure: false) }

    func showBrief(_ text: String, seconds: TimeInterval = 2.5) {
        show(text, hint: nil, failure: false)
        let work = DispatchWorkItem { [weak self] in self?.clear() }
        clearing = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func showFailure(_ text: String) {
        show(text, hint: TamixPlayerText.hint, failure: true)
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    /// The picture moves again: only what was being worked on goes away.
    func clearWorking() {
        if !isHidden && !showingFailure && clearing == nil { clear() }
    }

    func clear() {
        clearing?.cancel()
        clearing = nil
        showingFailure = false
        isHidden = true
    }

    private func show(_ text: String, hint words: String?, failure: Bool) {
        clearing?.cancel()
        clearing = nil
        showingFailure = failure
        title.text = text
        hint.text = words
        hint.isHidden = words == nil
        isHidden = false
    }
}

/// A brief word at the top of the picture that goes by itself, like the
/// feedback of Android's phone controls. Never takes a touch, and never
/// touches the message (whose failure means «tap to retry»).
final class TamixFeedbackView: UIView {
    private static let visible: TimeInterval = 0.7

    private let text = TamixUi.label(18, .medium)
    private var hiding: DispatchWorkItem?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isUserInteractionEnabled = false
        backgroundColor = TamixUi.panel
        layer.cornerRadius = 12
        isHidden = true
        addSubview(text)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ words: String) {
        text.text = words
        isHidden = false
        UIAccessibility.post(notification: .announcement, argument: words)
        hiding?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hiding = work
        DispatchQueue.main.asyncAfter(deadline: .now() + TamixFeedbackView.visible, execute: work)
    }

    func hide() {
        hiding?.cancel()
        hiding = nil
        isHidden = true
    }
}

/// Audio, subtitles and picture on the right side, over the picture.
final class TamixOptionsPanel: UIView {
    struct Option {
        let label: String
        let chosen: Bool
        /// A smaller second line (where a signal comes from); none by default.
        var detail: String? = nil
        let action: () -> Void
    }

    struct Section {
        let title: String
        let options: [Option]
    }

    private let scroll = UIScrollView()
    private let list = TamixUi.stack(.vertical, spacing: 4)
    private var actions: [() -> Void] = []

    var isOpen: Bool { !isHidden }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = TamixUi.panel
        isHidden = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = true
        addSubview(scroll)
        scroll.addSubview(list)
        let guide = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: guide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            list.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 12),
            list.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -12),
            list.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            list.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -12),
            list.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -32),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Also after a choice: the list stays where it was.
    func show(_ sections: [Section]) {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        actions = []
        for section in sections where !section.options.isEmpty {
            let header = TamixUi.label(13, .semibold, color: TamixUi.muted)
            header.text = section.title
            list.addArrangedSubview(header)
            if list.arrangedSubviews.count > 1 {
                list.setCustomSpacing(16, after: list.arrangedSubviews[list.arrangedSubviews.count - 2])
            }
            section.options.forEach { list.addArrangedSubview(row($0)) }
        }
        if isHidden { scroll.contentOffset = .zero }
        isHidden = false
    }

    func close() {
        isHidden = true
        actions = []
    }

    private func row(_ option: Option) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle((option.chosen ? "✓  " : "     ") + option.label, for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 16, weight: option.chosen ? .semibold : .regular)
        button.titleLabel?.lineBreakMode = .byTruncatingTail
        button.contentHorizontalAlignment = .leading
        button.accessibilityLabel = option.label
        if let detail = option.detail {
            // The same first line as every row, and the detail under it.
            let title = NSMutableAttributedString(
                string: (option.chosen ? "✓  " : "     ") + option.label,
                attributes: [
                    .font: UIFont.systemFont(ofSize: 16, weight: option.chosen ? .semibold : .regular),
                    .foregroundColor: UIColor.white,
                ])
            title.append(NSAttributedString(
                string: "\n     " + detail,
                attributes: [.font: UIFont.systemFont(ofSize: 13), .foregroundColor: TamixUi.muted]))
            button.titleLabel?.numberOfLines = 2
            button.setAttributedTitle(title, for: .normal)
            button.accessibilityValue = detail
        }
        if option.chosen { button.accessibilityTraits.insert(.selected) }
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.tag = actions.count
        actions.append(option.action)
        button.addTarget(self, action: #selector(rowTapped(_:)), for: .touchUpInside)
        return button
    }

    @objc private func rowTapped(_ sender: UIButton) {
        if sender.tag < actions.count { actions[sender.tag]() }
    }
}

/// The logo of the channel on the banner; late answers of another are dropped.
final class TamixLogoView: UIImageView {
    private static let maxBytes = 4_000_000
    private var address: String?
    private var task: URLSessionDataTask?

    func show(_ next: String?) {
        guard next != address else { return }
        address = next
        task?.cancel()
        task = nil
        image = nil
        isHidden = true
        guard let next = next, let url = URL(string: next),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
        task = URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let data = data, data.count <= TamixLogoView.maxBytes, let picture = UIImage(data: data) else { return }
            DispatchQueue.main.async {
                guard let self = self, self.address == next else { return }
                self.image = picture
                self.isHidden = false
            }
        }
        task?.resume()
    }
}
