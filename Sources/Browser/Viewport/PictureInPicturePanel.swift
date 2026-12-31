import AppKit
import Graphics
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

/// A floating panel that stays above other windows and shows a video's decoded pictures at the
/// display's rate. It samples the source the page paints from, so it neither decodes nor changes
/// playback. Closing it returns the video to its page alone.
@MainActor
final class PictureInPicturePanel: NSObject, PictureInPicturePresenting, NSWindowDelegate {
    private static let initialWidth: CGFloat = 400
    private static let margin: CGFloat = 20

    private let panel: NSPanel
    private let picture = NSView()
    private let onClose: @MainActor () -> Void
    private var frames: VideoFrameProvider?
    private var link: CADisplayLink?
    private var shownImage: CGImage?
    /// The panel is closing because the document or the viewport asked.
    private var closingQuietly = false

    init(onClose: @escaping @MainActor () -> Void) {
        self.onClose = onClose
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.initialWidth, height: Self.initialWidth * 9 / 16),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        super.init()
        panel.title = "Picture in picture"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 160, height: 90)
        panel.setAccessibilityIdentifier("picture-in-picture")
        panel.delegate = self
        picture.wantsLayer = true
        picture.layer?.backgroundColor = .black
        picture.layer?.contentsGravity = .resizeAspect
        panel.contentView = picture
    }

    func show(_ source: PictureInPictureSource) {
        frames = source.frames
        let size = source.naturalSize
        panel.contentAspectRatio = size
        guard !panel.isVisible else {
            // A new source may have another shape. Keep the width the user chose.
            let width = picture.bounds.width
            panel.setContentSize(NSSize(width: width, height: width * size.height / size.width))
            return
        }
        let width = min(Self.initialWidth, size.width)
        panel.setContentSize(NSSize(width: width, height: width * size.height / size.width))
        if let screen = (NSApp.mainWindow?.screen ?? NSScreen.main)?.visibleFrame {
            panel.setFrameOrigin(
                NSPoint(
                    x: screen.maxX - panel.frame.width - Self.margin,
                    y: screen.minY + Self.margin
                )
            )
        }
        panel.orderFrontRegardless()
        let link = picture.displayLink(target: self, selector: #selector(drawFrame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        drawFrame(link)
    }

    func close() {
        closingQuietly = true
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        link?.invalidate()
        link = nil
        frames = nil
        if !closingQuietly { onClose() }
    }

    @objc private func drawFrame(_ link: CADisplayLink) {
        guard let image = frames?(.now).image, image !== shownImage else { return }
        shownImage = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.layer?.contents = image
        CATransaction.commit()
    }
}
