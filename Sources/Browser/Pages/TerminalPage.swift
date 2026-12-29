import AppKit
import TerminalHost
import TerminalUI

/// Hosts an embedded terminal session inside a browser tab for `about:terminal`.
@MainActor
final class TerminalPage: NSView {
    static let fontSizeRange: ClosedRange<CGFloat> = 8...40
    static let defaultFontSize: CGFloat = 13

    let session: TerminalSession
    let canvas: TerminalCanvasView
    let findBar = TerminalFindBar()
    var onTitle: @MainActor (String) -> Void
    var onOpenLink: @MainActor (URL) -> Void
    var onHoverLink: @MainActor (URL?) -> Void
    var onClose: @MainActor () -> Void
    private var errorBanner: NSTextField?
    private var isClosed = false

    private static func colorScheme(for appearance: NSAppearance) -> TerminalColorScheme {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua ? .light : .standard
    }

    static func loginShell(inheriting environment: [String: String] = ProcessInfo.processInfo.environment)
        -> LaunchSpec
    {
        var launch = LaunchSpec.loginShell(cwd: NSHomeDirectory())
        launch.environment["TERM_PROGRAM"] = "Browser"
        // A noninteractive launcher may suppress color for its own output. Start the
        // new PTY with color enabled, leaving the login shell free to opt out.
        if environment["TERM"] == "dumb", environment["NO_COLOR"]?.isEmpty == false {
            launch.environment["NO_COLOR"] = ""
        }
        return launch
    }

    init(
        runtime: TerminalRuntime,
        onTitle: @escaping @MainActor (String) -> Void,
        onOpenLink: @escaping @MainActor (URL) -> Void,
        onHoverLink: @escaping @MainActor (URL?) -> Void = { _ in },
        onClose: @escaping @MainActor () -> Void
    ) {
        self.onTitle = onTitle
        self.onOpenLink = onOpenLink
        self.onHoverLink = onHoverLink
        self.onClose = onClose
        session = TerminalSession(launch: Self.loginShell(), startsAtFirstGrid: true)
        let rendering = runtime.rendering()
        let initialScheme = Self.colorScheme(for: NSAppearance.currentDrawing())
        let configuration = TerminalViewConfiguration(
            fontSize: Self.defaultFontSize,
            ligatures: false,
            cursorStyle: nil,
            contentInset: 8,
            session: TerminalSessionConfiguration(colors: initialScheme)
        )
        canvas = TerminalCanvasView(
            frame: .zero,
            session: session,
            rendering: rendering,
            clipboard: runtime.clipboard,
            configuration: configuration
        )
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityIdentifier("terminal-page")
        addSubview(canvas)
        addSubview(findBar)
        canvas.attach(findBar: findBar)
        canvas.showsLinkTargetPreview = false
        canvas.onHoverLink = { [weak self] url in self?.onHoverLink(url) }
        nextKeyView = canvas

        if rendering == nil {
            showError(runtime.renderingError ?? "Metal renderer unavailable")
        }

        canvas.onTitle = { [weak self] title in self?.onTitle(title) }
        canvas.onOpenLink = { [weak self] url in
            guard let self else { return false }
            self.onOpenLink(url)
            return true
        }
        session.onLaunchFailure = { [weak self] failure in
            self?.showError("Failed to start shell: \(failure)")
        }
        session.onEnd = { [weak self] end in
            if end.closesPane {
                self?.onClose()
            }
        }
        session.onStatus = { status in
            fputs("[about:terminal] \(status)\n", stderr)
        }
    }

    func clearHostCallbacks() {
        onTitle = { _ in }
        onOpenLink = { _ in }
        onHoverLink = { _ in }
        onClose = {}
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    func updateAppearanceColors() {
        let scheme = Self.colorScheme(for: effectiveAppearance)
        var config = canvas.configuration
        guard config.session.colors != scheme else { return }
        config.session.colors = scheme
        canvas.apply(config)
    }

    override func layout() {
        super.layout()
        canvas.frame = bounds
        findBar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: TerminalFindBar.height)
        positionErrorBanner()
    }

    var isFindVisible: Bool { canvas.isFindVisible }
    var canFindNext: Bool { canvas.canFindNext }
    var canFindPrevious: Bool { canvas.canFindPrevious }

    func openFind() {
        canvas.find(nil)
    }

    func findNext() {
        canvas.findNext(nil)
    }

    func findPrevious() {
        canvas.findPrevious(nil)
    }

    func dismissFind() {
        canvas.dismissFind()
    }

    func canZoom(by delta: CGFloat) -> Bool {
        Self.fontSizeRange.contains(canvas.fontSize + delta)
    }

    func zoom(by delta: CGFloat) {
        guard canZoom(by: delta) else { return }
        if delta > 0 {
            canvas.increaseFont(nil)
        } else if delta < 0 {
            canvas.decreaseFont(nil)
        }
    }

    func resetZoom() {
        canvas.resetFont(nil)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        canvas.detach()
        session.close()
    }

    private func showError(_ message: String) {
        let banner =
            errorBanner
            ?? {
                let field = NSTextField(wrappingLabelWithString: "")
                field.font = .systemFont(ofSize: 13)
                field.textColor = NSColor(
                    srgbRed: 0xf8 / 255.0,
                    green: 0x71 / 255.0,
                    blue: 0x71 / 255.0,
                    alpha: 1
                )
                field.backgroundColor = NSColor(
                    srgbRed: 0x1b / 255.0,
                    green: 0x1c / 255.0,
                    blue: 0x1f / 255.0,
                    alpha: 1
                )
                field.drawsBackground = true
                field.alignment = .center
                addSubview(field)
                errorBanner = field
                return field
            }()
        banner.stringValue = message
        positionErrorBanner()
    }

    private func positionErrorBanner() {
        guard let banner = errorBanner else { return }
        let width = min(max(200, bounds.width - 32), 640)
        let size = banner.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude))
        let height = ceil(size.height) + 16
        banner.frame = NSRect(
            x: (bounds.width - width) / 2,
            y: max(16, (bounds.height - height) / 2),
            width: width,
            height: height
        )
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Terminal" }
    override func accessibilityChildren() -> [Any]? { [canvas, findBar] }
}
