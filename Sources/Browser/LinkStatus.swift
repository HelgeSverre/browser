import AppKit
import Interface
import Layout
import Web

/// A link's address split as the pill that shows it draws it: the scheme, the host and the rest.
struct LinkAddress: Equatable, Sendable {
    /// The scheme with what separates it from the rest, as `https://` or `mailto:`.
    var scheme: String
    /// The host with its port, drawn in the primary colour. For an address without a host, such as
    /// `mailto:`, everything after the scheme.
    var host: String
    /// The path, query and fragment.
    var rest: String

    /// The address as the pill reads.
    var text: String { scheme + host + rest }
}

extension LinkAddress {
    /// Splits an absolute address, leaving out the user name and password. A script address shows
    /// only its scheme, never its code.
    init(_ url: URL) {
        let text = url.absoluteString
        guard let colon = text.firstIndex(of: ":") else {
            self.init(scheme: "", host: text, rest: "")
            return
        }
        let name = text[..<colon].lowercased()
        let remainder = text[text.index(after: colon)...]
        if name == "javascript" {
            self.init(scheme: "javascript:", host: "", rest: "")
        } else if remainder.hasPrefix("//") {
            let afterSlashes = remainder.dropFirst(2)
            let end = afterSlashes.firstIndex { "/?#".contains($0) } ?? afterSlashes.endIndex
            let authority = afterSlashes[..<end]
            let host =
                authority.lastIndex(of: "@").map { authority[authority.index(after: $0)...] } ?? authority
            self.init(scheme: name + "://", host: String(host), rest: String(afterSlashes[end...]))
        } else {
            self.init(scheme: name + ":", host: String(remainder), rest: "")
        }
    }
}

/// The link under the pointer in a viewport.
struct LinkHover: Equatable {
    /// The link's address as the document wrote it.
    let href: String
    /// Where the pointer is, in the viewport's coordinates.
    let point: CGPoint
}

extension Frame {
    /// The link the pointer at `point` is over, when the region it hit belongs to one. A link
    /// inside an embedded document is not reported: its regions stay with that document.
    func linkHover(over hit: DocumentHitRegion?, at point: CGPoint) -> LinkHover? {
        let cssPoint = request.zoom.cssPoint(for: point)
        guard
            hit?.documentID == documentID,
            let id = hitRegions.last(where: { $0.contains(cssPoint) })?.linkID,
            let link = links.first(where: { $0.nodeID == id })
        else { return nil }
        return LinkHover(href: link.href, point: point)
    }
}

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
            in: area.bounds,
            avoiding: pointer
        )
        pill.frame = frame
        // A resized page keeps the pill in its corner.
        pill.autoresizingMask =
            frame.midX > area.bounds.midX ? [.minXMargin, .maxYMargin] : [.maxXMargin, .maxYMargin]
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

extension BrowserWindow {
    /// Shows the address of the link under the pointer in `tab`'s document while the tab is selected.
    func showLinkAddresses(of tab: BrowserTab) {
        tab.viewport.onLinkHover = { [weak self, weak tab] hover in
            guard let self, let tab, tab === selectedTab, tab.page == nil else { return }
            guard let hover, let url = tab.destination(of: hover.href), let area = linkStatus.pill.superview
            else {
                linkStatus.withdraw()
                return
            }
            linkStatus.show(url, pointer: area.convert(hover.point, from: tab.viewport))
        }
    }
}
