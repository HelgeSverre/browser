import CSS
import DOM
import Foundation
import Graphics
import HTML
import ImageIO
import JavaScript
import Layout
import Networking

/// Page-local resources and DOM. No device state or global browsing history.
public final class Page {
    public let document: Node
    private let location: DocumentLocation
    public var url: URL { location.url }
    private let inheritedBaseURL: URL?
    var baseHref: String?

    var linkBaseURL: URL {
        let fallback = inheritedBaseURL ?? url
        guard let href = baseHref, let base = URLRecord.resolve(href, relativeTo: fallback),
            base.scheme != "javascript", base.scheme != "data"
        else { return fallback }
        return base
    }

    package var history: NavigationHistory { location.history }
    public let navigationContext: NavigationContext
    private let scriptingEnabled: Bool
    private let interaction: DocumentInteraction
    let audio = DocumentAudio()
    // Native observers can subscribe before script and frame loads start dispatching events.
    private(set) lazy var windowTarget = DOMEventTarget()
    private(set) var scripts: ScriptBridge?
    private(set) var clientGeometry: ClientGeometry?
    private var formControlsChanged = false
    private var promptResources: Resources?
    private var navigation: DocumentNavigation?
    public private(set) var diagnostics: [PageDiagnostic] = []
    package private(set) var console = PageConsole()
    private var runtimeFailures: [PageDiagnostic.RuntimeFailure] = []
    let authorSheets: DocumentStyleSheets
    public var styles: String { authorSheets.current.text }
    private struct SheetCacheKey: Equatable {
        let identifier: ObjectIdentifier
        let css: String
    }

    private var parsedAuthorSheets: [ObjectIdentifier: (css: String, sheet: ParsedAuthorStyleSheet)] = [:]
    private var composedSheet: (inputs: [SheetCacheKey], sheet: StyleSheet)?
    private var layeredSheet: (source: String, sheet: StyleSheet)?
    private var shadowSheets: [[String]: StyleSheet] = [:]
    package private(set) var authorSheetParseCount = 0
    private(set) var screenMetrics = ScreenMetrics(size: .zero)
    private var viewportWidth: Double = 0
    private var computedStyleInputs: (selectors: UInt64, sheets: UInt64, width: Double) = (0, 0, 0)
    private var computedStyles: [ObjectIdentifier: [String: String]] = [:]
    private let scrollOffsets = ElementScrollOffsets()
    package var workerScriptLoader: WorkerScriptLoader?
    private(set) var framePolicy: ScriptPolicy?
    private(set) var permitsScripting = false
    private(set) var sandboxedOrigin = false
    private(set) var frameClock: @Sendable () -> ContinuousClock.Instant = { .now }
    private var timeOrigin: ContinuousClock.Instant?
    let inlineFrameContext: InlineFrameContext
    var inlineFrames: [ObjectIdentifier: InlineFrameDocument] = [:]

    private var styleSheet: StyleSheet {
        let snapshot = authorSheets.current
        let main = documentStyleSheet(snapshot)
        // Shadow roots sharing the same ordered sources can share the parsed
        // cascade. Selector matching still happens against each actual tree.
        var active: [[String]: StyleSheet] = [:]
        var scopes: [ObjectIdentifier: StyleSheet] = [:]
        for (id, shadow) in snapshot.shadows {
            let sources = shadow.inputs.map(\.css)
            let sheet =
                active[sources] ?? shadowSheets[sources]?.resized(to: viewportWidth)
                ?? LayoutEngine.styleSheet(
                    authorSources: sources,
                    scriptingEnabled: scriptingEnabled,
                    viewportWidth: viewportWidth
                )
            active[sources] = sheet
            scopes[id] = sheet
        }
        shadowSheets = active
        return scopes.isEmpty ? main : main.withShadowSheets(scopes)
    }

    private func documentStyleSheet(_ snapshot: DocumentStyleSheets.Snapshot) -> StyleSheet {
        let inputs = snapshot.inputs.map { SheetCacheKey(identifier: $0.identifier, css: $0.css) }
        var active = Set<ObjectIdentifier>()
        let parsed = snapshot.inputs.map { input -> ParsedAuthorStyleSheet in
            active.insert(input.identifier)
            if let cached = parsedAuthorSheets[input.identifier], cached.css == input.css {
                return cached.sheet
            }
            let source = input.source
            var warnings = 0
            let sheet = StyleSheet.parseAuthorSheet(input.css, viewportWidth: viewportWidth) {
                [console, url] name, line, column in
                // Media wrappers, rewritten URLs and CSSOM edits have no source map.
                var position: PageConsole.Position?
                guard warnings < 32 else { return }
                warnings += 1
                if let source, input.css == source.source, !source.rebased {
                    if let href = source.href {
                        position = .init(address: href.absoluteString, line: line, column: column)
                    } else if let start = source.node.sourceStart {
                        position = .init(
                            address: url.absoluteString,
                            line: start.line + line - 1,
                            column: line == 1 ? start.column + column - 1 : column
                        )
                    }
                }
                console.append(
                    .warn,
                    .diagnostic,
                    "Unsupported CSS property: \(jsDisplayText(name, limit: 128))",
                    category: .css,
                    position: position
                )
            }
            parsedAuthorSheets[input.identifier] = (input.css, sheet)
            authorSheetParseCount += 1
            return sheet
        }
        parsedAuthorSheets = parsedAuthorSheets.filter { active.contains($0.key) }

        if parsed.contains(where: \.hasLayers) {
            let source = snapshot.text
            if let layeredSheet, layeredSheet.source == source {
                return layeredSheet.sheet.resized(to: viewportWidth)
            }
            let sheet = LayoutEngine.styleSheet(
                authorSources: snapshot.inputs.map(\.css),
                scriptingEnabled: scriptingEnabled,
                viewportWidth: viewportWidth
            )
            layeredSheet = (source, sheet)
            return sheet
        }
        if let composedSheet, composedSheet.inputs == inputs {
            return composedSheet.sheet.resized(to: viewportWidth)
        }
        let sheet = LayoutEngine.styleSheet(
            authorSheets: parsed,
            scriptingEnabled: scriptingEnabled,
            viewportWidth: viewportWidth
        )
        composedSheet = (inputs, sheet)
        return sheet
    }

    /// Resolves the element's author and user-agent cascade at the current
    /// viewport. Script-visible computed style reads the same cascade that
    /// layout will use for its next paint.
    private func computedStyle(for node: Node) -> [String: String] {
        let inputs = (document.selectorRevision, authorSheets.revision, viewportWidth)
        if computedStyleInputs != inputs {
            computedStyles.removeAll(keepingCapacity: true)
            computedStyleInputs = inputs
        }
        let id = ObjectIdentifier(node)
        if let cached = computedStyles[id] { return cached }
        var inherited: [String: String] = [:]
        let sheet = styleSheet
        for ancestor in node.flatTreeElementAncestors.reversed() {
            inherited = sheet.style(for: ancestor, inheriting: inherited)
        }
        // Only the connected tree guarantees that removal invalidates the
        // identifier before another node can reuse it.
        if node.root(composed: false) === document {
            if computedStyles.count == 16 { computedStyles.removeAll(keepingCapacity: true) }
            computedStyles[id] = inherited
        }
        return inherited
    }
    public private(set) var images: [String: DecodedImage] = [:]
    private var responsiveImages: [ResponsiveImage: DecodedImage] = [:]
    private var decodedImages: [URL: DecodedImage] = [:]
    public private(set) var icon: CGImage?
    private var documentIcons: DocumentIcons?
    package var iconUpdates: AsyncStream<CGImage?>? { documentIcons?.updates }
    private var loadedFonts: [LoadedFont] = []
    public var fonts: [String: [Data]] {
        Dictionary(grouping: loadedFonts, by: \.family).mapValues { $0.map(\.data) }
    }
    public var title: String {
        document.documentTitle ?? url.absoluteString
    }

