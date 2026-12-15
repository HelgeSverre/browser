import AppKit
import Layout
import Networking
import Rendering
import Web

private struct Frame: Sendable {
    let image: CGImage
    let links: [(rect:CGRect, href:String)]
    let height: Double
}

/// Keep the mutable DOM and device queue off the window's event loop.
private actor Content {
    private let session = BrowserSession()
    private var page: Page?
    private var layout: LayoutEngine?
    private var size: CGSize = .zero
    private lazy var renderer = try? MetalRenderer()

    func navigate(to url: URL) async throws -> (URL,String) {
        let loaded = try await Page.load(url,session:session)
        try Task.checkCancellation()
        page = loaded
        layout = nil
        return (loaded.url,loaded.title)
    }

    func frame(size:CGSize,scale:Double,scroll:Double) throws -> Frame? {
        try Task.checkCancellation()
        guard let page else { return nil }
        if self.size != size || layout == nil {
            layout = LayoutEngine(page.document,css:page.styles,viewport:size,images:page.images,fonts:page.fonts)
            self.size = size
        }
        guard let result = layout?.paint(scroll:scroll) else { return nil }
        try Task.checkCancellation()
        let image = try renderer?.render(result.displayList,scale:scale) ?? SoftwareRenderer.render(result.displayList,scale:scale)
        return Frame(image:image,links:result.links,height:result.contentHeight)
    }
}

@MainActor
private final class Viewport: NSView {
    override var isFlipped: Bool { true }
    var onSize: () -> Void = {}
    var onScroll: (Double) -> Void = { _ in }
    var onLink: (String) -> Void = { _ in }
    var frameData: Frame? {
        didSet {
            layer?.contents = frameData?.image
            window?.invalidateCursorRects(for:self)
        }
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onSize()
    }
    override func viewDidChangeBackingProperties() { onSize() }
    override func scrollWheel(with event:NSEvent) {
        onScroll(-event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 28))
    }
    override func mouseDown(with event:NSEvent) {
        let point = convert(event.locationInWindow, from:nil)
        if let link = frameData?.links.last(where:{ $0.rect.contains(point) }) { onLink(link.href) }
    }
    override func resetCursorRects() {
        for link in frameData?.links ?? [] where link.rect.intersects(bounds) {
            addCursorRect(link.rect.intersection(bounds),cursor:.pointingHand)
        }
    }
}

