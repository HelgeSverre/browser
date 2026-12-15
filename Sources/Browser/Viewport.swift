import AppKit
import Layout
import Metal
import Networking
import Rendering
import Web

struct FrameRequest: Sendable, Equatable {
    let size: CGSize
    let scale: Double
    let scroll: Double
}

struct Frame: Sendable {
    let image: CGImage?
    let links: [(rect: CGRect, href: String)]
    let height: Double
    let request: FrameRequest
}

/// Keep the mutable DOM, layout tree and device queue off the window's event loop.
actor Content {
    private let session = BrowserSession()
    private var page: Page?
    private var layout: LayoutEngine?
    private var pendingFragment: String?
    private var activeURL: URL?
    private var renderer: MetalRenderer?

    func navigate(to url: URL, reload: Bool = false) async throws -> (URL, String) {
        if !reload, let page, let activeURL,
            (activeURL.fragment != nil || url.fragment != nil),
            activeURL.absoluteString.split(separator: "#", maxSplits: 1).first ==
                url.absoluteString.split(separator: "#", maxSplits: 1).first {
            pendingFragment = url.fragment
            self.activeURL = url
            return (url, page.title)
        }
        let loaded = try await Page.load(url, session: session)
        try Task.checkCancellation()
        page = loaded
        layout = nil
        pendingFragment = loaded.url.fragment ?? url.fragment
        var final = URLComponents(url: loaded.url, resolvingAgainstBaseURL: true)
        if final?.fragment == nil, let fragment = url.fragment(percentEncoded: false) { final?.fragment = fragment }
        let resolved = final?.url ?? loaded.url
        activeURL = resolved
        return (resolved, loaded.title)
    }

    func frame(for request: FrameRequest, target: WindowTarget?) throws -> Frame? {
        try Task.checkCancellation()
        guard let page else { return nil }
        if let layout {
            layout.resize(to: request.size)
        } else {
            layout = page.makeLayout(viewport: request.size)
        }
        guard let layout else { return nil }
        try Task.checkCancellation()
        let limit = max(0, layout.contentHeight - request.size.height)
        let desired = pendingFragment.map { layout.scrollOffset(forFragment: $0) } ?? request.scroll
        let offset = min(limit, max(0, desired))
        pendingFragment = nil
        let result = layout.paint(scroll: offset, scale: request.scale)
        let image: CGImage?
        if let target {
            let gpu = try renderer ?? MetalRenderer(displaying: target)
            renderer = gpu
            try gpu.render(result.displayList, scale: request.scale, into: target)
            image = nil
        } else {
            image = try SoftwareRenderer.render(result.displayList, scale: request.scale)
        }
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
    private let gpu: CAMetalLayer? = {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.presentsWithTransaction = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.contentsGravity = .topLeft
        return layer
    }()
    var onLink: (String) -> Void = { _ in }
    var onError: (Error) -> Void = { _ in }
    private(set) var frameData: Frame?
    private(set) var drawing: Task<Void, Never>?
    private var pending: FrameRequest?
    private var active: FrameRequest?
    private var scroll = 0.0
    private var hasPage = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layerContentsPlacement = .topLeft
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.masksToBounds = true
        surface.contentsGravity = .topLeft
        layer?.addSublayer(surface)
        if let gpu { surface.addSublayer(gpu) }
    }

    required init?(coder: NSCoder) { nil }

    func startPage() {
        drawing?.cancel()
        drawing = nil
        active = nil
        pending = nil
        scroll = 0
        frameData = nil
        hasPage = true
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
        guard hasPage, size.width > 0, size.height > 0 else { return }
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
                    let drawable = drawable(for: request)
                    let frame = try await content.frame(for: request, target: drawable.map(WindowTarget.init))
                    guard !Task.isCancelled else { return }
                    if let frame { present(frame, on: drawable) }
                } catch {
                    guard !Task.isCancelled else { return }
                    onError(error)
                }
                active = nil
            }
            drawing = nil
        }
    }

    private func drawable(for request: FrameRequest) -> (any CAMetalDrawable)? {
        guard let gpu else { return nil }
        let pixels = CGSize(
            width: ceil(request.size.width * request.scale),
            height: ceil(request.size.height * request.scale))
        guard pixels.width <= 16_384, pixels.height <= 16_384,
            pixels.width * pixels.height <= 67_108_864
        else { return nil }
        if gpu.drawableSize != pixels { gpu.drawableSize = pixels }
        return gpu.nextDrawable()
    }

    private func present(_ frame: Frame, on drawable: (any CAMetalDrawable)?) {
        frameData = frame
        if pending == nil { scroll = frame.request.scroll }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.contentsScale = frame.request.scale
        surface.frame = CGRect(origin: .zero, size: frame.request.size)
        surface.contents = frame.image
        gpu?.isHidden = drawable == nil
        gpu?.contentsScale = frame.request.scale
        gpu?.frame = surface.bounds
        drawable?.present()
        CATransaction.commit()
        window?.invalidateCursorRects(for: self)
    }
}