    /// Fixed text suitable for a development window. It exposes categories only.
    public var diagnosticSummary: String? {
        guard !diagnostics.isEmpty else { return nil }
        return diagnostics.map(\.summary).joined(separator: ", ")
    }

    /// Only explicitly requested diagnostics include the runtime error classes.
    package var detailedDiagnosticSummary: String? {
        guard !runtimeFailures.isEmpty else { return diagnosticSummary }
        return diagnostics.map { diagnostic in
            guard diagnostic == .scriptRuntimeFailure else { return diagnostic.summary }
            let names = runtimeFailures.map(\.rawValue).joined(separator: ", ")
            return "\(diagnostic.summary) (\(names))"
        }.joined(separator: ", ")
    }

    public convenience init(
        html: String,
        url: URL,
        scripting: Bool = true,
        navigationContext: NavigationContext = .sameSite
    ) {
        self.init(
            html: html,
            url: url,
            scripting: scripting,
            navigationContext: navigationContext,
            inlineFrameContext: .root
        )
    }

    init(
        html: String,
        url: URL,
        scripting: Bool,
        navigationContext: NavigationContext,
        inlineFrameContext: InlineFrameContext,
        inheritedBaseURL: URL? = nil
    ) {
        self.document = HTMLParser.parse(html, scriptingEnabled: scripting)
        authorSheets = DocumentStyleSheets(document: document)
        interaction = DocumentInteraction(document: document)
        self.scriptingEnabled = scripting
        location = DocumentLocation(url: url)
        self.navigationContext = navigationContext
        self.inlineFrameContext = inlineFrameContext
        self.inheritedBaseURL = inheritedBaseURL
        document.selectorStateDidChange = { [weak self] requiresLayout in
            self?.clientGeometry?.invalidate()
            if requiresLayout { self?.formControlsChanged = true }
        }
        interaction.focus.isRendered = { [weak self] in self?.isRendered($0) == true }
    }

    /// A script may focus an element before first paint or immediately after
    /// a mutation. Only its ancestor chain needs up-to-date computed styles.
    private func isRendered(_ node: Node) -> Bool {
        var style: [String: String] = [:]
        let sheet = styleSheet
        for element in node.flatTreeElementAncestors.reversed() {
            style = sheet.style(for: element, inheriting: style)
            if style["display"] == "none" { return false }
        }
        return style["display"] != "contents" && !["hidden", "collapse"].contains(style["visibility"])
    }

    deinit { close() }

    /// Detach document-owned listeners and release the script realm on replacement.
    public func close() {
        documentIcons?.close()
        documentIcons = nil
        icon = nil
        images.removeAll()
        decodedImages.removeAll()
        responsiveImages.removeAll()
        audio.close()
        computedStyles.removeAll()
        console.close()
        promptResources = nil
        scripts?.close()
        scripts = nil
        clientGeometry = nil
        closeInlineFrames()
    }

