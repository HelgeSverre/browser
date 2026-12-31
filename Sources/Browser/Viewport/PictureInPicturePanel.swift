import AppKit
import Graphics
import Interface
import Layout
import QuartzCore
import Web

/// Shows a video apart from its page while the page keeps playing it.
@MainActor
protocol PictureInPicturePresenting: AnyObject {
    /// Shows the pictures of a source, in place of those of the source shown before.
    func show(_ source: PictureInPictureSource)
    /// Closes the picture without telling anyone.
    func close()
}

/// What the user does with a picture, for its owner to carry out.
@MainActor
struct PictureInPictureActions {
    /// The user sent the video back to its page.
    var closed: @MainActor () -> Void
    /// The user asked to play or pause. The page runs it, as for its own controls.
    var togglePlayback: @MainActor () -> Void
    /// The picture has a new size in points, which are CSS pixels.
    var resized: @MainActor (CGSize) -> Void
}

/// A floating panel that stays above other windows and shows a video's decoded pictures. It
/// samples the source the page paints from, so it neither decodes nor changes playback. Its own
/// controls show while the pointer is over it.
@MainActor
final class PictureInPicturePanel: NSObject, PictureInPicturePresenting, NSWindowDelegate {
    private static let margin: CGFloat = 20

    /// A panel without a title bar still takes the keys, so Space plays and pauses.
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private let panel: Panel
    private let view: PictureInPictureView
    private let actions: PictureInPictureActions
    private let sampler = FrameSampler()
    private var frames: VideoFrameProvider?
    private var link: CADisplayLink?
    private var reportedSize: CGSize?
    /// The panel is closing because the document or the viewport asked.
    private var closingQuietly = false

    init(actions: PictureInPictureActions) {
        self.actions = actions
        view = PictureInPictureView()
        panel = Panel(
            contentRect: NSRect(origin: .zero, size: PictureInPictureSource.initialWindowSize(for: .zero)),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        super.init()
        panel.title = "Picture in picture"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 160, height: 90)
        panel.setAccessibilityIdentifier("picture-in-picture")
        panel.delegate = self
        panel.contentView = view
        view.onTogglePlayback = { [actions] in actions.togglePlayback() }
        view.onClose = { [weak self] in self?.panel.close() }
    }

    func show(_ source: PictureInPictureSource) {
        frames = source.frames
        panel.contentAspectRatio = source.naturalSize
        guard !panel.isVisible else {
            // A new source may have another shape. Keep the width the user chose.
            let width = view.bounds.width
            let height = (width * source.naturalSize.height / source.naturalSize.width).rounded()
            panel.setContentSize(NSSize(width: width, height: height))
            return
        }
        reportedSize = source.windowSize
        panel.setContentSize(source.windowSize)
        if let screen = (NSApp.mainWindow?.screen ?? NSScreen.main)?.visibleFrame {
            panel.setFrameOrigin(
                NSPoint(x: screen.maxX - panel.frame.width - Self.margin, y: screen.minY + Self.margin)
            )
        }
        panel.orderFrontRegardless()
        let link = view.displayLink(target: self, selector: #selector(sampleFrame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        sampleFrame(link)
    }

    func close() {
        closingQuietly = true
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        link?.invalidate()
        link = nil
        frames = nil
        if !closingQuietly { actions.closed() }
    }

    func windowDidResize(_ notification: Notification) {
        let size = view.bounds.size
        guard panel.isVisible, !closingQuietly, size != reportedSize else { return }
        reportedSize = size
        actions.resized(size)
    }

    /// Each refresh of the display asks for the picture away from the main thread. The main thread
    /// hears back only when there is a new picture or playback started or stopped, so a paused or
    /// slower video costs it nothing. The layer scales the picture, so a new size draws nothing.
    @objc private func sampleFrame(_ link: CADisplayLink) {
        guard let frames else { return }
        sampler.sample(frames) { [weak self] picture in
            guard let self else { return }
            view.show(picture.image, playing: picture.playing)
        }
    }
}

/// Reads a source of pictures on its own queue, one read at a time, and reports the changes.
private final class FrameSampler: @unchecked Sendable {
    struct Picture: @unchecked Sendable {
        var image: CGImage?
        var playing = false
    }

    private let queue = DispatchQueue(label: "picture-in-picture.frames", qos: .userInteractive)
    private let lock = NSLock()
    private var isReading = false
    private var last: Picture?

