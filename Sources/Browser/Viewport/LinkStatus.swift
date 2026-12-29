import AppKit
import Interface
import Layout
import Web

/// Shows the address of the link under the pointer in a pill laid over the bottom of the page area.
///
/// The pill shows at once when the pointer enters a link and follows it from link to link. When the
/// pointer leaves every link it stays for `StatusPillStyle.hideDelay`, so moving on to the next link
/// does not make it flicker, then fades. It hides at once when the page under it goes away: on
/// navigation, on a tab switch and for an internal page. The area it is laid over is not flipped.
@MainActor
final class LinkStatus {
    enum Phase {
        case hidden, shown
        /// The pointer left the link and the delay runs.
        case leaving
        case fading
    }

    let pill = StatusPill()
    /// Keeps the delay and the fade. Tests end them by hand.
    var scheduler: any DelayScheduler = RunLoopScheduler()
    private(set) var phase = Phase.hidden
    /// The address shown, also while it fades.
    private(set) var address: LinkAddress?
    private var pending: DelayedWork?
    /// The pointer in the coordinates of the area the pill is laid over.
    private var pointer: NSPoint?
    /// The part of the area the pill keeps to, such as one pane of a split. Nil is the whole area.
    var region: NSRect? {
        didSet { if region != oldValue, phase != .hidden { place() } }
    }

    init() {
        pill.isHidden = true
    }

    /// The pointer is over a link that opens `url`, at `pointer` in the coordinates of the area the
    /// pill is laid over.
    func show(_ url: URL, pointer: NSPoint) {
        pending?.cancel()
        pending = nil
        let address = LinkAddress(url)
        if address != self.address {
            self.address = address
            pill.prefix = address.scheme
            pill.primary = address.host
            pill.tail = address.rest
        }
        self.pointer = pointer
        stopFading()
        pill.isHidden = false
        phase = .shown
        place()
    }

    /// The pointer left every link: the pill stays a moment, then fades.
    func withdraw() {
        guard phase == .shown else { return }
        phase = .leaving
        pending = scheduler.schedule(after: StatusPillStyle.hideDelay) { [weak self] in self?.fade() }
    }

    /// Hides the pill at once, as the page under it is going away.
    func hide() {
        pending?.cancel()
        pending = nil
        guard phase != .hidden else { return }
        phase = .hidden
        address = nil
        pointer = nil
        stopFading()
        pill.isHidden = true
    }

    /// Puts the pill at the bottom leading corner of its area, or at the trailing corner when the
    /// pointer is where it would be.
    private func place() {
        guard let area = pill.superview else { return }
        let frame = StatusPillPlacement.frame(
            width: pill.fittingSize.width,
            in: region ?? area.bounds,
            avoiding: pointer
        )
        pill.frame = frame
        // A resized page keeps the pill in its corner.
        pill.autoresizingMask =
            frame.midX > (region ?? area.bounds).midX
            ? [.minXMargin, .maxYMargin] : [.maxXMargin, .maxYMargin]
    }

    private func fade() {
        pending = nil
        guard phase == .leaving else { return }
        phase = .fading
        NSAnimationContext.runAnimationGroup { context in
            context.duration = StatusPillStyle.fadeDuration
            pill.animator().alphaValue = 0
        }
        pending = scheduler.schedule(after: StatusPillStyle.fadeDuration) { [weak self] in self?.hide() }
    }

    private func stopFading() {
        pill.layer?.removeAllAnimations()
        pill.alphaValue = 1
    }
}