    public func makeLayout(
        viewport: CGSize,
        scale: Double = 1,
        scrollbarStyle: ScrollbarStyle = .overlay
    ) -> LayoutEngine {
        _ = viewportDidResize(to: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        synchronizeDocument()
        let didPaint: ((CGSize, LayoutResult) -> Void)?
        if let observers = scripts?.intersectionObservers, observers.hasTargets {
            didPaint = { [weak observers] viewport, result in
                observers?.update(viewport: viewport, layout: result)
            }
        } else {
            didPaint = nil
        }
        let layout = buildLayout(
            viewport: viewport,
            scale: scale,
            scrollbarStyle: scrollbarStyle,
            didPaint: didPaint
        )
        if let clientGeometry {
            layout.didPresent = clientGeometry.didPresent
            if !inlineFrames.isEmpty {
                layout.didLayoutEmbeddedViewports = { [weak self] viewports in
                    for (id, viewport) in viewports {
                        self?.inlineFrames[id]?.resize(to: viewport)
                    }
                }
            }
        }
        return layout
    }

    // Synchronous script reads can reflow without dispatching resize events or observing a paint.
    private func buildLayout(
        viewport: CGSize,
        scale: Double,
        scrollbarStyle: ScrollbarStyle,
        didPaint: ((CGSize, LayoutResult) -> Void)? = nil
    ) -> LayoutEngine {
        LayoutEngine(
            document,
            sheet: styleSheet,
            viewport: viewport,
            images: images,
            fontSources: loadedFonts,
            scale: scale,
            scrollbarStyle: scrollbarStyle,
            scrollOffsets: scrollOffsets,
            imageProvider: { [responsiveImages] node in
                ResponsiveImage(node).flatMap { responsiveImages[$0] }
            },
            canvasProvider: permitsScripting
                ? { [weak self] node in
                    (CanvasDimensions(node).size, self?.scripts?.canvases.image(for: node))
                } : nil,
            embeddedContentProvider: { [weak self] id, size, scale, scrollbarStyle in
                self?.inlineFrames[id]?.displayList(
                    viewport: size,
                    scale: scale,
                    scrollbarStyle: scrollbarStyle
                )
            },
            didPaint: didPaint
        )
    }

    public func scrollOffset(forFragment fragment: String, viewport: CGSize) -> Double {
        makeLayout(viewport: viewport).scrollOffset(forFragment: fragment)
    }

    package func takeRequestedScroll() -> Double? {
        clientGeometry?.takeRequestedScroll()
    }

    public func layout(
        viewport: CGSize,
        scroll: Double? = nil,
        scale: Double = 1,
        scrollbarStyle: ScrollbarStyle = .overlay
    ) -> LayoutResult {
        let layout = makeLayout(viewport: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        let offset =
            takeRequestedScroll() ?? scroll ?? url.fragment.map { layout.scrollOffset(forFragment: $0) } ?? 0
        return layout.paint(scroll: offset)
    }

    /// Milestones of the current document, including its blocking resources.
    /// A script navigation starts a new document and resets the count.
    public enum LoadProgress: Int, Sendable {
        case requesting, parsed, stylesLoaded, domReady, complete

        public var fraction: Double { Double(rawValue) / Double(Self.complete.rawValue) }
    }

    public typealias ProgressHandler = @Sendable (LoadProgress) async -> Void

    /// A successful handoff leaves the previous document in place.
    public struct DownloadStarted: Error {
        public let download: Download
    }

    /// Interactive callers can start presenting the page before window.load.
    /// A caller needing the completed document may bound the additional wait.
    public static func load(
        _ url: URL,
        source: NavigationSource = .direct,
        session: BrowserSession = BrowserSession(),
        scripting: Bool = true,
        viewport: LayoutViewport? = nil,
        screen: ScreenMetrics? = nil,
        downloadFolder: URL? = nil,
        networkLog: NetworkLog? = nil,
        waitingForLoad timeout: Duration? = nil,
        isolation: isolated (any Actor)? = #isolation,
        progress: @escaping ProgressHandler = { _ in }
    ) async throws -> sending Page {
        try await load(
            url,
            source: source,
            session: session,
            scripting: scripting,
            viewport: viewport,
            screen: screen,
            downloadFolder: downloadFolder,
            networkLog: networkLog,
            history: NavigationHistory(),
            waitingForLoad: timeout,
            isolation: isolation,
            progress: progress
        )
    }

    package static func load(
        _ url: URL,
        source: NavigationSource = .direct,
        session: BrowserSession = BrowserSession(),
        scripting: Bool = true,
        viewport: LayoutViewport? = nil,
        screen: ScreenMetrics? = nil,
        downloadFolder: URL? = nil,
        networkLog: NetworkLog? = nil,
        history: NavigationHistory,
        replacing entry: NavigationHistory.Entry? = nil,
        restoring: Bool = false,
        observeIcons: Bool = false,
        waitingForLoad timeout: Duration? = nil,
        isolation: isolated (any Actor)? = #isolation,
        progress: @escaping ProgressHandler = { _ in }
    ) async throws -> sending Page {
        if let entry, !history.contains(entry) { throw CancellationError() }
        var target = url
        var navigationSource = source
        var attempt: NetworkLog.Navigation?
        defer { attempt?.abort() }
        let maximumScriptNavigations = 8
        for _ in 0...maximumScriptNavigations {
            try Task.checkCancellation()
            attempt = try networkLog?.beginNavigation(replacing: attempt)
            await progress(.requesting)
            let page = try await loadDocument(
                target,
                source: navigationSource,
                session: session,
                scripting: scripting,
                viewport: viewport,
                screen: screen,
                downloadFolder: downloadFolder,
                progress: progress,
                navigation: attempt,
                history: history,
                replacing: entry,
                restoring: restoring,
                waitingForLoad: timeout
            )
            try Task.checkCancellation()
            switch page.navigation {
            case .none, .traverse: break
            case .reload:
                target = page.url
                navigationSource = .scriptReload
                continue
            case .navigate(let next, _):
                target = next
                navigationSource = .initiatedBy(page.url)
                continue
            }
            if !observeIcons { try await page.loadDeclaredIcon() }
            await progress(.complete)
            // Commit on the caller's executor after the final suspension, so
            // a cancelled load cannot retire the page the caller still owns.
            try Task.checkCancellation()
            try attempt?.commit()
            attempt = nil
            if observeIcons { page.updateIcons(in: page.document.descendants) }
            return page
        }
        throw BrowserSessionError.tooManyRedirects
    }

    private static func loadDocument(
        _ url: URL,
        source: NavigationSource,
        session: BrowserSession,
        scripting: Bool,
        viewport: LayoutViewport?,
        screen: ScreenMetrics?,
        downloadFolder: URL?,
        progress: @escaping ProgressHandler,
        navigation: NetworkLog.Navigation?,
        history: NavigationHistory,
        replacing entry: NavigationHistory.Entry?,
        restoring: Bool,
        waitingForLoad timeout: Duration?
    ) async throws -> sending Page {
        let timeOrigin = ContinuousClock.now
        let network = DocumentNetwork(navigation: navigation)
        let initiator: URL? = if case .initiatedBy(let origin) = source { origin } else { nil }
        let inspector = network.source(.document, from: initiator)
        let response: Response
        if url.isFileURL {
            let hop = inspector.begin(url)
            do {
                response = Response(
                    data: try Data(contentsOf: url),
                    url: url,
                    status: 200,
                    mimeType: "text/html"
                )
                hop.finish(response)
            } catch {
                hop.fail(error)
                throw error
            }
        } else {
            response = try await session.navigate(
                to: url,
                source: source,
                downloadFolder: downloadFolder,
                inspector: inspector
            )
            if let download = response.download { throw DownloadStarted(download: download) }
        }
        try Task.checkCancellation()
        guard response.data.count <= 8_388_608 else { throw URLError(.dataLengthExceedsMaximum) }
        let page = Page(
            html: String(decoding: response.data, as: UTF8.self),
            url: response.url,
            scripting: scripting,
            navigationContext: response.navigationContext
        )
        var provisional = history
        provisional.commit(response.url, replacing: entry, restoring: restoring)
        page.location.history = provisional
        await progress(.parsed)
        try await page.prepare(
            response: response,
            session: session,
            viewport: viewport,
            screen: screen,
            network: network,
            progress: progress,
            timeOrigin: timeOrigin,
            waitingForLoad: timeout
        )
        return page
    }

    public func prepare(
        session: BrowserSession,
        scripting: Bool = true,
        viewport: LayoutViewport? = nil,
        screen: ScreenMetrics? = nil,
        policyHeaders: [String] = [],
        referrerHeaders: [String] = [],
        embedderPolicy: String? = nil,
        progress: ProgressHandler = { _ in },
        networkLog: NetworkLog? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) async throws {
        try await withTaskExecutorPreference(DocumentExecutor.shared) {
            try await prepare(
                session: session,
                scripting: scripting,
                viewport: viewport,
                screen: screen,
                policyHeaders: policyHeaders,
                referrerHeaders: referrerHeaders,
                embedderPolicy: embedderPolicy,
                network: DocumentNetwork(navigation: networkLog?.navigate()),
                progress: progress,
                now: now
            )
            try await loadDeclaredIcon()
        }
    }

    func prepare(
        response: Response,
        session: BrowserSession,
        viewport: LayoutViewport?,
        screen: ScreenMetrics?,
        network: DocumentNetwork,
        progress: ProgressHandler = { _ in },
        timeOrigin: ContinuousClock.Instant,
        waitingForLoad timeout: Duration? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) async throws {
        try await withTaskExecutorPreference(DocumentExecutor.shared) {
            try await prepare(
                session: session,
                scripting: scriptingEnabled,
                viewport: viewport,
                screen: screen,
                policyHeaders: response.headerValues(for: "Content-Security-Policy"),
                referrerHeaders: response.headerValues(for: "Referrer-Policy"),
                embedderPolicy: response.headerValues(for: "Cross-Origin-Embedder-Policy").first,
                network: network,
                progress: progress,
                timeOrigin: timeOrigin,
                waitingForLoad: timeout,
                now: now
            )
        }
    }

    private func prepare(
        session: BrowserSession,
        scripting: Bool,
        viewport: LayoutViewport?,
        screen: ScreenMetrics?,
        policyHeaders: [String],
        referrerHeaders: [String],
        embedderPolicy: String?,
        network: DocumentNetwork,
        progress: ProgressHandler = { _ in },
        timeOrigin: ContinuousClock.Instant? = nil,
        waitingForLoad timeout: Duration? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) async throws {
        close()
        // Headless renders use the initial output canvas as a fixed virtual display.
        screenMetrics = screen ?? ScreenMetrics(size: viewport?.size ?? .zero)
        viewportWidth = Double(viewport?.size.width ?? 0)
        console = network.console
        let sandboxPolicies = policyHeaders.flatMap(splitCSPPolicies).compactMap {
            cspDirectives(in: $0)["sandbox"]?.map { $0.lowercased() }
        }
        permitsScripting =
            scriptingEnabled && scripting && sandboxPolicies.allSatisfy { $0.contains("allow-scripts") }
        sandboxedOrigin =
            inlineFrameContext.sandboxedOrigin
            || sandboxPolicies.contains { !$0.contains("allow-same-origin") }
        let elements = document.descendants
        if permitsScripting || elements.contains(where: { $0.isTextEntryControl || $0.isRangeInput }) {
            clientGeometry = ClientGeometry(viewport: viewport) { [weak self] viewport in
                self?.buildLayout(
                    viewport: viewport.size,
                    scale: viewport.scale,
                    scrollbarStyle: viewport.scrollbarStyle
                )
            }
            interaction.focus.textEditing.geometry = clientGeometry
            interaction.rangeInteraction.geometry = clientGeometry
            interaction.focus.textEditing.scrollOffsets = scrollOffsets
            scrollOffsets.didScroll = { [weak clientGeometry] node in clientGeometry?.elementDidScroll(node) }
        }
        frameClock = now
        self.timeOrigin = timeOrigin ?? now()
        var resources = Resources(base: url, session: session, network: network)
        // A fresh console must see warnings even when preparing the same DOM again.
        parsedAuthorSheets.removeAll()
        authorSheets.begin(elements)
        let needsScripts =
            permitsScripting
            && elements.contains {
                ($0.tag == "script" && $0.scriptKind != nil) || ScriptBridge.hasContentHandler($0)
            }
        let sheets = Set(
            elements.compactMap { node in
                DocumentStyleSheets.Link(node)?.href
            }
        )
        let fetched = try await resources.fetch(sheets, kind: { _ in .styleSheet }).filter {
            Self.supportsStyleSheet($0.value)
        }
        await progress(.stylesLoaded)
        if fetched.count != sheets.count { record(.resourceLoadFailure) }
        var policy = ScriptPolicy(
            documentURL: url,
            headerValues: policyHeaders,
            embedderPolicy: embedderPolicy,
            ancestorURLs: inlineFrameContext.ancestorURLs
        )
        policy.network = network
        if let referrer = ReferrerPolicy.last(in: referrerHeaders) { policy.referrerPolicy = referrer }
        let bridge = needsScripts ? try installScripts(policy: policy, session: session) : nil
        var deferred: [(Node, DocumentScript, ScriptPolicy)] = []
        var original = elements.makeIterator()
        var inserted: [Node] = []
        while let node = inserted.popLast() ?? original.next() {
            try Task.checkCancellation()
            bridge?.installContentHandlers(on: node)
            switch node.tag {
            case "style":
                activateStyleSheet(node)
            case "link":
                var externalSheet: DocumentStyleSheets.Sheet?
                if let path = DocumentStyleSheets.Link(node)?.href,
                    let response = fetched[path]
                {
                    externalSheet = try styleSheet(for: node, response: response)
                }
                activateStyleSheet(node, externalSheet: externalSheet)
            case "meta":
                if let bridge {
                    bridge.policy.applyParserPolicy(node)
                } else {
                    policy.applyParserPolicy(node)
                }
            case "script":
                guard let bridge, let script = node.prepareScript(in: document, parser: true) else { break }
                if script.deferred {
                    deferred.append((node, script, bridge.policy))
                } else {
                    let pending = try await executeParserScript(
                        script,
                        at: node,
                        using: bridge,
                        resources: &resources
                    )
                    inserted.append(contentsOf: pending.reversed())
                }
            default: break
            }
        }
        guard !authorSheets.current.exceededLimit else { throw URLError(.dataLengthExceedsMaximum) }
        try await runTask(using: bridge, session: session) {
            bridge?.readyState = .interactive
            try document.dispatchEvent(DOMEvent(type: "readystatechange"))
        }
        if let bridge {
            for (node, script, policy) in deferred where node.nodeDocument === document {
                try await execute(
                    script,
                    at: node,
                    using: bridge,
                    policy: policy,
                    resources: &resources
                )
            }
        }
        try await runTask(using: bridge, session: session) {
            if inlineFrameContext.ancestorURLs.isEmpty { network.navigation?.markDOMContentLoaded() }
            try document.dispatchEvent(DOMEvent(type: "DOMContentLoaded", bubbles: true))
        }
        await progress(.domReady)
        // Frame load events are observable by the embedding document and must
        // precede its final load event. Meta CSP above has already updated the
        // policy supplied to each child loader.
        framePolicy = bridge?.policy ?? policy
        let loadDeadline = timeout.map { ContinuousClock.now + $0 }
        startFrameNavigations(using: session)
        do {
            try await waitForLoad(.frames, using: session, until: loadDeadline)
        } catch {
            closeInlineFrames()
            throw error
        }
        resources.base = url
        try await loadAssets(using: &resources, viewport: viewport)
        if let bridge { updateImages(using: bridge) }
        let complete = { [weak self, weak bridge] in
            guard let self else { return }
            bridge?.readyState = .complete
            try document.dispatchEvent(DOMEvent(type: "readystatechange"))
            if inlineFrameContext.ancestorURLs.isEmpty { network.navigation?.markLoad() }
            try bridge?.windowTarget.dispatchEvent(DOMEvent(type: "load"), targetOverride: document)
        }
        if let bridge, bridge.scriptLoader.delaysLoad || bridge.imageRequests.hasEvents {
            bridge.pendingLoad = (
                framesReady: { [weak self] in self?.inlineFrames.values.contains(where: \.isLoading) == false
                },
                dispatch: complete
            )
        } else {
            try await runTask(using: bridge, session: session, complete)
        }
        startFrameNavigations(using: session)
        navigation = location.takeRequest()
        location.scrollToFragment = nil
        if bridge?.location.rejected == true { record(.navigationPolicyRejected) }
        if permitsScripting && bridge == nil { promptResources = resources }
        bridge?.scriptLoader.resources = resources
        if let bridge {
            updateImages(using: bridge)
            bridge.scriptLoader.startPending(policy: bridge.policy, now: bridge.timers.now)
        }
        if let loadDeadline, navigation == nil {
            try await waitForLoad(.window, using: session, until: loadDeadline)
        }
        if inlineFrameContext.ancestorURLs.isEmpty {
            documentIcons = DocumentIcons(
                resources: resources,
                policy: bridge?.policy ?? policy,
                scale: viewport?.scale ?? 1
            )
        }
    }

    private func styleSheet(for node: Node, response: Response) throws -> DocumentStyleSheets.Sheet {
        let original = String(decoding: response.data, as: UTF8.self)
        let source = try Self.rebaseStyleSheet(original, at: response.url)
        let sameOrigin =
            !response.crossedOrigin
            && (url.isFileURL
                ? response.url.isFileURL && response.url.host == url.host
                : HTTPOrigin(url).map { $0 == HTTPOrigin(response.url) } ?? false)
        return DocumentStyleSheets.Sheet(
            node: node,
            source: source,
            href: response.url,
            originClean: response.isCORS || sameOrigin,
            rebased: source != original
        )
    }

    private func activateStyleSheet(_ node: Node, externalSheet: DocumentStyleSheets.Sheet? = nil) {
        authorSheets.activate(node, externalSheet: externalSheet)
        clientGeometry?.invalidate()
    }

    private func installScripts(policy: ScriptPolicy, session: BrowserSession) throws -> ScriptBridge {
        let bridge = ScriptBridge(
            document: document,
            windowTarget: windowTarget,
            authorSheets: authorSheets,
            url: url,
            location: location,
            policy: policy,
            now: frameClock,
            timeOrigin: timeOrigin,
            focus: interaction.focus,
            audio: audio,
            clientGeometry: clientGeometry,
            screen: screenMetrics,
            computedStyle: { [weak self] node in self?.computedStyle(for: node) ?? [:] },
            workerScriptLoader: workerScriptLoader
        )
        bridge.installLocalStorage(
            sandboxedOrigin
                ? nil : session.localStorage.area(for: url, ancestors: inlineFrameContext.ancestorURLs)
        )
        try console.install(in: bridge.context)
        bridge.reportHandlerDiagnostic = { [weak self] in self?.record($0) }
        bridge.reportException = { [weak self] in self?.recordRuntimeFailure($0) }
        scripts = bridge
        return bridge
    }

    /// A document without author scripts still has a realm for explicit console
    /// input. Reuse the prepared policy and remaining resource budget without
    /// replaying the parser or dispatching load events a second time.
    func consoleBridge(for console: PageConsole) throws -> ScriptBridge? {
        guard self.console === console else { return nil }
        if let scripts { return scripts }
        guard let resources = promptResources, let framePolicy else { return nil }
        let bridge = try installScripts(policy: framePolicy, session: resources.session)
        bridge.readyState = .complete
        bridge.scriptLoader.resources = resources
        let elements = document.descendants
        _ = bridge.imageRequests.begin(
            in: document,
            elements: elements,
            viewport: clientGeometry?.viewport,
            base: bridge.documentBaseURL
        )
        refreshResponsiveImages(bridge.imageRequests)
        bridge.imageRequests.finishInitial(elements, notify: false)
        promptResources = nil
        return bridge
    }

    package struct TaskUpdate: Sendable {
        package var needsLayout: Bool
        var scrollChanged = false
        package let dataAttributesChanged: Bool
        package let userActions: UserActionState
        package let focus: FocusChange?
        package let canceled: Bool
        package let handledKeyboardActivation: Bool
        package let selectPicker: SelectPicker?
        package let clipboardText: String?
        package let title: String?
        package let navigation: DocumentNavigation?
        package let link: DocumentLink?
        package var sourceEntry: NavigationHistory.Entry?
        package var history: NavigationHistory?
        package var scrollToFragment: String?

        /// Apply document changes to the retained layout and report whether the frame needs painting.
        package func applyLayout(to layout: inout LayoutEngine?) -> Bool {
            if needsLayout {
                layout = nil
                return true
            }
            // A scroll or link rebase needs paint without discarding the layout.
            let repaint = scrollChanged || history.map { $0.current?.url != sourceEntry?.url } == true
            guard let current = layout else { return dataAttributesChanged || repaint }
            if dataAttributesChanged {
                switch current.updateAttributeStyles() {
                case .unchanged: return repaint
                case .paint: return true
                case .rebuild:
                    layout = nil
                    return true
                }
            }
            return current.updateUserActions(userActions) || repaint
        }
    }

    /// A child document can handle input even when its embedding page has no scripts.
    package var hasScripts: Bool {
        scripts != nil || inlineFrames.values.contains { $0.page.hasScripts }
    }

    /// After preparation the page may still need document tasks before window.load.
    package var isLoadPending: Bool { scripts?.pendingLoad != nil }

    /// A move to another display can leave every document's viewport unchanged.
    public func updateScreen(_ screen: ScreenMetrics) {
        guard screenMetrics != screen else { return }
        screenMetrics = screen
        scripts?.screen.update(to: screen)
        for child in inlineFrames.values { child.page.updateScreen(screen) }
    }

    /// The embedding surface calls this before reflow so queries and their
    /// listeners observe the same viewport used for the following paint.
    package func viewportDidResize(
        to size: CGSize,
        scale: Double = 1,
        scrollbarStyle: ScrollbarStyle = .overlay
    ) -> Bool {
        let previous = clientGeometry?.viewport?.size
        clientGeometry?.resize(to: size, scale: scale, scrollbarStyle: scrollbarStyle)
        if viewportWidth != size.width {
            viewportWidth = size.width
            documentIcons?.resize(to: viewportWidth)
        }
        guard previous != size, let scripts else { return false }
        return withScriptDeadline(using: scripts) {
            scripts.viewportDidResize(from: previous)
        }
    }

    package func takeFocusChange() -> FocusChange? {
        interaction.focus.takeChange()
    }

    private enum TaskSource {
        case document
        case frame(InlineFrameDocument)
        case descendant(InlineFrameDocument)
    }

    /// Network replies and child timers compete with the document's timers.
    /// Evaluate the next event from each source without keeping a second queue.
    private var nextTask: (source: TaskSource, deadline: ContinuousClock.Instant)? {
        var next = scripts?.nextTaskDeadline.map { (source: TaskSource.document, deadline: $0) }
        for child in inlineFrames.values {
            if let ready = child.ready, next.map({ ready < $0.deadline }) ?? true {
                next = (.frame(child), ready)
            }
            if let time = child.page.nextTaskDeadline, next.map({ time < $0.deadline }) ?? true {
                next = (.descendant(child), time)
            }
        }
        return next
    }

    package var nextTaskDeadline: ContinuousClock.Instant? { nextTask?.deadline }

    private enum LoadTarget { case frames, window }

    /// Service the document's own queue while children or scripts delay load.
    /// Unrelated timers and fetches can run, but never extend the wait.
    private func waitForLoad(
        _ target: LoadTarget,
        using session: BrowserSession,
        until limit: ContinuousClock.Instant?
    ) async throws {
        var pending: Bool {
            switch target {
            case .frames: inlineFrames.values.contains(where: \.isLoading)
            case .window: isLoadPending
            }
        }
        guard pending else { return }
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { wake.finish() }
        var iterator = signals.makeAsyncIterator()
        while pending {
            try Task.checkCancellation()
            var (deadline, _) = observeTasks(wake)
            if let limit {
                guard .now < limit else { throw URLError(.timedOut) }
                deadline = min(deadline ?? limit, limit)
            }
            if let deadline, deadline <= frameClock() {
                let update = try await runDueTask(session: session)
                if target == .window, let request = update?.navigation {
                    navigation = request
                    return
                }
                continue
            }
            let alarm = deadline.map { time in
                Task {
                    try await Task.sleep(until: time, clock: .continuous)
                    wake.yield()
                }
            }
            defer { alarm?.cancel() }
            guard await iterator.next() != nil else { throw CancellationError() }
        }
    }

    /// Register before reading deadlines so even a reply racing with sleep
    /// either appears in the snapshot or wakes the waiting event loop.
    /// The viewport also waits for paints, while loading-only callers may
    /// finish once network and worker activity settles.
    package func observeTasks(_ wake: AsyncStream<Void>.Continuation, waitForPaint: Bool = false)
        -> (deadline: ContinuousClock.Instant?, fetching: Bool)
    {
        let fetching = observePendingWork(wake, waitForPaint: waitForPaint)
        return (nextTaskDeadline, fetching)
    }

    private func observePendingWork(_ wake: AsyncStream<Void>.Continuation, waitForPaint: Bool) -> Bool {
        var fetching = false
        if let scripts {
            scripts.fetches.observe(wake)
            scripts.workers?.observe(wake)
            scripts.scriptLoader.observe(wake)
            let hasAudio = audio.observeTasks(wake)
            fetching =
                scripts.fetches.hasPending || scripts.scriptLoader.hasPending
                || scripts.workers?.hasPending == true || hasAudio
            if waitForPaint {
                scripts.scrollWake = wake
                scripts.intersectionObservers.wake = wake
                scripts.resizeObservers.wake = wake
                fetching =
                    fetching || scripts.intersectionObservers.hasTargets || scripts.resizeObservers.hasTargets
                    || scripts.eventListeners.observes("scroll")
            }
        }
        for child in inlineFrames.values {
            child.navigation?.observe(wake)
            if child.page.observePendingWork(wake, waitForPaint: waitForPaint) || child.isLoading {
                fetching = true
            }
        }
        return fetching
    }

    package func evaluateConsole(
        _ source: String,
        in console: PageConsole,
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> TaskUpdate? {
        try Task.checkCancellation()
        return try await withTaskExecutorPreference(DocumentExecutor.shared, isolation: isolation) {
            try await runDocumentTask(session: session, prompt: (source, console), isolation: isolation)
        }
    }

    /// User input and timers share the cookie view and microtask checkpoint.
    /// Recheck the realm after suspensions that can replace the document.
    package func runDueTask(
        session: BrowserSession,
        input: DocumentInput? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> TaskUpdate? {
        try await withTaskExecutorPreference(DocumentExecutor.shared, isolation: isolation) {
            try await dispatchTask(session: session, input: input, isolation: isolation)
        }
    }

    private func dispatchTask(
        session: BrowserSession,
        input: DocumentInput?,
        isolation: isolated (any Actor)?
    ) async throws -> TaskUpdate? {
        var arrival: InlineFrameDocument?
        if let input {
            if input.documentID != ObjectIdentifier(document) {
                for child in inlineFrames.values {
                    if let update = try await runChildTask(
                        child,
                        session: session,
                        input: input,
                        isolation: isolation
                    ) {
                        return update
                    }
                }
                return nil
            }
        } else {
            guard let task = nextTask, task.deadline <= frameClock() else { return nil }
            switch task.source {
            case .document: break
            case .frame(let child): arrival = child
            case .descendant(let child):
                return try await runChildTask(child, session: session, input: nil, isolation: isolation)
            }
        }

        return try await runDocumentTask(
            session: session,
            input: input,
            arrival: arrival,
            isolation: isolation
        )
    }

    private func runDocumentTask(
        session: BrowserSession,
        input: DocumentInput? = nil,
        arrival: InlineFrameDocument? = nil,
        prompt: (source: String, console: PageConsole)? = nil,
        isolation: isolated (any Actor)?
    ) async throws -> TaskUpdate? {
        if let prompt, try consoleBridge(for: prompt.console) == nil { return nil }
        let sourceEntry = history.current
        let revision = history.revision
        formControlsChanged = false
        var outcome = DocumentInteraction.Result()
        var focus: FocusChange?
        if let bridge = scripts {
            let cookies = await session.cookieView(for: url)
            try Task.checkCancellation()
            guard scripts === bridge else { return nil }
            bridge.needsLayout = false
            bridge.scrollChanged = false
            bridge.dataAttributesChanged = false
            bridge.titleChanged = false
            let writes = performTask(
                using: bridge,
                cookies: cookies,
                timeLimit: prompt == nil ? Self.taskTimeLimit : .seconds(1)
            ) {
                if let prompt {
                    bridge.evaluatePrompt(prompt.source, in: prompt.console)
                } else if let input {
                    audio.activated = input.action.activatesMedia
                    defer { audio.activated = false }
                    outcome = try interaction.handle(input)
                } else if let arrival {
                    try arrival.finishNavigation(screen: screenMetrics)
                } else {
                    try bridge.runNextTask(session: session) { node, result in
                        if node.tag == "link" {
                            try finishStyleSheet(node, result: result, using: bridge)
                        } else if node.tag == "img" {
                            finishImage(node, result: result, using: bridge)
                        } else {
                            try executeInsertedScript(node, result: result, using: bridge)
                        }
                    }
                }
            }
            focus = interaction.focus.takeChange()
            if bridge.location.rejected { record(.navigationPolicyRejected) }
            try await commit(writes, using: bridge, session: session)
            guard scripts === bridge else { return nil }
        } else if let input {
            outcome = try interaction.handle(input)
            focus = interaction.focus.takeChange()
        } else if let arrival {
            try arrival.finishNavigation(screen: screenMetrics)
        }
        if scripts?.needsLayout == true { startFrameNavigations(using: session) }
        outcome.changes.formUnion(interaction.takePendingChanges())
        if focus != nil { outcome.changes.formUnion([.focus, .focusVisible, .focusWithin]) }
        let dataAttributesChanged = scripts?.dataAttributesChanged == true
        scripts?.dataAttributesChanged = false
        let scrolled = scripts?.scrollChanged == true
        // A write measured after a mutation may have updated only a provisional
        // layout. Reflow the retained tree from the shared offsets in that case.
        let measuredScroll = scrolled && clientGeometry?.hasPresentedLayout != true
        defer { location.scrollToFragment = nil }
        return TaskUpdate(
            needsLayout: arrival != nil || scripts?.needsLayout == true || formControlsChanged
                || measuredScroll,
            scrollChanged: scrolled,
            dataAttributesChanged: dataAttributesChanged,
            userActions: outcome.changes,
            focus: focus,
            canceled: outcome.canceled,
            handledKeyboardActivation: outcome.handledKeyboardActivation,
            selectPicker: outcome.selectPicker,
            clipboardText: outcome.clipboardText,
            title: scripts?.titleChanged == true ? title : nil,
            navigation: location.takeRequest(),
            link: outcome.link.map { DocumentLink(href: $0.href, target: $0.target, base: linkBaseURL) },
            sourceEntry: sourceEntry,
            history: revision == history.revision ? nil : history,
            scrollToFragment: location.scrollToFragment
        )
    }

    private func runChildTask(
        _ child: InlineFrameDocument,
        session: BrowserSession,
        input: DocumentInput?,
        isolation: isolated (any Actor)?
    ) async throws -> TaskUpdate? {
        guard
            let update = try await child.page.runDueTask(
                session: session,
                input: input,
                isolation: isolation
            ),
            inlineFrames[ObjectIdentifier(child.element)] === child
        else { return nil }
        return TaskUpdate(
            needsLayout: child.updateAfterTask(update),
            dataAttributesChanged: false,
            userActions: [],
            focus: update.focus,
            canceled: update.canceled,
            handledKeyboardActivation: update.handledKeyboardActivation,
            selectPicker: update.selectPicker,
            clipboardText: update.clipboardText,
            title: nil,
            navigation: nil,
            link: update.link
        )
    }

    package func updateFragment(to destination: URL, replace: Bool = false) {
        guard destination.hasSameDocumentURL(as: url) else { return }
        location.updateFragment(destination, replace: replace)
    }

    package func traverse(to target: NavigationHistory.Entry) -> Bool {
        guard target.document == history.current?.document, history.contains(target) else { return false }
        let old = url
        location.history.commit(target.url, replacing: target, restoring: true)
        scripts?.history.didTraverse(from: old)
        return true
    }

    private func loadAssets(using resources: inout Resources, viewport: LayoutViewport?) async throws {
        let nodes = document.descendants
        let (cssImages, faces) = styleSheet.referencedResources(in: nodes)
        let requests = scripts?.imageRequests ?? DocumentImages()
        let elements = requests.begin(
            in: document,
            elements: nodes,
            viewport: viewport,
            base: scripts?.documentBaseURL
        )
        let sources = cssImages.union(elements)
        let requested = sources.union(faces.map(\.source))
        let files = try await resources.fetch(requested) { sources.contains($0) ? .image : .font }
        if !files.isEmpty { clientGeometry?.invalidate() }
        if files.count != requested.count { record(.resourceLoadFailure) }
        loadedFonts = faces.compactMap { rule in
            guard let file = files[rule.source] else { return nil }
            return LoadedFont(rule: rule, data: file.data)
        }
        // Preserve crop detail for replaced elements even when a background
        // references the same resolved image first.
        let candidates = Set(elements.compactMap { files[$0]?.url })
        for source in sources.sorted() {
            try Task.checkCancellation()
            guard let file = files[source] else { continue }
            images[source] = decodedImage(file, crop: candidates.contains(file.url))
        }
        try Task.checkCancellation()
        refreshResponsiveImages(requests)
        scripts?.imageRequests.finishInitial(nodes)
    }

    private func refreshResponsiveImages(_ requests: DocumentImages) {
        responsiveImages.removeAll(keepingCapacity: true)
        requests.forEachSelection { _ = applyImage($0) }
    }

    private func decodedImage(_ file: Response, crop: Bool) -> DecodedImage? {
        if let existing = decodedImages[file.url] { return existing }
        let image: DecodedImage
        if file.mimeType == "image/svg+xml"
            || (file.mimeType == nil && file.url.pathExtension.lowercased() == "svg")
        {
            guard let root = standaloneSVG(file.data), let decoded = SVGImage.standalone(root) else {
                return nil
            }
            image = decoded
        } else {
            guard let decoded = Self.decode(file.data, keepCropSource: crop) else { return nil }
            image = decoded
        }
        decodedImages[file.url] = image
        return image
    }

    private func applyImage(_ selection: DocumentImages.Selection) -> Bool {
        guard selection.state != .broken, let image = images[selection.source] else { return false }
        if let key = selection.responsive, let candidate = selection.candidate {
            let adjusted = candidate.adjusted(image)
            responsiveImages[key] = adjusted
            selection.naturalSize = adjusted.naturalSize
        } else {
            selection.naturalSize = image.naturalSize
        }
        return true
    }

    private func updateImages(using bridge: ScriptBridge) {
        let changed = bridge.imageRequests.update(in: bridge, viewport: clientGeometry?.viewport) {
            images[$0] != nil
        }
        if changed { refreshResponsiveImages(bridge.imageRequests) }
    }

    private func finishImage(_ node: Node, result: Result<Response, Error>, using bridge: ScriptBridge) {
        guard scripts === bridge else { return }
        // Decode once, and only if a current selection still owns this reply.
        lazy var image: DecodedImage? = {
            guard let file = try? result.get(), let image = self.decodedImage(file, crop: true) else {
                self.record(.resourceLoadFailure)
                return nil
            }
            return image
        }()
        bridge.imageRequests.finish(node) { selection in
            guard let image else { return false }
            images[selection.source] = image
            bridge.needsLayout = true
            return applyImage(selection)
        }
    }

    private func finishStyleSheet(
        _ node: Node,
        result: Result<Response, Error>,
        using bridge: ScriptBridge
    ) throws {
        guard scripts === bridge, authorSheets.hasCurrentRequest(for: node) else { return }
        if case .success(let response) = result, Self.supportsStyleSheet(response),
            let sheet = try? styleSheet(for: node, response: response)
        {
            activateStyleSheet(node, externalSheet: sheet)
            if !authorSheets.current.exceededLimit {
                bridge.needsLayout = true
                try node.dispatchEvent(DOMEvent(type: "load"))
                return
            }
            activateStyleSheet(node)
        }
        record(.resourceLoadFailure)
        try node.dispatchEvent(DOMEvent(type: "error"))
    }

    private func executeInsertedScript(
        _ node: Node,
        result: Result<Response, Error>,
        using bridge: ScriptBridge
    ) throws {
        guard node.nodeDocument === document, scripts === bridge else { return }
        switch result {
        case .failure(let error):
            recordScriptLoadFailure(error)
            try node.dispatchEvent(DOMEvent(type: "error"))
        case .success(let response):
            bridge.runWithCheckpoint(at: node) {
                performScriptOperation {
                    try bridge.evaluate(
                        String(decoding: response.data, as: UTF8.self),
                        sourceName: response.url.absoluteString
                    )
                }
            }
            try node.dispatchEvent(DOMEvent(type: "load"))
        }
    }

    private func recordScriptLoadFailure(_ error: Error) {
        switch error {
        case BrowserSessionError.policyRejected, BrowserSessionError.corsRejected:
            record(.scriptPolicyRejected)
        default: record(.resourceLoadFailure)
        }
    }

    private func executeParserScript(
        _ script: DocumentScript,
        at node: Node,
        using bridge: ScriptBridge,
        resources: inout Resources
    ) async throws -> [Node] {
        var pending: [Node] = []
        var insertion: ParserInsertion?
        if case .classic = script.kind, node["src"] == nil || node["async"] == nil {
            insertion = ParserInsertion(after: node, in: document) { [weak self, weak bridge] element in
                guard let self, let bridge else { return }
                if element.tag == "script" && !bridge.reserveGeneratedScript() { return }
                // A blocking resource must precede later written scripts.
                if !pending.isEmpty || !processWritten(element, using: bridge) {
                    pending.append(element)
                }
            }
        }
        try await execute(
            script,
            at: node,
            using: bridge,
            policy: bridge.policy,
            resources: &resources,
            insertion: insertion
        )
        return pending
    }

    /// Inline classic scripts can reenter the active parser synchronously.
    /// Leave resource loads and module preparation to the async document loop.
    private func processWritten(_ node: Node, using bridge: ScriptBridge) -> Bool {
        switch node.tag {
        case "style":
            activateStyleSheet(node)
        case "meta":
            bridge.policy.applyParserPolicy(node)
        case "script":
            guard node["src"] == nil, case .classic = node.scriptKind else { return false }
            guard let script = node.prepareScript(in: document, parser: true),
                case .inline(let source) = script.source
            else { return true }
            guard bridge.policy.allowsInlineScript else {
                record(.scriptPolicyRejected)
                return true
            }
            bridge.runWithCheckpoint(at: node) {
                performScriptOperation { try bridge.evaluate(source) }
            }
        default:
            return false
        }
        return true
    }

    private func execute(
        _ script: DocumentScript,
        at node: Node,
        using bridge: ScriptBridge,
        policy: ScriptPolicy,
        resources: inout Resources,
        insertion: ParserInsertion? = nil
    ) async throws {
        resources.base = url
        if case .module(let credentials) = script.kind {
            try await executeModule(
                script,
                credentials: credentials,
                using: bridge,
                policy: policy,
                resources: &resources
            )
            return
        }
        let source: String
        let sourceName: String
        switch script.source {
        case .external(let path):
            do {
                let response = try await resources.script(path, script: script, policy: policy)
                source = String(decoding: response.data, as: UTF8.self)
                sourceName = response.url.absoluteString
            } catch {
                try Task.checkCancellation()
                recordScriptLoadFailure(error)
                return
            }
        case .inline(let text):
            guard policy.allowsInlineScript else {
                record(.scriptPolicyRejected)
                return
            }
            source = text
            sourceName = url.absoluteString
        }
        try await runTask(using: bridge, session: resources.session, currentScript: node) {
            bridge.parserInsertion = insertion
            defer {
                insertion?.write("", final: true)
                bridge.parserInsertion = nil
            }
            let start = script.sourceStart.map {
                JSSourcePosition(address: sourceName, line: $0.line, column: $0.column)
            }
            try bridge.evaluate(source, sourceName: sourceName, sourceStart: start)
        }
    }

    private func executeModule(
        _ script: DocumentScript,
        credentials: ScriptCredentials,
        using bridge: ScriptBridge,
        policy: ScriptPolicy,
        resources: inout Resources
    ) async throws {
        let moduleLoader = bridge.scriptLoader
        do {
            let entry: String
            switch script.source {
            case .external(let source):
                entry = try await moduleLoader.prepareExternal(
                    source,
                    relativeTo: url,
                    integrity: script.integrity,
                    credentials: credentials,
                    policy: policy,
                    resources: &resources
                )
            case .inline(let source):
                entry = try moduleLoader.prepareInline(
                    source,
                    at: url,
                    sourceStart: script.sourceStart,
                    credentials: credentials,
                    policy: policy
                )
                try await moduleLoader.prepareDependencies(
                    of: entry,
                    credentials: credentials,
                    policy: policy,
                    resources: &resources
                )
            }
            try await runTask(using: bridge, session: resources.session) {
                try moduleLoader.evaluate(entry)
            }
        } catch BrowserSessionError.policyRejected, BrowserSessionError.corsRejected {
            record(.scriptPolicyRejected)
        } catch let diagnostic as JSSyntaxDiagnostic {
            record(diagnostic.unsupported ? .unsupportedScript : .scriptSyntaxFailure, syntax: diagnostic)
        } catch JSError.syntax {
            record(.scriptSyntaxFailure)
        } catch JSError.budgetExceeded {
            record(.scriptResourceLimit)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            record(.resourceLoadFailure)
        }
    }

    private func runTask(
        using bridge: ScriptBridge?,
        session: BrowserSession,
        currentScript: Node? = nil,
        _ operation: () throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard let bridge else { return try operation() }
        let cookies = await session.cookieView(for: url)
        try Task.checkCancellation()
        let writes = performTask(using: bridge, cookies: cookies, currentScript: currentScript, operation)
        try await commit(writes, using: bridge, session: session)
    }

    private func commit(
        _ writes: [String],
        using bridge: ScriptBridge,
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        if !writes.isEmpty { await session.applyDocumentCookies(writes, for: url) }
        try Task.checkCancellation()
        guard scripts === bridge else { return }
        bridge.fetches.startPending(session: session, now: bridge.timers.now)
        if bridge.scriptLoader.resources != nil { updateImages(using: bridge) }
        bridge.scriptLoader.startPending(policy: bridge.policy, now: bridge.timers.now)
        bridge.workers?.startPending(session: session)
    }

    private static let taskTimeLimit: Duration = .seconds(8)

    // Reentrant callbacks and the microtasks they queue share the same deadline.
    private func withScriptDeadline<T>(
        using bridge: ScriptBridge,
        timeLimit: Duration = Page.taskTimeLimit,
        _ operation: () -> T
    ) -> T {
        let deadline = ContinuousClock.now.advanced(by: timeLimit)
        return bridge.context.withInterruptionCheck(
            { Task.isCancelled || .now >= deadline },
            operation: operation
        )
    }

    private func performTask(
        using bridge: ScriptBridge,
        cookies: CookieView,
        currentScript: Node? = nil,
        timeLimit: Duration = Page.taskTimeLimit,
        _ operation: () throws -> Void
    ) -> [String] {
        bridge.cookies = cookies
        defer {
            bridge.cookies = nil
            bridge.writes.removeAll()
        }
        withScriptDeadline(using: bridge, timeLimit: timeLimit) {
            bridge.runWithCheckpoint(at: currentScript) { performScriptOperation(operation) }
        }
        if bridge.dataAttributesChanged && !bridge.needsLayout { interaction.focus.reconcile() }
        if bridge.needsLayout {
            if authorSheets.current.exceededLimit { record(.resourceLoadFailure) }
            interaction.reconcile()
        }
        return bridge.writes
    }

    private func performScriptOperation(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch let diagnostic as JSSyntaxDiagnostic {
            record(diagnostic.unsupported ? .unsupportedScript : .scriptSyntaxFailure, syntax: diagnostic)
        } catch JSError.syntax {
            record(.scriptSyntaxFailure)
        } catch {
            recordRuntimeFailure(error)
        }
    }

    private func recordRuntimeFailure(_ error: Error) {
        if case JSError.budgetExceeded = error {
            record(.scriptResourceLimit, details: scripts?.context.takeExceptionDetails())
            return
        }
        record(.scriptRuntimeFailure)
        let failure: PageDiagnostic.RuntimeFailure
        if let rejection = error as? PageConsole.Rejection {
            failure = rejection.failure
            console.record(rejection)
        } else {
            failure = PageDiagnostic.RuntimeFailure(error)
            console.record(failure, details: scripts?.context.takeExceptionDetails())
        }
        if !runtimeFailures.contains(failure) { runtimeFailures.append(failure) }
    }

    private func record(
        _ diagnostic: PageDiagnostic,
        syntax: JSSyntaxDiagnostic? = nil,
        details: JSExceptionDetails? = nil
    ) {
        if diagnostic != .scriptRuntimeFailure {
            console.record(diagnostic, syntax: syntax, details: details)
        }
        // Retain the first occurrence of each category, in encounter order.
        if !diagnostics.contains(diagnostic) { diagnostics.append(diagnostic) }
    }

    /// Direct loads expose a declared icon without polling the origin for an
    /// implicit icon. Interactive tabs instead subscribe after navigation commits.
    private func loadDeclaredIcon() async throws {
        guard let icons = documentIcons else { return }
        documentIcons = nil
        icon = try await icons.declared(
            in: document.descendants,
            url: url,
            base: linkBaseURL,
            width: viewportWidth
        )
    }

    func synchronizeDocument() {
        let elements = document.descendants
        baseHref = elements.firstBaseHref
        updateIcons(in: elements)
        synchronizeInlineFrames(in: elements)
    }

    private func updateIcons(in elements: [Node]) {
        documentIcons?.update(in: elements, url: url, base: linkBaseURL, width: viewportWidth)
    }

    private static func decode(_ data: Data, keepCropSource: Bool) -> DecodedImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = metadata[kCGImagePropertyPixelWidth] as? Int,
            let height = metadata[kCGImagePropertyPixelHeight] as? Int,
            DecodedImage.canRepresentRGBA(width: width, height: height)
        else { return nil }
        // Keep native samples for the renderer's destination-specific filter.
        // Only sources that cannot fit a texture need a mip at decode time.
        let maximumSide = DecodedImage.maximumTextureDimension
        let bitmap: CGImage?
        if max(width, height) > maximumSide {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumSide,
            ]
            if let decoded = sourceAlignedMip(
                source,
                width: width,
                height: height,
                depth: metadata[kCGImagePropertyDepth] as? Int,
                maximumSide: maximumSide,
                keepCropSource: keepCropSource
            ) {
                return decoded
            }
            bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            bitmap = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        return bitmap.map { DecodedImage(bitmap: $0, naturalSize: CGSize(width: width, height: height)) }
    }

    private static func sourceAlignedMip(
        _ source: CGImageSource,
        width: Int,
        height: Int,
        depth: Int?,
        maximumSide: Int,
        keepCropSource: Bool
    ) -> DecodedImage? {
        guard let depth, (1...8).contains(depth) else { return nil }
        // Keep ImageIO's ordinary orientation and cache one lazy decode across
        // the band draws. The mip helper checks the native stride before drawing.
        let options = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: false]
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary),
            image.width == width, image.height == height
        else { return nil }
        return BitmapMip.image(from: image, maximumSide: maximumSide, keepCropSource: keepCropSource)
    }

    private static func supportsStyleSheet(_ response: Response) -> Bool {
        guard response.url.isWebAddress else {
            // Local files have no media type metadata and use the stylesheet default.
            return response.mimeType == "text/css" || (response.url.isFileURL && response.mimeType == nil)
        }
        if let type = response.mimeType { return type == "text/css" }
        // The stylesheet default applies to absent or invalid metadata unless Fetch requires nosniff.
        return !response.requiresNoSniff
    }

    /// External styles resolve relative references against the sheet's final response URL.
    /// Inline declarations keep their original spelling in the DOM.
    static func rebaseStyleSheet(_ css: String, at base: URL) throws -> String {
        var result = ""
        var cursor = css.startIndex
        for reference in cssResourceURLs(in: css) {
            guard let target = Resources.resolve(reference.value, relativeTo: base),
                target.absoluteString != reference.value
            else { continue }
            result += css[cursor..<reference.range.lowerBound]
            result += "url(\"\(target.absoluteString)\")"
            guard result.utf8.count <= 8_388_608 else { throw URLError(.dataLengthExceedsMaximum) }
            cursor = reference.range.upperBound
        }
        if cursor == css.startIndex { return css }
        result += css[cursor...]
        return result
    }
}

extension BrowserSession {
    fileprivate func applyDocumentCookies(_ writes: [String], for url: URL) {
        for value in writes { setDocumentCookie(value, for: url) }
    }
}