    func sample(_ frames: @escaping VideoFrameProvider, changed: @escaping @MainActor (Picture) -> Void) {
        let starts = lock.withLock { () -> Bool in
            if isReading { return false }
            isReading = true
            return true
        }
        guard starts else { return }
        queue.async { [self] in
            let (image, playing) = frames(.now)
            let report = lock.withLock { () -> Picture? in
                isReading = false
                // No picture yet keeps the one shown.
                let next = Picture(image: image ?? last?.image, playing: playing)
                if let last, last.image === next.image, last.playing == next.playing { return nil }
                last = next
                return next
            }
            if let report { DispatchQueue.main.async { changed(report) } }
        }
    }
}

/// The picture and, while the pointer is over it, its controls: play or pause in the middle and
/// a button that sends the video back to its page.
@MainActor
final class PictureInPictureView: NSView {
    var onTogglePlayback: @MainActor () -> Void = {}
    var onClose: @MainActor () -> Void = {}

    /// Places its buttons from the top, as the picture does.
    private final class Controls: NSView {
        override var isFlipped: Bool { true }
    }

    private let picture = CALayer()
    let controls: NSView = Controls()
    let playback = PictureButton(side: 48, glyph: 24)
    let back = PictureButton(side: 28, glyph: 14)
    private(set) var isPlaying = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        picture.contentsGravity = .resizeAspect
        picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(picture)
        controls.wantsLayer = true
        controls.alphaValue = 0
        addSubview(controls)
        back.setIcon(.close)
        back.setAccessibilityLabel("Back to page")
        back.setAccessibilityIdentifier("picture-in-picture.back")
        back.action = { [weak self] in self?.onClose() }
        playback.setAccessibilityIdentifier("picture-in-picture.playback")
        playback.action = { [weak self] in self?.onTogglePlayback() }
        controls.addSubview(playback)
        controls.addSubview(back)
        showPlaybackGlyph()
        setAccessibilityIdentifier("picture-in-picture.picture")
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self
            )
        )
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        picture.frame = bounds
        controls.frame = bounds
        playback.setFrameOrigin(
            NSPoint(
                x: ((bounds.width - playback.frame.width) / 2).rounded(),
                y: ((bounds.height - playback.frame.height) / 2).rounded()
            )
        )
        back.setFrameOrigin(NSPoint(x: Space.x8, y: Space.x8))
    }

    /// Shows a new picture or a change of playback.
    func show(_ image: CGImage?, playing: Bool) {
        if picture.contents as AnyObject? !== image { picture.contents = image }
        guard playing != isPlaying else { return }
        isPlaying = playing
        showPlaybackGlyph()
    }

    private func showPlaybackGlyph() {
        playback.setGlyph(isPlaying ? .pause : .play)
        playback.setAccessibilityLabel(isPlaying ? "Pause" : "Play")
    }

    var showsControls: Bool { controls.alphaValue > 0 }

    private func setControls(shown: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15
            controls.animator().alphaValue = shown ? 1 : 0
        }
    }

    override func mouseEntered(with event: NSEvent) { setControls(shown: true) }
    override func mouseExited(with event: NSEvent) { setControls(shown: false) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " ",
            event.modifierFlags.isDisjoint(with: [.command, .control, .option])
        {
            if !event.isARepeat { onTogglePlayback() }
        } else {
            super.keyDown(with: event)
        }
    }
}

/// A round button over the picture with a white glyph, as the page's own centre button has.
@MainActor
final class PictureButton: NSView {
    var action: @MainActor () -> Void = {}
    private let glyph = CALayer()
    private let icon = CAShapeLayer()
    private let glyphSide: CGFloat
    private var isPressed = false { didSet { updateGround() } }

    init(side: CGFloat, glyph glyphSide: CGFloat) {
        self.glyphSide = glyphSide
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        wantsLayer = true
        layer?.cornerRadius = side / 2
        let inset = (side - glyphSide) / 2
        for mark in [glyph, icon] {
            mark.frame = CGRect(x: inset, y: inset, width: glyphSide, height: glyphSide)
            mark.actions = ["contents": NSNull()]
            layer?.addSublayer(mark)
        }
        icon.fillColor = nil
        icon.strokeColor = .white
        icon.lineCap = .round
        icon.lineJoin = .round
        updateGround()
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// Shows one of the glyphs the page's media controls are painted with.
    func setGlyph(_ glyph: ControlGlyph) {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        self.glyph.contents = glyph.image(pixels: Int((glyphSide * scale).rounded()))
        self.glyph.contentsScale = scale
    }

    /// Shows one of the kit's icons, stroked in white.
    func setIcon(_ icon: Icon) {
        self.icon.path = icon.path(side: glyphSide)
        self.icon.lineWidth = icon.lineWidth * glyphSide / Icon.box
    }

    private func updateGround() {
        layer?.backgroundColor = CGColor(gray: isPressed ? 0.28 : 0, alpha: 0.62)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) { isPressed = true }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        if inside { action() }
    }

    override func accessibilityPerformPress() -> Bool {
        action()
        return true
    }
}
