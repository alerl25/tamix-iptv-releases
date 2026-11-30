import Foundation

protocol TamixZapHost: AnyObject {
    /// The viewer settled on a channel; nil when only its number is known.
    func zapChosen(_ index: Int, channel: TamixChannel?)
    /// The viewer left the choice: the current channel stays.
    func zapDropped()
    /// The banner follows every swipe at once. `keep`: until a channel is chosen.
    func zapShowBanner(keep: Bool)
}

/// Channel changes: the banner follows every swipe, and only the channel the
/// viewer settles on is asked to the web, which owns the addresses, the history
/// and the parental lock. Same behaviour as Android's TamixZapController.
final class TamixZapController {
    private static let burst: TimeInterval = 0.45

    weak var host: TamixZapHost?
    private let overlay: TamixLiveOverlay
    private var zapper = TamixZapper()
    private var data = TamixLiveData()
    private var title = ""
    private var settling: DispatchWorkItem?

    init(overlay: TamixLiveOverlay) {
        self.overlay = overlay
    }

    var canZap: Bool { data.channels.canZap }
    var choosing: Bool { zapper.hasTarget }

    func isPlaying(_ index: Int) -> Bool { index == data.channels.current }

    /// Another stream opens. A channel still being chosen keeps its timer.
    func setData(_ next: TamixLiveData, title newTitle: String) {
        data = next
        title = newTitle
        zapper.setWindow(next.channels)
        if choosing { arm() } else { fillCurrent() }
    }

    func setPrograms(now: TamixProgram?, next: TamixProgram?) {
        data.now = now
        data.next = next
        if !choosing { fillCurrent() }
    }

    func step(_ delta: Int) {
        guard let index = zapper.step(delta) else {
            fillCurrent()
            host?.zapShowBanner(keep: false)
            return
        }
        fillTarget(index)
        host?.zapShowBanner(keep: true)
        arm()
    }

    func cancel() {
        settling?.cancel()
        guard choosing else { return }
        zapper.cancel()
        fillCurrent()
        host?.zapDropped()
    }

    /// The web did not answer: the banner names the channel that plays again.
    func revert() {
        settling?.cancel()
        zapper.revert()
        fillCurrent()
    }

    private func arm() {
        settling?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settle() }
        settling = work
        DispatchQueue.main.asyncAfter(deadline: .now() + TamixZapController.burst, execute: work)
    }

    private func settle() {
        guard let index = zapper.commit() else { return }
        fillTarget(index)
        host?.zapShowBanner(keep: false)
        host?.zapChosen(index, channel: data.channels.channel(at: index))
    }

    /// The channel on its way; its programmes are not known yet.
    private func fillTarget(_ index: Int) {
        if isPlaying(index) {
            fillCurrent()
            return
        }
        let channel = data.channels.channel(at: index)
        overlay.setChannel(number: index + 1, name: channel?.name, logo: channel?.logo, now: nil, next: nil)
    }

    private func fillCurrent() {
        let channels = data.channels
        let channel = channels.channel(at: channels.current)
        overlay.setChannel(
            number: channels.total > 0 ? channels.current + 1 : 0,
            name: title.isEmpty ? channel?.name : title,
            logo: data.logo ?? channel?.logo,
            now: data.now,
            next: data.next
        )
    }
}