@main
@MainActor
final class Browser: NSObject, NSApplicationDelegate {
    private let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1280,height:940),
                                  styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
    private let address = NSTextField()
    private let viewport = Viewport()
    private let content = Content()
    private var current: URL?
    private var scroll = 0.0
    private var loading: Task<Void,Never>?
    private var drawing: Task<Void,Never>?
    private var history: [URL] = []
    private var index = -1
    private let back = NSButton()
    private let forward = NSButton()

    static func main() {
        let app = NSApplication.shared
        let delegate = Browser()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification:Notification) {
        let menu = NSMenu()
        for (name,items) in [
            ("Browser",[("Quit Browser","q",#selector(NSApplication.terminate(_:)))]),
            ("Edit",[("Cut","x",#selector(NSText.cut(_:))),("Copy","c",#selector(NSText.copy(_:))),
                     ("Paste","v",#selector(NSText.paste(_:))),("Select All","a",#selector(NSText.selectAll(_:)))]),
            ("Go",[("Open Location","l",#selector(focus)),("Reload","r",#selector(reload)),
                   ("Back","[",#selector(previous)),("Forward","]",#selector(next))])
        ] {
            let submenu = NSMenu(title:name)
            menu.addItem(withTitle:name,action:nil,keyEquivalent:"").submenu = submenu
            for (title,key,action) in items {
                let item = submenu.addItem(withTitle:title,action:action,keyEquivalent:key)
                if name == "Go" { item.target = self }
            }
        }
        NSApp.mainMenu = menu
        let refresh = NSButton()
        for (button,symbol,title,selector) in [
            (back,"chevron.left","Back",#selector(previous)),
            (forward,"chevron.right","Forward",#selector(next)),
            (refresh,"arrow.clockwise","Reload",#selector(reload))
        ] {
            button.image = NSImage(systemSymbolName:symbol,accessibilityDescription:title)
            button.bezelStyle = .toolbar
            button.target = self
            button.action = selector
            button.toolTip = title
            button.isEnabled = button === refresh
        }
        address.placeholderString = "Enter a web address"
        address.bezelStyle = .roundedBezel
        address.target = self
        address.action = #selector(go)
        address.lineBreakMode = .byTruncatingTail
        address.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let bar = NSStackView(views:[back,forward,refresh,address])
        bar.orientation = .horizontal
        bar.spacing = 6
        let root = NSView()
        window.contentView = root
        for view in [bar,viewport] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:10),
            bar.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-10),
            bar.topAnchor.constraint(equalTo:root.topAnchor,constant:8),
            viewport.topAnchor.constraint(equalTo:bar.bottomAnchor,constant:8),
            viewport.leadingAnchor.constraint(equalTo:root.leadingAnchor),
            viewport.trailingAnchor.constraint(equalTo:root.trailingAnchor),
            viewport.bottomAnchor.constraint(equalTo:root.bottomAnchor)
        ])
        viewport.wantsLayer = true
        viewport.layer?.backgroundColor = NSColor.white.cgColor
        viewport.onSize = { [weak self] in self?.redraw() }
        viewport.onScroll = { [weak self] delta in
            guard let self else { return }
            let limit = max(0,(viewport.frameData?.height ?? 0) - viewport.bounds.height)
            let offset = min(limit,max(0,scroll + delta))
            if offset != scroll { scroll = offset; redraw() }
        }
        viewport.onLink = { [weak self] href in
            if let url = URL(string:href,relativeTo:self?.current)?.absoluteURL { self?.navigate(url) }
        }
        window.title = "Browser"
        window.minSize = NSSize(width:360,height:240)
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        address.stringValue = CommandLine.arguments.dropFirst().first(where:{ !$0.hasPrefix("-") }) ?? "https://helgesver.re/"
        go()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication) -> Bool { true }
    @objc private func focus() { address.selectText(nil) }
    @objc private func go() {
        let input = address.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let url = URL(string:input.contains("://") ? input : "https://" + input) else { return }
        navigate(url)
    }
    @objc private func previous() { if index > 0 { navigate(history[index-1],position:index-1) } }
    @objc private func next() { if index+1 < history.count { navigate(history[index+1],position:index+1) } }
    @objc private func reload() { if let current { navigate(current,position:index) } }

    private func navigate(_ url:URL,position:Int? = nil) {
        guard ["http","https"].contains(url.scheme?.lowercased() ?? ""),url.host != nil else { NSSound.beep(); return }
        loading?.cancel()
        window.makeFirstResponder(nil)
        window.title = "Loading…"
        address.stringValue = url.absoluteString
        loading = Task {
            do {
                let (final,title) = try await content.navigate(to:url)
                try Task.checkCancellation()
                if let position { index = position; history[position] = final }
                else {
                    history.removeSubrange((index+1)...)
                    history.append(final)
                    index += 1
                }
                current = final
                back.isEnabled = index > 0
                forward.isEnabled = index+1 < history.count
                window.title = title
                address.stringValue = final.absoluteString
                scroll = 0
                redraw()
            } catch {
                if !Task.isCancelled {
                    window.title = error.localizedDescription
                    if let current { address.stringValue = current.absoluteString }
                }
            }
        }
    }

    private func redraw() {
        drawing?.cancel()
        let size = viewport.bounds.size
        guard size.width > 0 && size.height > 0 else { return }
        drawing = Task {
            do {
                let frame = try await content.frame(size:size,scale:window.backingScaleFactor,scroll:scroll)
                try Task.checkCancellation()
                viewport.frameData = frame
            } catch { if !Task.isCancelled { window.title = error.localizedDescription } }
        }
    }
}
