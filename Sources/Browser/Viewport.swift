import AppKit
import Layout
import Networking
import Rendering
import Web

struct FrameRequest: Sendable, Equatable {
    let size: CGSize
    let scale: Double
    let scroll: Double
}

struct Frame: Sendable {
    let image: CGImage
    let links: [(rect: CGRect, href: String)]
    let height: Double
    let request: FrameRequest
}

/// Keep the mutable DOM, layout tree and device queue off the window's event loop.
actor Content {
    private let session = BrowserSession()
    private var page: Page?
    private var layout: LayoutEngine?
    private lazy var renderer = try? MetalRenderer()

    func navigate(to url: URL) async throws -> (URL, String) {
        let loaded = try await Page.load(url, session: session)
        try Task.checkCancellation()
        page = loaded
        layout = nil
        return (loaded.url, loaded.title)
    }

    func frame(for request: FrameRequest) throws -> Frame? {
        try Task.checkCancellation()
        guard let page else { return nil }
        if let layout {
            layout.resize(to: request.size)
        } else {
            layout = LayoutEngine(
                page.document, css: page.styles, viewport: request.size,
                images: page.images, fonts: page.fonts)
        }
        guard let layout else { return nil }
        try Task.checkCancellation()
        let limit = max(0, layout.contentHeight - request.size.height)
        let offset = min(limit, max(0, request.scroll))
        let result = layout.paint(scroll: offset)
        let image =
            try renderer?.render(result.displayList, scale: request.scale)
            ?? SoftwareRenderer.render(result.displayList, scale: request.scale)
        return Frame(
            image: image, links: result.links, height: result.contentHeight,
            request: FrameRequest(size: request.size, scale: request.scale, scroll: offset))
    }
}

/// Keep the last rendered bitmap at its natural point size until reflow finishes.
/// Only one paint runs at a time. During a long drag the newest geometry replaces
/// pending work, without cancelling every intermediate frame before presentation.
@MainActor
final class Viewport: NSView {
    override var isFlipped: Bool { true }
    let content = Content()
    let surface = CALayer()
    var onLink: (String) -> Void = { _ in }
    var onError: (Error) -> Void = { _ in }
    private(set) var frameData: Frame?
    private(set) var drawing: Task<Void, Never>?
    private var pending: FrameRequest?
    private var active: FrameRequest?
    private var scroll = 0.0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layerContentsPlacement = .topLeft
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.masksToBounds = true
        surface.contentsGravity = .topLeft
        layer?.addSublayer(surface)
    }

    required init?(coder: NSCoder) { nil }

    func startPage() {
        drawing?.cancel()
        drawing = nil
        active = nil
        pending = nil
        scroll = 0
        frameData = nil
        requestFrame()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        requestFrame()
    }

    override func layout() {
        super.layout()
        requestFrame()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestFrame()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        requestFrame()
    }

    func scroll(by delta: Double) {
        let limit = max(0, (frameData?.height ?? 0) - bounds.height)
        let offset = min(limit, max(0, scroll + delta))
        guard offset != scroll else { return }
        scroll = offset
        requestFrame()
    }

    override func scrollWheel(with event: NSEvent) {
        scroll(by: -event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 28))
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let link = frameData?.links.last(where: { $0.rect.contains(point) }) { onLink(link.href) }
    }

    override func resetCursorRects() {
        for link in frameData?.links ?? [] where link.rect.intersects(bounds) {
            addCursorRect(link.rect.intersection(bounds), cursor: .pointingHand)
        }
    }

    private func requestFrame() {
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let request = FrameRequest(size: size, scale: Double(window?.backingScaleFactor ?? 1), scroll: scroll)
        if let active {
            pending = active == request ? nil : request
            return
        }
        if frameData?.request == request {
            pending = nil
            return
        }
        guard pending != request else { return }
        pending = request
        guard drawing == nil else { return }
        drawing = Task { [weak self] in
            guard let self else { return }
            while let request = pending {
                pending = nil
                active = request
                do {
                    let frame = try await content.frame(for: request)
                    guard !Task.isCancelled else { return }
                    if let frame { present(frame) }
                } catch {
                    guard !Task.isCancelled else { return }
                    onError(error)
                }
                active = nil
            }
            drawing = nil
        }
    }

    private func present(_ frame: Frame) {
        frameData = frame
        if pending == nil { scroll = frame.request.scroll }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.contentsScale = frame.request.scale
        surface.frame = CGRect(origin: .zero, size: frame.request.size)
        surface.contents = frame.image
        CATransaction.commit()
        window?.invalidateCursorRects(for: self)
    }
}
