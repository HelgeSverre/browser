import CSS
import ContentBlocking
import DOM
import Foundation
import Graphics
import HTML
import ImageIO
import JavaScript
import Layout
import Networking
import Synchronization

/// Page-local resources and DOM. No device state or global browsing history.
public final class Page {
    /// Navigations can finish in a different tab state than they started in.
    /// A new realm samples this shared state once, before its first script.
    /// Standalone pages and conformance harnesses start in the foreground.
    package final class Visibility: Sendable {
        private struct State {
            var hidden = false
            var focused = true
        }

        private let state = Mutex(State())
        package init() {}
        package var hidden: Bool {
            get { state.withLock { $0.hidden } }
            set { state.withLock { $0.hidden = newValue } }
        }
        /// System focus belongs to the top-level browsing context. Descendant
        /// documents share this value through their parent's Visibility.
        package var focused: Bool {
            get { state.withLock { $0.focused } }
            set { state.withLock { $0.focused = newValue } }
        }
    }

    let visibility: Visibility
    package var clipboard: ClipboardBackend
    package typealias SpellingChecker = @Sendable (String, @escaping @Sendable ([Range<Int>]) -> Void) -> Void
    package var checkSpelling: SpellingChecker? {
        didSet {
            interaction.focus.textEditing.spelling.check = checkSpelling
            for frame in inlineFrames.values { frame.page.checkSpelling = checkSpelling }
        }
    }

    /// Supplied by the browser shell for a top-level tab. Frames retain the
    /// same gate while resolving permission against their own origin.
    package var mediaCapture: (any ScriptMediaCaptureProvider)?
    /// Supplied by the browser shell beside `mediaCapture` and inherited the
    /// same way; each document asks with its own origin.
    package var permissions: (any ScriptPermissionProvider)?
    package var midiDevices: (any MIDIDeviceProvider)?
    /// How the document arrived, for one from a Gemini server.
    package private(set) var gemini: GeminiVisit?
    /// What the content blocker stopped on this page and in its frames.
    package var blockedRequests: BlockedRequests? { documentNetwork?.filter?.blocked }
    package var gamepads = GamepadDevices.system
    private var requestedHidden = false
    public let document: Node
    let location: DocumentLocation
    public var url: URL { location.url }
    private var inheritedBaseURL: URL? { location.inheritedBaseURL }
    var baseHref: String?

    var linkBaseURL: URL { baseURL(href: baseHref) }

    /// The fragment of a reference that resolves to the URL of the document.
    private func sameDocumentFragment(_ reference: String) -> String? {
        guard reference.contains("#"), let target = URLRecord.resolve(reference, relativeTo: linkBaseURL),
            let fragment = target.fragment(percentEncoded: true)
        else { return nil }
        func address(_ url: URL) -> Substring { url.absoluteString.prefix { $0 != "#" } }
        return address(target) == address(location.documentURL) ? fragment : nil
    }

    private func baseURL(href: String?) -> URL {
        let fallback = inheritedBaseURL ?? url
        guard let href, let base = URLRecord.resolve(href, relativeTo: fallback),
            base.scheme != "javascript", base.scheme != "data"
        else { return fallback }
        return base
    }

    package var history: NavigationHistory { location.history }
    /// Snapshot before the provisional document's scripts can change its history.
    private(set) var swapEntry: NavigationHistory.Entry?
    var swapType: ScriptNavigation.NavigationType = .push
    var sessionStorage: LocalStorage { inlineFrameContext.sessionStorage ?? history.sessionStorage }
    public let navigationContext: NavigationContext
    let scriptingEnabled: Bool
    let interaction: DocumentInteraction
    let audio = DocumentAudio()
    let fullscreen = DocumentFullscreen()
    package var isFullscreen: Bool { document.fullscreenElement != nil }
    private var fullscreenDisplayMode = false
    private var mediaScale = 1.0
    // Native observers can subscribe before script and frame loads start dispatching events.
    private(set) lazy var windowTarget = DOMEventTarget()
    // A same-origin embedder can observe a Window even when its document
    // cannot run scripts. Keep that realm out of the document task loop.
    private(set) var windowRealm: ScriptBridge?
    /// Documents of removed frames that scripts still refer to. They end with this page at the latest.
    let detachedFrames = WeakObjectSet<Page>()
    var scripts: ScriptBridge? { permitsScripting ? windowRealm : nil }
    private(set) var clientGeometry: ClientGeometry?
    private var formControlsChanged = false
    private let loader = DocumentLoader()
    private var imageUpdate: ContinuousClock.Instant?
    private(set) var navigation: DocumentNavigation?

    /// The host loads a replacement provisionally. A download or a cancelled
    /// load keeps the incumbent document alive until a successful commit.
    var awaitingInstallation = false
    private var deferredWindowLoad: (() throws -> Void)?
    private var installedLoadDeadline: ContinuousClock.Instant?
    public private(set) var diagnostics: [PageDiagnostic] = []
    /// Diagnostic categories are deduplicated. An uncaught script exception
    /// must not mask a separate failure in the host.
    package private(set) var hasHostRuntimeFailure = false
    package private(set) var console = PageConsole()
    private(set) var documentNetwork: DocumentNetwork?
    private(set) var documentReferrer = ""
    private var runtimeFailures: [PageDiagnostic.RuntimeFailure] = []
    let authorSheets: DocumentStyleSheets
    public var styles: String { authorSheets.current.text }
    private struct SheetCacheKey: Equatable {
        let identifier: ObjectIdentifier
        let content: StyleSheetContent
        let base: URL
        let referrerPolicy: ReferrerPolicy?
    }

    private struct ParsedAuthorSheetVariants {
        let content: StyleSheetContent
        var sheets: [MediaPreferences: ParsedAuthorStyleSheet]

        func sheet(for preferences: MediaPreferences) -> ParsedAuthorStyleSheet? {
            sheets[preferences] ?? sheets.values.first { !$0.usesDisplayMode }
        }
    }

    private var parsedAuthorSheets: [ObjectIdentifier: ParsedAuthorSheetVariants] = [:]
    private var linkedSheetPreparation: LinkedSheetPreparation?
    private var speculativeSource: String?
    private var speculativePreloads: SpeculativePreloads?
    /// A scriptless document may get its first realm from a parent frame or the console.
    private var pendingResourceTimings: [PerformanceTimeline.ResourceTiming] = []
    private var pendingSelectPicker: SelectPicker?
    private(set) var displayPreferences: ClientHintPreferences?
    private var mediaPreferences: MediaPreferences {
        let deviceSize = screenMetrics.size == .zero ? nil : screenMetrics.size
        return (displayPreferences?.mediaPreferences ?? .init())
            .updated(
                fullscreen: fullscreenDisplayMode,
                scale: mediaScale,
                scripting: permitsScripting,
                deviceSize: deviceSize
            )
    }
    package var isFullscreenDisplayMode: Bool { fullscreenDisplayMode }
    /// What the content blocker hides here. Known before the first paint, so that nothing moves later.
    private var userStyles: UserStyles?
    private var proceduralHiding: ProceduralHiding?
    private struct ShadowSheetKey: Hashable {
        let sources: [StyleSheetContent]
        let preferences: MediaPreferences
    }

    private struct MeasurementSnapshotKey: Equatable {
        let size: CGSize
        let scale: Double
        let scrollbarStyle: ScrollbarStyle
        let authorSheetsRevision: UInt64
        let mediaPreferences: MediaPreferences
        let registeredProperties: [String: PropertyRegistration]
        let visitedCount: Int
        let fontRevision: UInt64
        var imageRevision: UInt64
        let focusedElement: ObjectIdentifier?
    }

    private enum SheetWaitEvent: Sendable {
        case sheets(Result<[StyleSheetLoader.Loaded], Error>)
        case module(URL, Result<Response, Error>)
    }

    private var composedSheet:
        (inputs: [SheetCacheKey], registered: [String: PropertyRegistration], sheet: StyleSheet)?
    private var parsedShadowSheets: [StyleSheetContent: [MediaPreferences: ParsedAuthorStyleSheet]] = [:]
    private var shadowSheets: [ShadowSheetKey: StyleSheet] = [:]
    private var resolvedStyleSheet:
        (
            revision: UInt64, preferences: MediaPreferences,
            registered: [String: PropertyRegistration], sheet: StyleSheet
        )?
    private struct MeasurementSnapshot {
        weak var layout: LayoutEngine?
        var key: MeasurementSnapshotKey
    }
    private var measurementSnapshot: MeasurementSnapshot?
    private var presentationSnapshot: MeasurementSnapshot?
    private var fontRevision: UInt64 = 0
    private var imageRevision: UInt64 = 0
    package private(set) var authorSheetParseCount = 0
    private(set) var screenMetrics = ScreenMetrics(size: .zero)
    package private(set) var windowMetrics = WindowMetrics()
    private var hasWindowMetrics = false
    package private(set) var hasHostWindowMetrics = false
    var viewportWidth: Double = 0
    var viewportHeight: Double?
    package var automationOptions = PageAutomationOptions()
    /// Optional forced-layout trace shared with `clientGeometry` and child frames.
    package var forcedLayoutTrace: ForcedLayoutTrace? {
        didSet { clientGeometry?.trace = forcedLayoutTrace }
    }
    var untrackedDownloads: [FrameDownload] = []
    /// The picture-in-picture element and its decoder as last reported to the host.
    private var reportedPictureInPicture: (node: ObjectIdentifier, decoder: ObjectIdentifier?)?
    /// A remote control command that has not started to wait for a promise yet ends too.
    var endsAutomationWaits = false
    let navigatorOverrides = NavigatorOverrides()
    var selectedFiles: [ObjectIdentifier: [SelectedFile]] = [:]
    private typealias StyleInputs = (selectors: UInt64, sheets: UInt64, width: Double, height: Double?)
    private var styleInputs: StyleInputs {
        (document.selectorRevision, authorSheets.revision, viewportWidth, viewportHeight)
    }
    private var computedStyleInputs: StyleInputs = (0, 0, 0, nil)
    private var headlessAnimationInputs: StyleInputs?
    private var computedStyles: [DocumentTimeline.Target: ComputedStyle] = [:]
    private var hiddenStyleRoots = Set<ObjectIdentifier>()
    private let scrollOffsets = ElementScrollOffsets()
    private var scrollAnchor: ScrollAnchor?
    package var workerScriptLoader: WorkerScriptLoader?
    private(set) var framePolicy: ScriptPolicy?
    private(set) var permitsScripting = false
    private(set) var permitsForms = true
    private(set) var allowedNavigation: FrameSandbox.Navigation
    var plannedSubmissions = [PlannedSubmission]()
    var firingSubmissionEvents = Set<ObjectIdentifier>()
    private(set) var sandboxedOrigin = false
    private(set) var frameClock: @Sendable () -> ContinuousClock.Instant = { .now } {
        didSet { scrollOffsets.now = frameClock }
    }
    /// The host updates this when a visible window joins a display. Keeping it
    /// with the document also applies it if script setup is deferred.
    private var animationFrameInterval: Duration?
    private var timeline = DocumentTimeline()
    private var timeOrigin: ContinuousClock.Instant?
    let inlineFrameContext: InlineFrameContext
    private(set) var windowDocument: WindowDocument
    weak var embeddingFrame: InlineFrameDocument?
    var inlineFrames: [ObjectIdentifier: InlineFrameDocument] = [:]
    let scriptAccess = ScriptAccess()

    // Scope visits to this embedding document. Do not import profile history
    // or share URLs with unrelated top-level documents.
    private var visitedDestinations = Set<String>()

    func recordFrameVisit(_ destination: URL) {
        guard destination.isWebAddress else { return }
        visitedDestinations.insert(String(destination.absoluteString.prefix { $0 != "#" }))
    }

    private var visitedLink: ((String) -> Bool)? {
        guard !visitedDestinations.isEmpty else { return nil }
        return { [visitedDestinations, linkBaseURL] href in
            guard let address = URLRecord.resolve(href, relativeTo: linkBaseURL) else { return false }
            return visitedDestinations.contains(String(address.absoluteString.prefix { $0 != "#" }))
        }
    }

    private var styleSheet: StyleSheet {
        let preferences = mediaPreferences
        let registered = scripts?.registeredProperties ?? [:]
        let revision = authorSheets.revision
        if let cached = resolvedStyleSheet, cached.revision == revision,
            cached.preferences == preferences, cached.registered == registered
        {
            return resizedToViewport(cached.sheet)
        }
        let snapshot = authorSheets.current
        let main = documentStyleSheet(snapshot)
        // Shadow roots sharing the same ordered sources can share the parsed
        // cascade, and individual adopted/inline shadow sheets are parsed once
        // even when combined differently across shadow roots.
        var active: [ShadowSheetKey: StyleSheet] = [:]
        var activeParsed: [StyleSheetContent: [MediaPreferences: ParsedAuthorStyleSheet]] = [:]
        var scopes: [ObjectIdentifier: StyleSheet] = [:]
        for (id, shadow) in snapshot.shadows {
            let sources = shadow.inputs.map(\.content)
            let key = ShadowSheetKey(sources: sources, preferences: preferences)
            let sheet: StyleSheet
            if let existing = active[key] {
                sheet = existing
            } else if let cached = shadowSheets[key] {
                sheet = resizedToViewport(cached)
            } else {
                let parsed = sources.map { content -> ParsedAuthorStyleSheet in
                    var variants = activeParsed[content] ?? parsedShadowSheets[content] ?? [:]
                    if let hit = variants[preferences]
                        ?? variants.values.first(where: { !$0.usesDisplayMode })
                    {
                        activeParsed[content] = variants
                        return hit
                    }
                    let freshlyParsed = content.parse(
                        viewportWidth: viewportWidth,
                        preferences: preferences
                    )
                    variants[preferences] = freshlyParsed
                    activeParsed[content] = variants
                    return freshlyParsed
                }
                sheet = LayoutEngine.styleSheet(
                    authorSheets: parsed,
                    scriptingEnabled: scriptingEnabled,
                    viewportWidth: viewportWidth,
                    viewportHeight: viewportHeight
                )
            }
            for content in sources where activeParsed[content] == nil {
                if let existing = parsedShadowSheets[content] { activeParsed[content] = existing }
            }
            active[key] = sheet
            scopes[id] = sheet
        }
        shadowSheets = active
        parsedShadowSheets = activeParsed
        let combined = (scopes.isEmpty ? main : main.withShadowSheets(scopes))
            .registering(registered)
            .preferring(dark: preferences.dark)
        resolvedStyleSheet = (revision, preferences, registered, combined)
        return combined
    }

    private func resizedToViewport(_ sheet: StyleSheet) -> StyleSheet {
        guard let viewportHeight else { return sheet.resized(to: viewportWidth) }
        return sheet.resized(to: CGSize(width: viewportWidth, height: viewportHeight))
    }

    private func documentStyleSheet(_ snapshot: DocumentStyleSheets.Snapshot) -> StyleSheet {
        baseHref = snapshot.baseHref
        let inlineBase = linkBaseURL
        let inputs = snapshot.inputs.map {
            SheetCacheKey(
                identifier: $0.identifier,
                content: $0.content,
                base: $0.source?.href ?? inlineBase,
                referrerPolicy: $0.source?.referrerPolicy
            )
        }
        var active = Set<ObjectIdentifier>()
        let preferences = mediaPreferences
        let parsed = snapshot.inputs.map { input -> ParsedAuthorStyleSheet in
            active.insert(input.identifier)
            if let cached = parsedAuthorSheets[input.identifier], cached.content == input.content,
                let sheet = cached.sheet(for: preferences)
            {
                return sheet
            }
            let source = input.source
            let report: StyleSheetContent.Report = { [console, url] name, line, column, imported in
                // Rewritten URLs and CSSOM edits have no source map.
                var position: PageConsole.Position?
                if let imported {
                    if !imported.rebased {
                        position = .init(address: imported.href.absoluteString, line: line, column: column)
                    }
                } else if let source, input.content.css == source.source, !source.rebased {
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
                    "Unsupported CSS property: \(name)",
                    category: .css,
                    position: position
                )
            }
            let sheet =
                linkedSheetPreparation?.sheet(for: input, report: report)
                ?? input.content.parse(
                    viewportWidth: viewportWidth,
                    preferences: preferences,
                    report: report
                )
            var sheets =
                parsedAuthorSheets[input.identifier]
                .flatMap { $0.content == input.content ? $0.sheets : nil } ?? [:]
            sheets[preferences] = sheet
            parsedAuthorSheets[input.identifier] = .init(content: input.content, sheets: sheets)
            authorSheetParseCount += 1
            return sheet
        }
        linkedSheetPreparation = nil
        parsedAuthorSheets = parsedAuthorSheets.filter { active.contains($0.key) }

        let registered = scripts?.registeredProperties ?? [:]
        if let composedSheet, composedSheet.inputs == inputs, composedSheet.registered == registered {
            return resizedToViewport(composedSheet.sheet)
        }
        documentFonts?.referrers.removeAll(keepingCapacity: true)
        let bound = zip(snapshot.inputs, parsed).map { input, sheet in
            sheet.resolvingFontSources { source, index in
                let imported = index.flatMap { input.content.imports?.sheets[$0] }
                let href = imported?.href ?? input.source?.href
                let policy = imported?.referrerPolicy ?? input.source?.referrerPolicy
                guard let target = Resources.resolve(source, relativeTo: href ?? inlineBase) else {
                    return source
                }
                let key = target.absoluteString
                documentFonts?.referrers[key] = href.map { ($0, policy) }
                return key
            }
        }
        let sheet = LayoutEngine.styleSheet(
            authorSheets: bound,
            user: userStyles,
            scriptingEnabled: scriptingEnabled,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight
        ).registering(registered)
        composedSheet = (inputs, registered, sheet)
        return sheet
    }

    /// Resolves the element's author and user-agent cascade at the current
    /// viewport. Script-visible computed style reads the same cascade that
    /// layout will use for its next paint.
    func computedStyle(for node: Node, pseudoElement: String? = nil) -> ComputedStyle {
        // An iframe's media queries depend on its box size in the embedding document.
        if let frame = embeddingFrame, let parent = frame.parent,
            let box = parent.clientGeometry?.frameViewports()[ObjectIdentifier(frame.element)]?.size,
            box.width != viewportWidth || box.height != viewportHeight
        {
            viewportWidth = box.width
            viewportHeight = box.height
        }
        let inputs = styleInputs
        if computedStyleInputs != inputs {
            computedStyles.removeAll(keepingCapacity: true)
            hiddenStyleRoots.removeAll(keepingCapacity: true)
            computedStyleInputs = inputs
        }
        let sheet = styleSheet
        let hasQueries = sheet.hasContainerQueries
        let id = DocumentTimeline.Target(node, pseudo: pseudoElement)
        var parentStyle: ComputedStyle?
        func sampled(_ base: ComputedStyle) -> ComputedStyle {
            return timeline.computedStyle(
                for: node,
                pseudo: pseudoElement,
                base: base,
                sheet: sheet,
                inheriting: parentStyle
                    ?? (pseudoElement == nil ? node.flatTreeParent : node).flatMap {
                        computedStyles[.init($0, pseudo: nil)]
                    },
                containers: hasQueries
                    ? clientGeometry?.containerSnapshots(for: node, pseudoElement: pseudoElement) ?? [] : []
            )
        }
        if let cached = computedStyles[id] {
            return sampled(cached)
        }
        let connected = node.root(composed: false) === document
        // A pseudo-element's origin is resolved separately and may depend on
        // containers. For ordinary elements track that dependency down the tree.
        var usesContainers = hasQueries && pseudoElement != nil
        var inherited: ComputedStyle = [:]
        var hiddenRoot: Node?
        let viewportSize = clientGeometry?.viewport?.size ?? .zero
        func resolveInheritedLengths(
            for target: Node,
            pseudo: String?,
            parentFontSize: String?,
            rootFontSize: String?,
            containers existing: [ContainerSnapshot]?
        ) {
            let needsUnits = inherited.hasContainerRelativeValue
            let containers: [ContainerSnapshot]
            if let existing {
                containers = existing
            } else if needsUnits {
                usesContainers = true
                containers = clientGeometry?.containerSnapshots(for: target, pseudoElement: pseudo) ?? []
            } else {
                containers = []
            }
            let width = containers.first(where: { $0.width != nil })?.width
            let height = containers.first(where: { $0.height != nil })?.height
            absolutizeInheritedLengths(
                in: &inherited,
                parentFontSize: parentFontSize,
                rootFontSize: rootFontSize,
                viewport: viewportSize,
                containerWidth: width,
                containerHeight: height,
                resolveContainerUnits: clientGeometry?.viewport != nil && (existing != nil || needsUnits)
            )
        }
        if let pseudoElement {
            let origin = computedStyle(for: node)
            parentStyle = origin
            if !hiddenStyleRoots.isEmpty {
                hiddenRoot = node.flatTreeElementAncestors.first {
                    hiddenStyleRoots.contains(ObjectIdentifier($0))
                }
            }
            let root = node.flatTreeElementAncestors.last.map { computedStyle(for: $0) }
            let rootPx =
                root?["font-size"].flatMap {
                    if case .length(let px)? = CSSLength.absoluteValue($0) { px } else { nil }
                } ?? 16
            let containers =
                hasQueries
                ? (clientGeometry?.containerSnapshots(for: node, pseudoElement: pseudoElement) ?? []) : []
            inherited = sheet.style(
                for: sheet.match(node, pseudoElement: pseudoElement),
                inheriting: pseudoElement == "marker" ? styleInheritedByMarker(from: origin) : origin,
                containers: containers,
                rootFontSize: rootPx
            )
            resolveInheritedLengths(
                for: node,
                pseudo: pseudoElement,
                parentFontSize: origin["font-size"],
                rootFontSize: root?["font-size"],
                containers: hasQueries ? containers : nil
            )
            if pseudoElement == "before" || pseudoElement == "after" {
                let parent = origin["display"] ?? "inline"
                let position = inherited["position"] ?? "static"
                if ["flex", "inline-flex", "grid", "inline-grid"].contains(parent)
                    || position == "absolute" || position == "fixed"
                {
                    switch inherited["display"] ?? "inline" {
                    case "inline", "inline-block": inherited["display"] = "block"
                    case "inline-flex": inherited["display"] = "flex"
                    case "inline-grid": inherited["display"] = "grid"
                    case "inline-table": inherited["display"] = "table"
                    default: break
                    }
                }
            }
        } else {
            var rootFontSize: String?
            for ancestor in node.flatTreeElementAncestors.reversed() {
                parentStyle = inherited
                // Reuse the base cascade of connected ancestors already read
                // under these inputs. Apply animation samples after the base cascade.
                if let cached = computedStyles[.init(ancestor, pseudo: nil)] {
                    inherited = cached
                } else {
                    let parentFontSize = inherited["font-size"]
                    let rootPx =
                        rootFontSize.flatMap {
                            if case .length(let px)? = CSSLength.absoluteValue($0) { px } else { nil }
                        } ?? 16
                    let matched = sheet.match(ancestor)
                    if hasQueries && !usesContainers { usesContainers = matched.dependsOnContainers }
                    let containers =
                        hasQueries && usesContainers
                        ? clientGeometry?.containerSnapshots(for: ancestor) ?? [] : nil
                    inherited = sheet.style(
                        for: matched,
                        inheriting: inherited,
                        containers: containers ?? [],
                        rootFontSize: rootPx
                    )
                    resolveInheritedLengths(
                        for: ancestor,
                        pseudo: nil,
                        parentFontSize: parentFontSize,
                        rootFontSize: rootFontSize,
                        containers: containers
                    )
                    // A read on a child also establishes the before-change style
                    // for transitions of registered properties on its ancestors.
                    if ancestor !== node, connected, hiddenRoot == nil, inherited["display"] != "none",
                        sheet.hasRegisteredProperties || inherited["animation-name"] != nil
                    {
                        timeline.updateStyle(
                            for: ancestor,
                            pseudo: nil,
                            style: inherited,
                            sheet: sheet,
                            parentStyle: parentStyle,
                            viewport: viewportSize
                        )
                        if !usesContainers { computedStyles[.init(ancestor, pseudo: nil)] = inherited }
                    }
                }
                rootFontSize = rootFontSize ?? inherited["font-size"] ?? "16px"
                if hiddenRoot == nil, inherited["display"] == "none",
                    timeline.displayExitStyle(
                        for: ancestor,
                        base: inherited,
                        sheet: sheet,
                        parentStyle: parentStyle,
                        viewport: viewportSize
                    ) == nil
                {
                    hiddenRoot = ancestor
                }
            }
        }
        // Only the connected tree guarantees that removal invalidates the
        // identifier before another node can reuse it.
        if !usesContainers, connected {
            computedStyles[id] = inherited
        }
        guard node.root(composed: true) === document else { return inherited }
        if let hiddenRoot {
            if hiddenStyleRoots.insert(ObjectIdentifier(hiddenRoot)).inserted {
                timeline.discardSubtree(hiddenRoot)
            }
            // Hiding removes CSS effects but script-created animations still apply.
            return sampled(inherited)
        }
        timeline.updateStyle(
            for: node,
            pseudo: pseudoElement,
            style: inherited,
            sheet: sheet,
            parentStyle: parentStyle,
            viewport: clientGeometry?.viewport?.size ?? .zero
        )
        return sampled(inherited)
    }

    /// Without a paint pass a paused animation has no deadline to pick up a
    /// changed play state. Refresh only existing CSS targets before sleeping.
    /// An unrelated style read can already have refreshed the cascade cache.
    private func syncHeadlessAnimations(_ scripts: ScriptBridge) {
        let inputs = styleInputs
        if let previous = headlessAnimationInputs, previous == inputs { return }
        guard scripts.observesAnimationLifecycleEvents else { return }
        headlessAnimationInputs = inputs
        var refreshed = Set<DocumentTimeline.Target>()
        for animation in timeline.activeAnimations() {
            guard case .cssAnimation = animation.kind else { continue }
            let pseudo = ElementSelector.pseudoElementName(animation.pseudoElement)
            guard refreshed.insert(.init(animation.target, pseudo: pseudo)).inserted else { continue }
            _ = computedStyle(for: animation.target, pseudoElement: pseudo)
        }
    }

    /// Flush pending style updates into `DocumentTimeline` before `getAnimations()`.
    private func syncAnimations(for scope: ScriptAnimations.AnimationScope) {
        func syncElement(_ element: Node) {
            guard element.isElement else { return }
            _ = computedStyle(for: element)
            _ = computedStyle(for: element, pseudoElement: "before")
            _ = computedStyle(for: element, pseudoElement: "after")
        }
        switch scope {
        case .element(let element, let subtree):
            guard element.root(composed: true) === document else {
                timeline.discardSubtree(element)
                return
            }
            syncElement(element)
            if subtree {
                for descendant in element.descendants { syncElement(descendant) }
            }
        case .treeRoot(let root):
            guard root.root(composed: true) === document else {
                timeline.discardSubtree(root)
                return
            }
            for descendant in root.descendants { syncElement(descendant) }
        }
    }
    public private(set) var images: [String: DecodedImage] = [:]
    private var responsiveImages: [ObjectIdentifier: DecodedImage] = [:]
    private var decodedImages: [ImageResource<URL>: DecodedImage] = [:]
    private var imageVariants: [ImageResource<String>: DecodedImage] = [:]
    private struct CSSImageRevision: Equatable {
        let selectors: UInt64
        let sheets: UInt64
        let preferences: MediaPreferences
    }
    private var cssImageRevision: CSSImageRevision?
    private var cssImageScanDeadline: ContinuousClock.Instant?
    private var attemptedCSSImages = Set<String>()
    public private(set) var icon: CGImage?
    private var documentIcons: DocumentIcons?
    package var iconUpdates: AsyncStream<CGImage?>? { documentIcons?.updates }
    private var documentFonts: DocumentFonts?
    private var modulePreloads: ModulePreloads?
    private var preparedLayout:
        (tree: PreparedLayout, viewport: LayoutViewport, selectors: UInt64, sheets: UInt64)?
    public var fonts: [String: [Data]] {
        documentFonts?.loaded(for: styleSheet.fontFaces) ?? [:]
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
        visibility: Visibility = Visibility(),
        clipboard: ClipboardBackend = ClipboardBackend(),
        inheritedBaseURL: URL? = nil,
        initialBlank: Bool = false,
        isSrcdoc: Bool = false,
        document committed: Node? = nil
    ) {
        self.visibility = visibility
        self.clipboard = clipboard
        self.speculativeSource = committed == nil ? html : nil
        self.document = committed ?? HTMLParser.parse(html, scriptingEnabled: scripting, isSrcdoc: isSrcdoc)
        authorSheets = DocumentStyleSheets(document: document)
        interaction = DocumentInteraction(document: document)
        self.scriptingEnabled = scripting
        location = DocumentLocation(url: url, inheritedBaseURL: inheritedBaseURL, initialBlank: initialBlank)
        self.navigationContext = navigationContext
        self.inlineFrameContext = inlineFrameContext
        allowedNavigation = inlineFrameContext.allowedNavigation
        windowDocument = WindowDocument(
            window: inlineFrameContext.window ?? WindowIdentity(),
            origin: inlineFrameContext.origin(
                for: url,
                inheriting: inheritedBaseURL != nil,
                sandboxed: inlineFrameContext.sandboxedOrigin
            )
        )
        location.windowDocument = windowDocument
        location.document = document
        interaction.notifyActivation = { [weak self] input in
            guard let self else { return }
            windowDocument.notifyActivation(input, at: frameClock())
            if input.triggersActivation {
                scripts?.notifyCloseWatcherActivation()
            }
        }
        interaction.requestCloseDialog = { [weak self] dialog in
            try self?.requestCloseDialog(dialog)
        }
        interaction.dialogContains = { [weak self] dialog, point in
            guard let rects = self?.clientGeometry?.box(for: dialog)?.rects else { return true }
            return rects.contains { $0.contains(point) }
        }
        document.performDialogCommand = { [weak self] dialog, command, button in
            self?.performDialogCommand(command, on: dialog, button: button)
        }
        document.installControlValidators()
        document.sameDocumentFragment = { [weak self] in self?.sameDocumentFragment($0) }
        document.selectorStateDidChange = { [weak self] requiresLayout in
            self?.synchronizeFullscreenDisplayMode()
            self?.clientGeometry?.invalidate(reason: "selector-state")
            if requiresLayout { self?.formControlsChanged = true }
        }
        interaction.focus.isRendered = { [weak self] in self?.isRendered($0) == true }
        interaction.focus.didRequestFocus = { [weak self] in self?.focusEmbeddingFrame() }
    }

    func documentHasFocus() -> Bool {
        guard
            !visibility.hidden,
            visibility.focused,
            windowDocument.window.active === windowDocument,
            !windowDocument.window.isClosed
        else { return false }

        var current = self
        while let frame = current.embeddingFrame {
            guard
                frame.page === current, let parent = frame.parent,
                parent.interaction.focus.focused === frame.element,
                current.windowDocument.window.parent === parent.windowDocument.window,
                parent.windowDocument.window.active === parent.windowDocument
            else {
                return false
            }
            current = parent
        }
        return current.windowDocument.window.parent == nil
    }

    private func focusEmbeddingFrame() {
        guard let frame = embeddingFrame, frame.page === self, let parent = frame.parent else { return }
        parent.interaction.focus.focus(
            frame.element,
            visible: interaction.focus.isVisible,
            preventScroll: true
        )
        if parent.interaction.focus.focused === frame.element {
            _ = parent.interaction.focus.takeChange()
        }
    }

    /// A script may focus an element before first paint or immediately after
    /// a mutation. Only its ancestor chain needs up-to-date computed styles.
    private func isRendered(_ node: Node) -> Bool {
        var style: ComputedStyle = [:]
        let sheet = styleSheet
        for element in node.flatTreeElementAncestors.reversed() {
            style = sheet.style(for: element, inheriting: style)
            if style["display"] == "none" { return false }
        }
        return style["display"] != "contents" && !["hidden", "collapse"].contains(style["visibility"])
    }

    func requestCloseDialog(_ dialog: Node, returnValue: DOMString? = nil, source: Node? = nil) throws {
        try performDialogRequestClose(dialog) {
            closeDialog(dialog, returnValue: returnValue, source: source)
        }
    }

    func closeDialog(_ dialog: Node, returnValue: DOMString? = nil, source: Node? = nil) {
        if let scripts {
            scripts.closeDialog(dialog, returnValue: returnValue, source: source)
            return
        }
        performDialogClose(
            dialog,
            returnValue: returnValue,
            source: source,
            removeOpenAttribute: { $0.removeAttribute("open") },
            restoreFocus: { dialog, previous in
                if dialog.root(composed: true) === document {
                    interaction.focus.restoreFocusAfterClosingDialog(dialog, previouslyFocused: previous)
                }
            },
            markLayoutDirty: { formControlsChanged = true },
            dispatchClose: { dispatch in
                try? dispatch()
            }
        )
    }

    static func initialBlank(window: WindowIdentity, creator: ScriptBridge, request: WindowOpenRequest)
        -> sending Page
    {
        // A new top-level traversable without an opener has no creator
        // document. The later navigation still uses the caller's request.
        let opener = request.noopener ? nil : creator
        let base = opener.map { $0.documentBaseURL.flatMap { URL(string: $0.href) } ?? request.source }
        let page = Page(
            html: "",
            url: request.initialURL,
            scripting: true,
            navigationContext: .sameSite,
            inlineFrameContext: .root,
            inheritedBaseURL: base
        )
        var history = NavigationHistory(opener: opener?.location.history)
        history.commit(request.initialURL)
        page.location.history = history
        page.windowDocument = WindowDocument(
            window: window,
            origin: opener?.windowDocument.origin ?? page.windowDocument.origin,
            initialHref: request.initialHref
        )
        page.mediaCapture = opener?.mediaCapture
        page.permissions = opener?.permissions
        page.midiDevices = opener?.midi.devices
        page.location.windowDocument = page.windowDocument
        if let opener, let base {
            page.windowDocument.fetchClient.update(url: request.source, base: base, policy: opener.policy)
        }
        page.activateWindow()
        return page
    }

    deinit { close() }

    /// Detach document-owned listeners and release the script realm on replacement.
    public func close() {
        stop()
        windowRealm?.hold?.page = nil
        windowRealm?.close()
        windowRealm = nil
        for page in detachedFrames.allObjects { page.close() }
        detachedFrames.removeAllObjects()
    }

    /// Stop the document of a removed frame and keep its realm for the scripts that refer to it.
    func detach() {
        stop()
        windowRealm?.detach()
    }

    /// HTML §7.2.2 `window.stop()`: cancel pending document loads and navigations without closing
    /// the script realm or aborting independent `fetch()`/`XHR` transfers.
    func stopDocumentLoading() {
        linkedSheetPreparation = nil
        documentIcons?.close()
        documentIcons = nil
        documentFonts?.close()
        modulePreloads?.close()
        cssImageScanDeadline = nil
        loader.cancelAll()
        location.pending = nil
        navigation = nil
        plannedSubmissions.removeAll()
        windowDocument.window.context?.cancelPendingNavigation()
        for frame in inlineFrames.values {
            frame.stopLoading()
        }
    }

    private func stop() {
        deferredWindowLoad = nil
        installedLoadDeadline = nil
        documentNetwork = nil
        document.submitForm = nil
        plannedSubmissions.removeAll()
        linkedSheetPreparation = nil
        documentIcons?.close()
        documentIcons = nil
        icon = nil
        documentFonts?.close()
        documentFonts = nil
        modulePreloads?.close()
        modulePreloads = nil
        preparedLayout = nil
        measurementSnapshot = nil
        resolvedStyleSheet = nil
        parsedShadowSheets.removeAll()
        shadowSheets.removeAll()
        images.removeAll()
        decodedImages.removeAll()
        imageVariants.removeAll()
        responsiveImages.removeAll()
        cssImageRevision = nil
        cssImageScanDeadline = nil
        attemptedCSSImages.removeAll()
        audio.close()
        fullscreen.close()
        computedStyles.removeAll()
        hiddenStyleRoots.removeAll()
        selectedFiles.removeAll()
        console.close()
        imageUpdate = nil
        if windowRealm == nil { loader.cancelAll() }
        windowDocument.window.detach(windowDocument)
        pendingResourceTimings.removeAll()
        timeline.close()
        clientGeometry = nil
        scrollAnchor = nil
        closeInlineFrames()
    }

    private func currentMeasurementSnapshotKey(for viewport: LayoutViewport) -> MeasurementSnapshotKey {
        MeasurementSnapshotKey(
            size: viewport.size,
            scale: viewport.scale,
            scrollbarStyle: viewport.scrollbarStyle,
            authorSheetsRevision: authorSheets.revision,
            mediaPreferences: mediaPreferences,
            registeredProperties: scripts?.registeredProperties ?? [:],
            visitedCount: visitedDestinations.count,
            fontRevision: fontRevision,
            imageRevision: imageRevision,
            focusedElement: interaction.focus.focused.map(ObjectIdentifier.init)
        )
    }

    /// A style or text change can reuse the last displayed box tree.
    /// A different viewport, resource set or interaction must start fresh.
    private func presentedCandidate(_ current: LayoutEngine?, for target: LayoutViewport?) -> LayoutEngine? {
        guard let current, let target, let snapshot = presentationSnapshot,
            snapshot.layout === current, snapshot.key == currentMeasurementSnapshotKey(for: target),
            !current.requiresPaintRebuild, !interaction.hasPendingChanges, inlineFrames.isEmpty,
            let scripts, scripts.video.isEmpty, scripts.mediaPresentation.isEmpty,
            scripts.documentFontFaces?.hasScriptFaces != true, !scripts.animatedStylesChanged,
            timeline.nextDeadline == nil, timeline.activeAnimations().isEmpty
        else { return nil }
        return current
    }

    private func presentedStyleUpdate() -> (id: ObjectIdentifier, targets: Set<ObjectIdentifier>?)? {
        guard
            let current = presentedCandidate(
                clientGeometry?.inlineStyleCandidate,
                for: clientGeometry?.viewport
            )
        else { return nil }
        return (ObjectIdentifier(current), clientGeometry?.inlineStyleTargets)
    }

    private func reusableMeasurement(for viewport: LayoutViewport) -> LayoutEngine? {
        if let geometry = clientGeometry,
            let candidate = presentedCandidate(geometry.presentedTextCandidate, for: viewport)
        {
            return geometry.applyPresentedTextCandidate() && !candidate.requiresPaintRebuild ? candidate : nil
        }
        if let candidate = presentedCandidate(clientGeometry?.inlineStyleCandidate, for: viewport) {
            let targets = clientGeometry?.inlineStyleTargets
            if case .rebuild = candidate.updateForGeometry(inlineStyleTargets: targets) { return nil }
            return candidate.requiresPaintRebuild ? nil : candidate
        }
        guard scripts?.mediaPresentation.isEmpty != false,
            scripts?.video.isEmpty != false,
            !interaction.hasPendingChanges,
            scripts?.documentFontFaces == nil,
            let recorded = measurementSnapshot, let measured = recorded.layout,
            recorded.key == currentMeasurementSnapshotKey(for: viewport),
            let reused = clientGeometry?.reusableMeasurement(for: viewport), reused === measured
        else { return nil }
        // A detached canvas can initialize the bindings without contributing a
        // bitmap. Only embedded documents with a viewport can draw child content.
        guard
            scripts?.loadedCanvases == nil
                || !document.flatTreeDescendants.contains(where: { $0.tag == "canvas" }),
            inlineFrames.isEmpty || reused.embeddedViewports().values.allSatisfy({ $0.size == .zero })
        else { return nil }
        if timeline.nextDeadline != nil || scripts?.animatedStylesChanged == true {
            _ = reused.refreshAnimatedStyles()
            guard !reused.requiresPaintRebuild else { return nil }
        }
        return reused
    }

    public func makeLayout(
        viewport: CGSize,
        scale: Double = 1,
        scrollbarStyle: ScrollbarStyle = .overlay
    ) -> LayoutEngine {
        _ = viewportDidResize(to: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        let target = LayoutViewport(size: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        if clientGeometry == nil {
            installClientGeometry(viewport: target)
        }
        runProceduralHiding()
        synchronizeDocument()
        let layout =
            reusableMeasurement(for: target)
            ?? buildLayout(viewport: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        presentationSnapshot = MeasurementSnapshot(
            layout: layout,
            key: currentMeasurementSnapshotKey(for: target)
        )
        // The first observer (or script realm) can appear after the first paint.
        layout.paintObserver = { [weak self] in
            guard let observers = self?.scripts?.intersectionObservers, observers.hasTargets else {
                return nil
            }
            return observers.update
        }
        layout.customHighlightsProvider = { [weak self, weak layout] in
            guard let self, let layout else { return [] }
            var layers: [HighlightLayer] = []
            if let spelling = self.interaction.focus.textEditing.spelling.highlight(in: layout) {
                layers.append(spelling)
            }
            guard let entries = self.scripts?.customHighlightLayers?(), !entries.isEmpty else {
                return layers
            }
            layers.reserveCapacity(layers.count + entries.count)
            for entry in entries {
                guard layout.hasHighlightStyle(named: entry.name) else { continue }
                let ranges = entry.ranges.compactMap { range in
                    layout.textSelection(
                        startContainer: range.startContainer,
                        startOffset: range.startOffset,
                        endContainer: range.endContainer,
                        endOffset: range.endOffset
                    )
                }
                guard !ranges.isEmpty else { continue }
                layers.append(HighlightLayer(name: entry.name, priority: entry.priority, ranges: ranges))
            }
            return layers
        }
        layout.didPresent = { [weak self] layout, viewport, result in
            self?.didPresentGeometry(layout, viewport: viewport)
            self?.scripts?.performance.didPresent(result) {
                layout.contentRegions(in: result, scroll: viewport.scroll)
            }
        }
        if clientGeometry != nil, !inlineFrames.isEmpty {
            layout.didLayoutEmbeddedViewports = { [weak self] viewports in
                for (id, viewport) in viewports {
                    self?.inlineFrames[id]?.resize(to: viewport)
                }
            }
        }
        return layout
    }

    private func didPresentGeometry(_ layout: LayoutEngine, viewport: LayoutViewport) {
        recordScroll(in: layout, viewport: viewport)
        clientGeometry?.didPresent(layout, viewport: viewport)
        scripts?.loadedCanvases?.didPresentFrame()
    }

    /// A headless resize sample has no display-list consumer once paint timing
    /// has finished. Publish the same boxes and advance canvas presentation.
    package func presentAutomationFrame(_ layout: LayoutEngine, scroll: Double) {
        guard let scripts, scripts.resizeObservers.hasTargets, !scripts.intersectionObservers.hasTargets,
            scripts.loadedCanvases?.hasCaptures != true, !scripts.performance.needsPresentationTiming,
            inlineFrames.isEmpty, let viewport = layout.resizeObservationViewport(scroll: scroll)
        else {
            _ = layout.paint(scroll: scroll)
            return
        }
        didPresentGeometry(layout, viewport: viewport)
    }

    func installClientGeometry(viewport: LayoutViewport?) {
        if let viewport { mediaScale = viewport.scale }
        let geometry = ClientGeometry(viewport: viewport) { [weak self] viewport in
            guard let self else { return nil }
            let engine = self.buildLayout(
                viewport: viewport.size,
                scale: viewport.scale,
                scrollbarStyle: viewport.scrollbarStyle
            )
            self.measurementSnapshot = MeasurementSnapshot(
                layout: engine,
                key: self.currentMeasurementSnapshotKey(for: viewport)
            )
            return engine
        }
        geometry.currentStyleContext = { [weak self] in
            guard let self else { return nil }
            return (self.styleSheet, self.timeline)
        }
        geometry.didRequestViewportScroll = { [weak self] layout, viewport in
            self?.recordScroll(in: layout, viewport: viewport)
        }
        geometry.trace = forcedLayoutTrace
        geometry.now = frameClock
        clientGeometry = geometry
        interaction.focus.textEditing.geometry = geometry
        interaction.rangeInteraction.geometry = geometry
        interaction.focus.textEditing.scrollOffsets = scrollOffsets
        interaction.focus.textEditing.onHostEdit = { [weak self] in
            guard let self else { return }
            self.scripts?.needsLayout = true
            self.preparedLayout = nil
            self.clientGeometry?.invalidate()
        }
        scrollOffsets.didScroll = { [weak geometry] node in geometry?.elementDidScroll(node) }
    }

    private var canvasProvider: LayoutEngine.CanvasProvider? {
        guard permitsScripting else { return nil }
        return { [weak self] node in
            guard let canvases = self?.scripts?.loadedCanvases else {
                return (CanvasDimensions(node).size, nil)
            }
            return (canvases.dimensions(of: node).size, canvases.image(for: node))
        }
    }

    private var videoControlsProvider: LayoutEngine.VideoControlsProvider {
        { [weak self] node in
            guard let bridge = self?.scripts else { return nil }
            return node.tag == "audio"
                ? bridge.audio.controlsState(for: node, in: bridge)
                : bridge.video.controlsState(for: node, in: bridge)
        }
    }

    private var imageProvider: LayoutEngine.ImageProvider {
        { [weak self, responsiveImages, mediaPreferences] node, viewport in
            if node.tag == "video" {
                if let stream = self?.scripts?.mediaPresentation.image(for: node) {
                    return (stream, nil)
                }
                let poster = node.imageSource.flatMap { self?.images[$0] }
                return (self?.scripts?.video.image(for: node, poster: poster) ?? poster, nil)
            }
            if node.tag == "object" {
                return (self?.inlineFrames[ObjectIdentifier(node)]?.image, nil)
            }
            let image = responsiveImages[ObjectIdentifier(node)]
            guard node.parent?.tag == "picture" else { return (image, nil) }
            // Source eligibility is independent of the final density. Layout
            // needs the selected size hints before auto widths can be measured.
            let selected = ResponsiveImage(node)?.select(
                for: LayoutViewport(size: viewport),
                preferences: mediaPreferences,
                autoWidth: nil
            )
            return (image, selected?.dimensions)
        }
    }

    /// CSS Font Loading §4.3. The faces that scripts add follow the ones of the style sheets.
    private func fontSources(for sheet: StyleSheet) -> [FontSource] {
        (documentFonts?.sources(for: sheet.fontFaces) ?? []) + (scripts?.documentFontFaces?.sources ?? [])
    }

    private func layoutTree(for viewport: LayoutViewport) -> PreparedLayout {
        let sheet = styleSheet
        defer { preparedLayout = nil }
        if let prepared = preparedLayout, prepared.viewport == viewport,
            prepared.selectors == document.selectorRevision, prepared.sheets == authorSheets.revision
        {
            return prepared.tree
        }
        return makeLayoutTree(for: viewport, sheet: sheet)
    }

    private func makeLayoutTree(
        for viewport: LayoutViewport,
        sheet: StyleSheet,
        initialFonts: [FontSource]? = nil
    ) -> PreparedLayout {
        PreparedLayout(
            document,
            sheet: sheet,
            viewport: viewport.size,
            images: images,
            fontSources: initialFonts ?? fontSources(for: sheet),
            scale: viewport.scale,
            scrollbarStyle: viewport.scrollbarStyle,
            scrollOffsets: scrollOffsets,
            timeline: timeline,
            visitedLink: visitedLink,
            imageProvider: imageProvider,
            canvasProvider: canvasProvider,
            videoControlsProvider: videoControlsProvider
        )
    }

    // Synchronous script reads can reflow without dispatching resize events or observing a paint.
    func buildLayout(
        viewport: CGSize,
        scale: Double,
        scrollbarStyle: ScrollbarStyle
    ) -> LayoutEngine {
        let target = LayoutViewport(size: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        return LayoutEngine(
            layoutTree(for: target),
            timeline: timeline,
            requestFonts: { [weak documentFonts] in documentFonts?.request($0) },
            embeddedContentProvider: { [weak self] id, size, scale, scrollbarStyle in
                self?.inlineFrames[id]?.displayList(
                    viewport: size,
                    scale: scale,
                    scrollbarStyle: scrollbarStyle
                )
            }
        )
    }

    public func scrollOffset(forFragment fragment: String, viewport: CGSize) -> Double {
        makeLayout(viewport: viewport).scrollOffset(forFragment: fragment)
    }

    var needsScrollAnchorUpdate: Bool {
        scrollAnchor?.node != nil && clientGeometry?.awaitsPresentation == true
            && clientGeometry?.viewport?.scroll == location.history.scroll
    }

    private func recordScroll(in layout: LayoutEngine, viewport: LayoutViewport) {
        location.history.scroll = viewport.scroll
        scrollAnchor = layout.scrollAnchor(in: viewport)
    }

    package func takeRequestedScroll() -> Double? {
        clientGeometry?.takeRequestedScroll()
    }

    /// A host may keep its own scroll position. Only compensate for reflow if
    /// it is still showing the position where we selected the anchor.
    package func takeRequestedScroll(
        in layout: LayoutEngine,
        explicit: Double? = nil,
        preserving scroll: Double? = nil
    ) -> Double? {
        defer { location.pendingScroll = nil }
        if let requested = takeRequestedScroll() {
            guard needsScrollAnchorUpdate else { return requested }
            return adjustedScroll(in: layout, preserving: requested) ?? requested
        }
        if let explicit { return explicit }
        switch location.pendingScroll {
        case .position(let offset): return offset
        case .fragment(let fragment):
            return layout.fragmentScrollOffset(fragment, from: history.scroll ?? 0)
        case nil:
            return adjustedScroll(in: layout, preserving: scroll)
        }
    }

    private func adjustedScroll(in layout: LayoutEngine, preserving scroll: Double?) -> Double? {
        guard let scroll, scroll > 0, scroll == location.history.scroll,
            let anchor = scrollAnchor, let viewport = clientGeometry?.viewport
        else { return nil }
        let adjusted = layout.anchoredScrollOffset(
            for: anchor,
            from: scroll,
            viewportHeight: viewport.size.height
        )
        return adjusted == scroll ? nil : adjusted
    }

    public func layout(
        viewport: CGSize,
        scroll: Double? = nil,
        scale: Double = 1,
        scrollbarStyle: ScrollbarStyle = .overlay
    ) -> LayoutResult {
        let layout = makeLayout(viewport: viewport, scale: scale, scrollbarStyle: scrollbarStyle)
        let previous = location.history.scroll ?? 0
        let offset: Double
        if let requested = takeRequestedScroll(in: layout, explicit: scroll, preserving: previous) {
            offset = requested
        } else if previous > 0 {
            offset = max(0, min(layout.contentHeight - viewport.height, previous))
        } else {
            offset = url.fragment(percentEncoded: true).map { layout.fragmentScrollOffset($0, from: 0) } ?? 0
        }
        return layout.paint(scroll: offset)
    }

    /// Milestones of the current document, including its blocking resources.
    /// A script navigation starts a new document and resets the count.
    public enum LoadProgress: Int, Sendable {
        case requesting, parsed, stylesLoaded, domReady, complete

        public var fraction: Double { Double(rawValue) / Double(Self.complete.rawValue) }
    }

    public typealias ProgressHandler = @Sendable (LoadProgress) async -> Void

    /// A view may show immutable paint commands while the new document is still
    /// private to its loader. Input and history belong to the committed page.
    package typealias LoadingPreview = @MainActor @Sendable (DisplayList, Double) -> Void

    /// A successful handoff leaves the previous document in place.
    public struct DownloadStarted: Error {
        public let download: Download
    }

    /// The response is a directory listing to present in the shell's native folder view.
    package struct FolderLoaded: Error, Sendable {
        package let url: URL
        package let listing: FileListing
    }

    /// Interactive callers can present early. Capture tools can wait for the load event
    /// and optionally supply a deadline, while remaining cancellable in both modes.
    public enum LoadCompletion: Sendable {
        case interactive
        case windowLoad(timeout: Duration? = nil)
        /// A host which installs the document before awaiting the load event.
        case windowLoadAfterInstallation(timeout: Duration)
    }

    /// Host-provided display, input, storage, and media environment for a loaded page.
    package struct HostEnvironment: Sendable {
        package var viewport: LayoutViewport?
        package var screen: ScreenMetrics?
        package var windowMetrics: WindowMetrics?
        package var preferences: ClientHintPreferences?
        package var visibility: Visibility
        package var clipboard: ClipboardBackend
        package var downloadFolder: URL?
        package var mediaCapture: (any ScriptMediaCaptureProvider)?
        package var permissions: (any ScriptPermissionProvider)?
        package var midiDevices: (any MIDIDeviceProvider)?

        package init(
            viewport: LayoutViewport? = nil,
            screen: ScreenMetrics? = nil,
            windowMetrics: WindowMetrics? = nil,
            preferences: ClientHintPreferences? = nil,
            visibility: Visibility = Visibility(),
            clipboard: ClipboardBackend = ClipboardBackend(),
            downloadFolder: URL? = nil,
            mediaCapture: (any ScriptMediaCaptureProvider)? = nil,
            permissions: (any ScriptPermissionProvider)? = nil,
            midiDevices: (any MIDIDeviceProvider)? = nil
        ) {
            self.viewport = viewport
            self.screen = screen
            self.windowMetrics = windowMetrics
            self.preferences = preferences
            self.visibility = visibility
            self.clipboard = clipboard
            self.downloadFolder = downloadFolder
            self.mediaCapture = mediaCapture
            self.permissions = permissions
            self.midiDevices = midiDevices
        }
    }

    /// Navigation, history, logging, and completion options for `Page.load`.
    package struct LoadOptions: Sendable {
        package var scripting: Bool
        package var networkLog: NetworkLog?
        package var history: NavigationHistory
        package var context: AuxiliaryContext?
        package var auxiliary: AuxiliaryNavigation?
        package var submission: FormNavigation?
        package var replacing: NavigationHistory.Entry?
        package var restoring: Bool
        package var observeIcons: Bool
        /// Hosts staging a replacement call didInstall after retiring the old document.
        package var replacingDocument: Bool
        package var preview: LoadingPreview?
        package var completion: LoadCompletion
        package var automation: PageAutomationOptions?
        package var forcedLayoutTrace: ForcedLayoutTrace?

        package init(
            scripting: Bool = true,
            networkLog: NetworkLog? = nil,
            history: NavigationHistory = NavigationHistory(),
            context: AuxiliaryContext? = nil,
            auxiliary: AuxiliaryNavigation? = nil,
            submission: FormNavigation? = nil,
            replacing: NavigationHistory.Entry? = nil,
            restoring: Bool = false,
            observeIcons: Bool = false,
            replacingDocument: Bool = false,
            preview: LoadingPreview? = nil,
            completion: LoadCompletion = .interactive,
            automation: PageAutomationOptions? = nil,
            forcedLayoutTrace: ForcedLayoutTrace? = nil
        ) {
            self.scripting = scripting
            self.networkLog = networkLog
            self.history = history
            self.context = context
            self.auxiliary = auxiliary
            self.submission = submission
            self.replacing = replacing
            self.restoring = restoring
            self.observeIcons = observeIcons
            self.replacingDocument = replacingDocument
            self.preview = preview
            self.completion = completion
            self.automation = automation
            self.forcedLayoutTrace = forcedLayoutTrace
        }
    }

    private struct DocumentPolicies: Sendable {
        var inheritedPolicy: ScriptPolicy? = nil
        var hintContainer: ClientHintPolicy.Container? = nil
        var permissionsPolicy: [String] = []
        var policyHeaders: [String] = []
        var referrerHeaders: [String] = []
        var crossedOrigin = false
        var referrer: String = ""
        var embedderPolicy: String? = nil

        static func from(
            _ response: Response,
            inheritedPolicy: ScriptPolicy?,
            hintContainer: ClientHintPolicy.Container?
        ) -> Self {
            Self(
                inheritedPolicy: inheritedPolicy,
                hintContainer: hintContainer,
                permissionsPolicy: response.headerValues(for: "Permissions-Policy"),
                policyHeaders: response.headerValues(for: "Content-Security-Policy"),
                referrerHeaders: response.headerValues(for: "Referrer-Policy"),
                crossedOrigin: response.crossedOrigin,
                referrer: response.referrer ?? "",
                embedderPolicy: response.headerValues(for: "Cross-Origin-Embedder-Policy").first
            )
        }
    }

    public static func load(
        _ url: URL,
        source: NavigationSource = .direct,
        session: BrowserSession = BrowserSession(),
        scripting: Bool = true,
        viewport: LayoutViewport? = nil,
        screen: ScreenMetrics? = nil,
        windowMetrics: WindowMetrics? = nil,
        preferences: ClientHintPreferences? = nil,
        downloadFolder: URL? = nil,
        networkLog: NetworkLog? = nil,
        waitingFor completion: LoadCompletion = .interactive,
        isolation: isolated (any Actor)? = #isolation,
        progress: @escaping ProgressHandler = { _ in }
    ) async throws -> sending Page {
        try await load(
            url,
            source: source,
            session: session,
            environment: HostEnvironment(
                viewport: viewport,
                screen: screen,
                windowMetrics: windowMetrics,
                preferences: preferences,
                downloadFolder: downloadFolder
            ),
            options: LoadOptions(
                scripting: scripting,
                networkLog: networkLog,
                completion: completion
            ),
            isolation: isolation,
            progress: progress
        )
    }

    package static func load(
        _ url: URL,
        source: NavigationSource = .direct,
        session: BrowserSession = BrowserSession(),
        environment: HostEnvironment = HostEnvironment(),
        options: LoadOptions = LoadOptions(),
        isolation: isolated (any Actor)? = #isolation,
        progress: @escaping ProgressHandler = { _ in }
    ) async throws -> sending Page {
        if let entry = options.replacing, !options.history.contains(entry) { throw CancellationError() }
        var target = url
        var navigationSource = options.auxiliary.map { NavigationSource.initiatedBy($0.source) } ?? source
        var opening = options.auxiliary
        if let auxiliary = options.auxiliary,
            auxiliary.url != url || options.context?.isCurrent(auxiliary) != true
        {
            throw CancellationError()
        }
        var form = options.submission
        var attempt: NetworkLog.Navigation?
        defer { attempt?.abort() }
        while true {
            try Task.checkCancellation()
            attempt = try options.networkLog?.beginNavigation(replacing: attempt)
            await progress(.requesting)
            var attemptOptions = options
            attemptOptions.auxiliary = opening
            attemptOptions.submission = form
            attemptOptions.preview = target == url ? options.preview : nil
            let page = try await loadDocument(
                target,
                source: navigationSource,
                session: session,
                environment: environment,
                options: attemptOptions,
                navigation: attempt,
                progress: progress
            )
            try Task.checkCancellation()
            form = nil
            opening = nil
            switch page.navigation {
            case .none, .traverse: break
            case .submit(let request):
                form = request
                target = request.url
                navigationSource = .initiatedBy(request.source)
                continue
            case .reload:
                target = page.url
                navigationSource = .scriptReload
                continue
            case .navigate(let next, _):
                target = next
                navigationSource = .initiatedBy(page.url)
                continue
            }
            if !options.observeIcons { try await page.loadDeclaredIcon() }
            await progress(.complete)
            // Commit on the caller's executor after the final suspension, so
            // a cancelled load cannot retire the page the caller still owns.
            try Task.checkCancellation()
            if let context = options.context {
                try context.commit(
                    page.windowDocument,
                    navigation: options.auxiliary,
                    log: attempt,
                    at: page.frameClock()
                )
            } else {
                try attempt?.commit()
            }
            attempt = nil
            if options.observeIcons { page.updateIcons(in: page.document.descendants) }
            return page
        }
    }

    private static func loadDocument(
        _ url: URL,
        source: NavigationSource,
        session: BrowserSession,
        environment: HostEnvironment,
        options: LoadOptions,
        navigation: NetworkLog.Navigation?,
        progress: @escaping ProgressHandler
    ) async throws -> sending Page {
        let timeOrigin = ContinuousClock.now
        var hints = ClientHintContext.navigation
        hints.preferences =
            environment.preferences ?? .init(dark: false, reducedMotion: false, reducedTransparency: false)
        if let viewport = environment.viewport { hints.setViewport(viewport.size, scale: viewport.scale) }
        var network = DocumentNetwork(navigation: navigation, hints: hints)
        let initiator: URL? = if case .initiatedBy(let origin) = source { origin } else { nil }
        let inspector = network.source(.document, from: initiator)
        let response: Response
        if url.isFileURL {
            if case .initiatedBy(let origin) = source, !origin.isFileURL {
                throw BrowserSessionError.policyRejected
            }
            let hop = inspector.begin(url)
            do {
                response = try LocalFileListing.loadResponse(at: url)
                hop.finish(response)
            } catch {
                hop.fail(error)
                throw error
            }
        } else {
            var requestPolicy =
                options.auxiliary?.requestPolicy
                ?? options.submission.map { submission in ResourceRequestPolicy { submission.allows($0) } }
                ?? ResourceRequestPolicy { _ in true }
            let opener = options.context?.isInitialBlank == true ? options.auxiliary : nil
            requestPolicy.filter = FilterContext(tab: url, openedFrom: opener?.requestPolicy.filter)
            response = try await session.navigate(
                to: url,
                source: source,
                requestPolicy: requestPolicy,
                downloadFolder: environment.downloadFolder,
                inspector: inspector,
                referrerPolicy: options.auxiliary?.referrerPolicy ?? options.submission?.referrerPolicy,
                formPost: options.submission?.post,
                opaqueInitiator: options.submission?.opaqueInitiator ?? false,
                clientHints: hints
            )
            if let download = response.download { throw DownloadStarted(download: download) }
        }
        if response.mimeType == FileListing.mediaType, let listing = FileListing(body: response.data) {
            throw FolderLoaded(url: response.url, listing: listing)
        }
        try Task.checkCancellation()
        network.timing = NavigationTiming(
            response: response,
            origin: timeOrigin,
            source: source,
            restoring: options.restoring
        )
        var root = InlineFrameContext.root
        root.window = options.context?.window(for: response)
        let content = NavigatedDocument.content(for: response)
        let page = Page(
            html: content.html,
            url: response.url,
            scripting: options.scripting,
            navigationContext: response.navigationContext,
            inlineFrameContext: root,
            visibility: environment.visibility,
            clipboard: environment.clipboard,
            document: content.document
        )
        page.mediaCapture = environment.mediaCapture
        page.permissions = environment.permissions
        page.midiDevices = environment.midiDevices
        page.gemini = response.gemini
        if let windowMetrics = environment.windowMetrics { page.updateWindowMetrics(windowMetrics) }
        if let charset = content.charset { page.document.documentCharset = charset }
        page.document.documentLastModified = response.lastModified?.timeIntervalSince1970
        var provisional = options.history
        provisional.commit(response.url, replacing: options.replacing, restoring: options.restoring)
        page.location.history = provisional
        page.awaitingInstallation = options.replacingDocument
        if let target = options.replacing {
            page.swapType =
                !options.restoring ? .replace : target == options.history.current ? .reload : .traverse
        }
        page.location.restoreScroll()
        if let automation = options.automation { page.applyAutomationOptions(automation) }
        page.forcedLayoutTrace = options.forcedLayoutTrace
        await progress(.parsed)
        try await page.prepare(
            response: response,
            session: session,
            viewport: environment.viewport,
            screen: environment.screen,
            network: network,
            preview: response.url == url ? options.preview : nil,
            progress: progress,
            timeOrigin: timeOrigin,
            waitingFor: options.completion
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
                policies: DocumentPolicies(
                    policyHeaders: policyHeaders,
                    referrerHeaders: referrerHeaders,
                    embedderPolicy: embedderPolicy
                ),
                viewport: viewport,
                screen: screen,
                network: DocumentNetwork(navigation: networkLog?.navigate()),
                progress: progress,
                now: now
            )
            try await loadDeclaredIcon()
        }
    }

    func prepare(
        response: Response,
        inheritedPolicy: ScriptPolicy? = nil,
        hintContainer: ClientHintPolicy.Container? = nil,
        session: BrowserSession,
        viewport: LayoutViewport?,
        screen: ScreenMetrics?,
        network: DocumentNetwork,
        preview: LoadingPreview? = nil,
        progress: ProgressHandler = { _ in },
        timeOrigin: ContinuousClock.Instant,
        waitingFor completion: LoadCompletion = .interactive,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) async throws {
        var network = network
        if network.timing == nil, response.navigationTiming != nil {
            network.timing = NavigationTiming(response: response, origin: timeOrigin)
        }
        if inlineFrameContext.ancestorURLs.isEmpty {
            network.clientHints.requested = response.acceptedClientHints
        }
        let policies = DocumentPolicies.from(
            response,
            inheritedPolicy: inheritedPolicy,
            hintContainer: hintContainer
        )
        try await withTaskExecutorPreference(DocumentExecutor.shared) { [network] in
            try await prepare(
                session: session,
                scripting: scriptingEnabled,
                policies: policies,
                viewport: viewport,
                screen: screen,
                network: network,
                preview: preview,
                progress: progress,
                timeOrigin: timeOrigin,
                waitingFor: completion,
                now: now
            )
        }
    }

    private func prepare(
        session: BrowserSession,
        scripting: Bool,
        policies: DocumentPolicies,
        viewport: LayoutViewport?,
        screen: ScreenMetrics?,
        network: DocumentNetwork,
        preview: LoadingPreview? = nil,
        progress: ProgressHandler = { _ in },
        timeOrigin: ContinuousClock.Instant? = nil,
        waitingFor completion: LoadCompletion = .interactive,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) async throws {
        close()
        #if DEBUG
            // Silence only this test process's playback. Received audio still
            // reaches the decoder, statistics and media stream consumers.
            if ProcessInfo.processInfo.environment["BROWSER_TEST_MUTE_AUDIO"] == "1" {
                audio.setTabMuted(true)
            }
        #endif
        if windowDocument.window.embedder != nil { audio.muteUntilAttached() }
        var filtered = network
        filtered.filter = network.filter ?? FilterContext(tab: url)
        let network = filtered
        documentNetwork = network
        let hiding = await ElementHiding.rules(for: filtered.filter, in: session)
        userStyles = hiding?.styles
        proceduralHiding = hiding.flatMap { ProceduralHiding($0.procedural) }
        documentReferrer = policies.referrer
        swapEntry = policies.crossedOrigin ? nil : history.current
        // Headless renders use the initial output canvas as a fixed virtual display.
        screenMetrics = screen ?? ScreenMetrics(size: viewport?.size ?? .zero)
        if !hasWindowMetrics {
            setWindowMetrics(WindowMetrics(viewport: viewport?.size ?? .zero), fromHost: false)
        }
        displayPreferences = network.clientHints.preferences
        parsedShadowSheets.removeAll()
        shadowSheets.removeAll()
        resolvedStyleSheet = nil
        measurementSnapshot = nil
        viewportWidth = Double(viewport?.size.width ?? 0)
        viewportHeight = viewport.map { Double($0.size.height) }
        console = network.console
        let sandboxPolicies = FrameSandbox.policies(in: policies.policyHeaders)
        permitsScripting =
            scriptingEnabled && scripting && sandboxPolicies.allSatisfy(\.allowsScripts)
        permitsForms =
            inlineFrameContext.allowsForms && sandboxPolicies.allSatisfy(\.allowsForms)
        allowedNavigation = sandboxPolicies.reduce(inlineFrameContext.allowedNavigation) {
            $0.intersection($1.navigation)
        }
        document.submitForm = { [weak self] form, trigger in
            guard let self else { return }
            performScriptOperation { try planSubmission(form, trigger: trigger) }
        }
        sandboxedOrigin =
            inlineFrameContext.sandboxedOrigin
            || sandboxPolicies.contains { !$0.preservesOrigin }
        windowDocument = WindowDocument(
            window: windowDocument.window,
            origin: inlineFrameContext.origin(
                for: url,
                inheriting: inheritedBaseURL != nil,
                sandboxed: sandboxedOrigin
            )
        )
        location.windowDocument = windowDocument
        if inlineFrameContext.window == nil { activateWindow() }
        var elements: [Node] = []
        Node.forEachShadowIncluding([document]) { node in
            if node !== document { elements.append(node) }
        }
        let documentElements = document.descendants
        document.hidesNonces = !policies.policyHeaders.isEmpty
        if document.hidesNonces {
            for element in elements { element.hideNonce() }
        }
        if permitsScripting
            || !inlineFrameContext.ancestorURLs.isEmpty
            || elements.contains(where: {
                $0.isTextEntryControl || $0.isRangeInput || ResponsiveImage($0) != nil
            })
        {
            installClientGeometry(viewport: viewport)
        }
        frameClock = now
        clientGeometry?.now = now
        let resolvedOrigin = timeOrigin ?? now()
        self.timeOrigin = resolvedOrigin
        timeline = DocumentTimeline(now: now, origin: resolvedOrigin)
        requestedHidden = visibility.hidden
        var resources = Resources(base: url, session: session, network: network)
        // A fresh console must see warnings even when preparing the same DOM again.
        parsedAuthorSheets.removeAll()
        composedSheet = nil
        authorSheets.begin(elements)
        let needsScripts =
            permitsScripting
            && (!automationOptions.preloadScripts.isEmpty
                || elements.contains {
                    ($0.tag == "script" && $0.scriptKind != nil) || ScriptBridge.hasContentHandler($0)
                        || ($0.tag == "video" && $0.namespace == .html)
                        // An audio element with a control bar plays without any script on the page.
                        || $0.hasNativeVideoControls
                })
        var policy =
            policies.inheritedPolicy
            ?? ScriptPolicy(
                documentURL: url,
                headerValues: policies.policyHeaders,
                embedderPolicy: policies.embedderPolicy,
                ancestorURLs: inlineFrameContext.ancestorURLs
            )
        policy.network = network
        policy.opaqueOrigin = sandboxedOrigin
        var hints = network.clientHints
        hints.isSecureContext = policy.isSecureContext
        hints.policy = ClientHintPolicy(
            origin: windowDocument.origin,
            permissionsPolicy: policies.permissionsPolicy,
            container: policies.hintContainer
        )
        if let viewport { hints.setViewport(viewport.size, scale: viewport.scale) }
        network.clientHints = hints
        let metadata = ClientHintMetadata.capture(
            documentElements,
            isTopLevel: inlineFrameContext.ancestorURLs.isEmpty,
            isSecureContext: policy.isSecureContext
        )
        if !sandboxedOrigin {
            policy.blobURLs = session.blobURLs.environment(
                for: url,
                ancestors: inlineFrameContext.ancestorURLs
            )
        }
        if let referrer = ReferrerPolicy.last(in: policies.referrerHeaders) {
            policy.referrerPolicy = referrer
        }
        let fonts = DocumentFonts(resources: resources, now: frameClock)
        documentFonts = fonts
        let modules = permitsScripting ? ModulePreloads(resources: resources, now: frameClock) : nil
        modulePreloads = modules
        resources.modulePreloads = modules?.transfers
        var prepared = false
        defer {
            if !prepared {
                fonts.close()
                modules?.close()
            }
        }
        // Discover hints in parser order, before waiting for blocking stylesheets.
        var discoveryPolicy = policy
        discoveryPolicy.network = network.snapshot()
        var sheetPolicies = [discoveryPolicy]
        baseHref = nil
        var sheetOwners: [StyleSheetLoader.Owner] = []
        var sheetNodes: [(node: Node, text: String?)] = []
        var scheduledSheetURLs: Set<URL> = []
        for node in elements {
            switch node.tag {
            case "base"
            where node.namespace == .html && baseHref == nil && node.root(composed: false) === document:
                baseHref = node["href"]
            case "meta" where node.root(composed: false) === document:
                var changed = false
                if let update = metadata[ObjectIdentifier(node)], let current = discoveryPolicy.network {
                    let next = current.snapshot()
                    update.apply(to: &next.clientHints)
                    discoveryPolicy.network = next
                    changed = true
                }
                if discoveryPolicy.applyParserPolicy(node) || changed {
                    sheetPolicies.append(discoveryPolicy)
                }
            case "style" where node.isStyleSheetOwner && DocumentStyleSheets.isCSS(node):
                let text = node.textContent
                let css = authorSheets.styleText(text)
                guard ImportPrelude.hasImports(in: css) else { break }
                sheetNodes.append((node, text))
                sheetOwners.append(.style(css: css, base: linkBaseURL, policy: sheetPolicies.count - 1))
            case "link":
                if let link = DocumentStyleSheets.Link(node),
                    let url = Resources.resolve(link.href, relativeTo: linkBaseURL)
                {
                    let request = StyleSheetRequest(
                        link,
                        nonce: node.policyNonce,
                        url: url,
                        document: resources.base,
                        policy: discoveryPolicy
                    )
                    scheduledSheetURLs.insert(url)
                    sheetNodes.append((node, nil))
                    sheetOwners.append(.link(request, policy: sheetPolicies.count - 1))
                }
                if let modules, let link = DocumentStyleSheets.Link(node, relation: .modulepreload) {
                    modules.discover(node, link: link, base: linkBaseURL, policy: discoveryPolicy)
                }
                fonts.preloads.discover(
                    node,
                    base: linkBaseURL,
                    width: viewportWidth,
                    policy: discoveryPolicy
                )
            default: break
            }
        }
        let scanSource = speculativeSource
        speculativeSource = nil
        let speculative = SpeculativePreloads()
        speculativePreloads = speculative
        defer {
            speculative.cancelRemaining()
            if speculativePreloads === speculative { speculativePreloads = nil }
        }
        if let scanSource, inlineFrameContext.ancestorURLs.isEmpty {
            // Top-level navigations speculate ahead of stylesheets and blocking
            // scripts. Child frames defer so inline message handlers register
            // before a blocking script pauses the parser.
            speculative.start(
                html: scanSource,
                baseURL: inheritedBaseURL ?? url,
                scriptingEnabled: scripting,
                permitsScripting: permitsScripting,
                policy: policy,
                network: network.snapshot(),
                imageNetwork: discoveryPolicy.network,
                resources: resources,
                viewport: viewport,
                mediaPreferences: mediaPreferences,
                scheduledSheetURLs: scheduledSheetURLs
            )
        }
        // A stylesheet blocks load and rendering. Without scripts or content
        // handlers there is nothing it can delay before the parser becomes
        // interactive or DOMContentLoaded fires. Keep the loader's progress
        // notification below, after CSS installs.
        let stylesDelayDOMContentLoaded = needsScripts
        if !stylesDelayDOMContentLoaded {
            try Task.checkCancellation()
            try becomeInteractive(using: network, bridge: nil)
            try dispatchDOMContentLoaded(using: network)
        }
        let loadedSheets: [StyleSheetLoader.Loaded]
        let bridge: ScriptBridge?
        if sheetOwners.isEmpty {
            loadedSheets = []
            await progress(.stylesLoaded)
            guard documentFonts === fonts else { throw CancellationError() }
            bridge = needsScripts ? try installScripts(policy: policy, session: session) : nil
        } else {
            let sheetsTask = Task { [resources, sheetPolicies, opaqueOrigin = sandboxedOrigin, sheetOwners] in
                var sheetLoader = StyleSheetLoader(
                    resources: resources,
                    policies: sheetPolicies,
                    opaqueOrigin: opaqueOrigin
                )
                return try await sheetLoader.load(sheetOwners)
            }
            defer { sheetsTask.cancel() }
            // Overlap script realm setup and speculative module parsing with
            // blocking stylesheet fetches. No script executes and no import map
            // resolution happens until after stylesheets finish loading.
            let installed = needsScripts ? try installScripts(policy: policy, session: session) : nil
            bridge = installed
            let candidateModules = installed != nil ? speculative.orderedModuleFetches : []
            if let installed, !candidateModules.isEmpty {
                let (stream, continuation) = AsyncStream<SheetWaitEvent>.makeStream()
                var watchers: [Task<Void, Never>] = []
                watchers.reserveCapacity(candidateModules.count + 1)
                watchers.append(
                    Task {
                        let result: Result<[StyleSheetLoader.Loaded], Error>
                        do {
                            result = .success(try await sheetsTask.value)
                        } catch {
                            result = .failure(error)
                        }
                        continuation.yield(.sheets(result))
                    }
                )
                for (moduleURL, fetchTask) in candidateModules {
                    watchers.append(
                        Task {
                            let result = await fetchTask.value
                            continuation.yield(.module(moduleURL, result))
                        }
                    )
                }
                defer {
                    for watcher in watchers { watcher.cancel() }
                    continuation.finish()
                }
                var finishedSheets: Result<[StyleSheetLoader.Loaded], Error>?
                try await withTaskCancellationHandler {
                    for await event in stream {
                        switch event {
                        case .sheets(let result):
                            finishedSheets = result
                        case .module(let moduleURL, .success(let response)):
                            try Task.checkCancellation()
                            installed.modules.preparse(response, identity: moduleURL.absoluteString)
                        case .module(_, .failure):
                            break
                        }
                        if finishedSheets != nil { break }
                    }
                } onCancel: {
                    sheetsTask.cancel()
                    continuation.finish()
                }
                loadedSheets = try (finishedSheets ?? .failure(CancellationError())).get()
            } else {
                loadedSheets = try await withTaskCancellationHandler {
                    try await sheetsTask.value
                } onCancel: {
                    sheetsTask.cancel()
                }
            }
            await progress(.stylesLoaded)
            guard documentFonts === fonts else { throw CancellationError() }
        }
        defer {
            if !prepared, let bridge {
                bridge.close()
                if windowRealm === bridge { windowRealm = nil }
            }
        }
        if loadedSheets.contains(where: \.failed) { record(.resourceLoadFailure) }
        var sheets: [ObjectIdentifier: StyleSheetLoader.Loaded] = [:]
        for ((node, text), loaded) in zip(sheetNodes, loadedSheets) {
            sheets[ObjectIdentifier(node)] = loaded
            if let text {
                authorSheets.setImports(loaded.imports, graph: loaded.graph, of: node, source: text)
            }
        }
        if bridge != nil { inlineFrameContext.acceptMessages(in: windowDocument) }
        if let bridge, let scriptlets = hiding?.scriptlets, !scriptlets.isEmpty {
            try await runTask(using: bridge, session: session) {
                try bridge.evaluate(Scriptlet.program(for: scriptlets), sourceName: Scriptlet.sourceName)
            }
        }
        if let bridge, !automationOptions.preloadScripts.isEmpty {
            for source in automationOptions.preloadScripts {
                try await runTask(using: bridge, session: session) {
                    try bridge.evaluate(source, sourceName: "preload")
                }
            }
        }
        // Publish in parser order. Links sharing one request also share one timing entry.
        var reportedSheets: Set<StyleSheetLoader.Key> = []
        func reportSheets(of node: Node) {
            guard let loaded = sheets[ObjectIdentifier(node)] else { return }
            for rejection in loaded.rejections where reportedSheets.insert(rejection.key).inserted {
                bridge?.reportResourceViolation(rejection.violation)
            }
            let transfers = loaded.transfers
            guard !transfers.isEmpty else { return }
            let media = node["media"] ?? ""
            let blocking =
                node.parent?.tag == "head"
                && (media.isEmpty
                    || MediaQuery(media, preferences: mediaPreferences)
                        .matches(viewportWidth: viewportWidth, viewportHeight: viewportHeight))
            for transfer in transfers where reportedSheets.insert(transfer.key).inserted {
                recordElementTiming(
                    transfer.response,
                    initiator: transfer.isImport ? "css" : "link",
                    renderBlocking: blocking
                )
            }
        }
        var pendingFrameScripts: [Node] = []
        var deferred: [(Node, DocumentScript, ScriptPolicy, SpeculativePreloads.PolicyStamp)] = []
        var parserAsync: ParserAsyncScripts?
        defer { parserAsync?.cancel() }
        var activeMetaCSPs: [String] = []
        var activeReferrer = policy.referrerPolicy
        var original = elements.makeIterator()
        var inserted: [Node] = []
        // The tree is complete before scripts run. A base element that the
        // parser would not have reached yet cannot affect a script.
        var unreachedBases = Set(
            elements.lazy.filter { $0.tag == "base" && $0.namespace == .html }.map(ObjectIdentifier.init)
        )
        while let node = inserted.popLast() ?? original.next() {
            try Task.checkCancellation()
            bridge?.installContentHandlers(on: node)
            if node.tag == "video", node.namespace == .html { _ = bridge?.video.element(for: node) }
            switch node.tag {
            case "style":
                reportSheets(of: node)
                activateStyleSheet(node)
            case "link":
                reportSheets(of: node)
                let loaded = sheets[ObjectIdentifier(node)]
                activateStyleSheet(
                    node,
                    externalSheet: loaded?.sheet.map {
                        .init(node: node, external: $0, imports: loaded?.imports, graph: loaded?.graph)
                    }
                )
            case "meta" where node.root(composed: false) === document:
                metadata[ObjectIdentifier(node)]?.apply(to: &network.clientHints)
                if node["name"]?.lowercased() == "referrer", let content = node["content"],
                    let referrer = ReferrerPolicy(
                        rawValue: content.trimmingCharacters(in: .whitespaces).lowercased()
                    )
                {
                    activeReferrer = referrer
                }
                if node.parent?.tag == "head",
                    node["http-equiv"]?.lowercased() == "content-security-policy",
                    let content = node["content"]
                {
                    activeMetaCSPs.append(content)
                }
                if let bridge {
                    bridge.policy.applyParserPolicy(node)
                } else {
                    policy.applyParserPolicy(node)
                }
            case "base": unreachedBases.remove(ObjectIdentifier(node))
            case "script":
                // An XML frame is parsed in isolation. Run inline XHTML scripts
                // on the parent event loop once the frame can access its parent.
                if bridge != nil, !document.isHTMLDocument, inlineFrameContext.window != nil,
                    node.scriptState == .parserInserted, node["src"] == nil, case .classic = node.scriptKind
                {
                    pendingFrameScripts.append(node)
                    break
                }
                guard let bridge, var script = node.prepareScript(in: document, parser: true) else { break }
                let base =
                    unreachedBases.isEmpty
                    ? linkBaseURL
                    : baseURL(
                        href: document.descendants.filter { !unreachedBases.contains(ObjectIdentifier($0)) }
                            .firstBaseHref
                    )
                if !script.resolveAddress(against: base) {
                    // Preparation fails without a fetch and leaves the error event to a later task.
                    bridge.loader.enqueue(
                        script,
                        element: node,
                        address: "",
                        base: url,
                        policy: bridge.policy
                    )
                    break
                }
                if case .importMap = script.kind {
                    bridge.processImportMap(script)
                    break
                }
                if case .module(let credentials) = script.kind {
                    script.moduleEntry = Result {
                        try bridge.modules.prepareEntry(
                            script,
                            at: base,
                            credentials: credentials,
                            policy: bridge.policy
                        )
                    }
                }
                let stamp = SpeculativePreloads.PolicyStamp(
                    metaCSPs: activeMetaCSPs,
                    referrer: activeReferrer
                )
                if script.isAsync {
                    var atDiscovery = bridge.policy
                    if !metadata.isEmpty { atDiscovery.network = network.snapshot() }
                    let task: SpeculativePreloads.FetchTask?
                    switch script.kind {
                    case .classic:
                        if case .external(let path) = script.source {
                            if let target = URL(string: path),
                                let preloaded = speculative.takeScript(
                                    url: target,
                                    kind: script.kind,
                                    options: script.options,
                                    policy: stamp
                                )
                            {
                                task = preloaded
                            } else {
                                var fetchResources = resources
                                fetchResources.base = url
                                let immutableResources = fetchResources
                                let immutableScript = script
                                let immutablePolicy = atDiscovery
                                task = Task {
                                    do {
                                        try Task.checkCancellation()
                                        return .success(
                                            try await immutableResources.script(
                                                path,
                                                script: immutableScript,
                                                policy: immutablePolicy
                                            )
                                        )
                                    } catch {
                                        return .failure(error)
                                    }
                                }
                            }
                        } else {
                            task = nil
                        }
                    case .module(let credentials):
                        if case .external(let path) = script.source, let target = URL(string: path) {
                            if let preloaded = speculative.takeModule(
                                url: target,
                                credentials: credentials,
                                options: script.options,
                                policy: stamp
                            ) {
                                task = preloaded
                            } else {
                                var fetchResources = resources
                                fetchResources.base = url
                                let immutableResources = fetchResources
                                let immutablePolicy = atDiscovery
                                let referrer = ModuleMap.Referrer(
                                    base: url,
                                    credentials: credentials,
                                    policy: script.referrerPolicy ?? atDiscovery.referrerPolicy,
                                    options: script.options.descendant()
                                )
                                let request = ModuleMap.Request(
                                    url: target,
                                    referrer: referrer,
                                    integrity: script.options.integrity
                                )
                                task = Task {
                                    do {
                                        try Task.checkCancellation()
                                        return .success(
                                            try await immutableResources.module(
                                                request,
                                                policy: immutablePolicy
                                            )
                                        )
                                    } catch {
                                        return .failure(error)
                                    }
                                }
                            }
                        } else {
                            task = nil
                        }
                    case .importMap:
                        task = nil
                    }
                    if parserAsync == nil { parserAsync = ParserAsyncScripts() }
                    parserAsync?.append(
                        .init(node: node, script: script, policy: atDiscovery, stamp: stamp, task: task)
                    )
                } else if script.deferred {
                    var atDiscovery = bridge.policy
                    if !metadata.isEmpty { atDiscovery.network = network.snapshot() }
                    deferred.append((node, script, atDiscovery, stamp))
                } else {
                    let pending = try await executeParserScript(
                        script,
                        at: node,
                        using: bridge,
                        resources: &resources,
                        policyStamp: stamp
                    )
                    inserted.append(contentsOf: pending.reversed())
                }
            default: break
            }
        }
        let interactive = { [weak self, weak bridge] in
            guard let self else { return }
            guard stylesDelayDOMContentLoaded else { return }
            try becomeInteractive(using: network, bridge: bridge)
        }
        if pendingFrameScripts.isEmpty { try await runTask(using: bridge, session: session, interactive) }
        let inputs = authorSheets.current.inputs.filter {
            $0.source?.href != nil && parsedAuthorSheets[$0.identifier]?.content != $0.content
        }
        if !deferred.isEmpty || inputs.count > 1 {
            linkedSheetPreparation = LinkedSheetPreparation(
                inputs,
                viewportWidth: viewportWidth,
                preferences: mediaPreferences
            )
        }
        defer { linkedSheetPreparation = nil }
        // Parser scripts and the interactive readystatechange handler have
        // run. A deferred download can still hold DOMContentLoaded indefinitely.
        // Use the normal layout and timeline but install no paint observers.
        if let preview, case .interactive = completion, let viewport,
            viewport.size.width > 0, viewport.size.height > 0,
            location.pending == nil, navigation == nil,
            deferred.contains(where: { node, script, _, _ in
                guard case .external(let path) = script.source else { return false }
                return !path.isEmpty && node.nodeDocument === document
            }),
            let body = document.firstElementChild?.children.first(where: { $0.tag == "body" }),
            body.children.contains(where: { child in
                if child.isElement { return child.tag != "script" && child.tag != "style" }
                return child.tag == "#text" && child.data.contains { !$0.isWhitespace }
            })
        {
            try Task.checkCancellation()
            let layout = buildLayout(
                viewport: viewport.size,
                scale: viewport.scale,
                scrollbarStyle: viewport.scrollbarStyle
            )
            let list = layout.paint(scroll: viewport.scroll).displayList
            try Task.checkCancellation()
            await preview(list, viewport.scale)
        }
        if let bridge {
            resources.base = url
            var pendingClassic: [PendingDeferredScript] = []
            var preloadedDeferred: [Int: SpeculativePreloads.FetchTask] = [:]
            defer { for task in preloadedDeferred.values { task.cancel() } }
            for (index, (node, script, policy, stamp)) in deferred.enumerated()
            where node.nodeDocument === document {
                guard case .classic = script.kind, case .external(let path) = script.source else { continue }
                if let target = URL(string: path),
                    let task = speculative.takeScript(
                        url: target,
                        kind: script.kind,
                        options: script.options,
                        policy: stamp
                    )
                {
                    preloadedDeferred[index] = task
                } else {
                    pendingClassic.append(
                        PendingDeferredScript(index: index, path: path, script: script, policy: policy)
                    )
                }
            }
            let shouldPrefetch = pendingClassic.count > 1 || (!pendingClassic.isEmpty && deferred.count > 1)
            let prefetchResources = resources
            async let prefetchedClassic =
                shouldPrefetch
                ? Self.prefetchDeferredScripts(pendingClassic, using: prefetchResources)
                : [Int: Result<Response, Error>]()
            var prefetched: [Int: Result<Response, Error>]?
            for (index, (node, script, policy, stamp)) in deferred.enumerated()
            where node.nodeDocument === document {
                let reply: Result<Response, Error>?
                if let task = preloadedDeferred[index] {
                    try await parserAsync?.run(on: self, using: bridge, resources: &resources, until: task)
                    reply = await SpeculativePreloads.awaitValue(of: task)
                    try Task.checkCancellation()
                    guard node.nodeDocument === document else { continue }
                } else if shouldPrefetch, case .classic = script.kind, case .external = script.source {
                    if prefetched == nil { prefetched = try await prefetchedClassic }
                    reply = prefetched?[index]
                } else {
                    reply = nil
                }
                try await execute(
                    script,
                    at: node,
                    using: bridge,
                    policy: policy,
                    resources: &resources,
                    prefetched: reply,
                    policyStamp: stamp
                )
            }
            if shouldPrefetch && prefetched == nil { _ = try await prefetchedClassic }
        }
        let domReady = { [weak self] in
            guard let self else { return }
            guard stylesDelayDOMContentLoaded else { return }
            try dispatchDOMContentLoaded(using: network)
        }
        if pendingFrameScripts.isEmpty { try await runTask(using: bridge, session: session, domReady) }
        await progress(.domReady)
        runProceduralHiding()
        // Frame load events are observable by the embedding document and must
        // precede its final load event. Meta CSP above has already updated the
        // policy supplied to each child loader.
        framePolicy = bridge?.policy ?? policy
        windowDocument.fetchClient.update(url: url, base: linkBaseURL, policy: bridge?.policy ?? policy)
        let loadDeadline: ContinuousClock.Instant?
        switch completion {
        case .interactive: loadDeadline = nil
        case .windowLoad(let timeout): loadDeadline = timeout.map { ContinuousClock.now + $0 }
        case .windowLoadAfterInstallation(let timeout): loadDeadline = .now + timeout
        }
        startFrameNavigations(using: session)
        do {
            try await waitForLoad(.frames, using: session, until: loadDeadline)
        } catch {
            closeInlineFrames()
            throw error
        }
        resources.base = url
        try await loadAssets(using: resources, viewport: viewport, policy: bridge?.policy ?? policy)
        if let bridge {
            try await parserAsync?.run(on: self, using: bridge, resources: &resources)
            bridge.modules.clearPreparsed()
            updateImages(resources: resources, policy: bridge.policy)
        }
        let fireWindowLoad = { [weak self, weak bridge] in
            guard let self else { return }
            network.timing?.mark(.domComplete, at: frameClock())
            bridge?.readyState = .complete
            try document.dispatchEvent(DOMEvent(type: "readystatechange"))
            if inlineFrameContext.ancestorURLs.isEmpty { network.navigation?.markLoad() }
            network.timing?.mark(.loadEventStart, at: frameClock())
            try bridge?.windowTarget.dispatchEvent(DOMEvent(type: "load"), targetOverride: document)
            network.timing?.mark(.loadEventEnd, at: frameClock())
            try bridge?.showPage()
            windowDocument.didLoad(at: frameClock())
            bridge?.performance.queueNavigationEntry()
        }
        let complete = { [weak self, weak bridge] in
            guard let self else { return }
            if let bridge, !pendingFrameScripts.isEmpty {
                for node in pendingFrameScripts where node.nodeDocument === document {
                    _ = processWritten(node, using: bridge)
                }
                try interactive()
                try domReady()
            }
            if awaitingInstallation, bridge != nil {
                deferredWindowLoad = fireWindowLoad
            } else {
                try fireWindowLoad()
            }
        }
        if let bridge, !pendingFrameScripts.isEmpty || loader.delaysLoad || loader.images.hasEvents {
            bridge.pendingLoad = (
                framesReady: { [weak self] in self?.inlineFrames.values.contains(where: \.isLoading) == false
                },
                dispatch: complete
            )
        } else {
            try await runTask(using: bridge, session: session, complete)
        }
        if !awaitingInstallation { bridge?.schedulePageReveal() }
        startFrameNavigations(using: session)
        if let request = location.takeRequest() { navigation = request }
        if bridge?.location.rejected == true { record(.navigationPolicyRejected) }
        if bridge != nil || permitsScripting || loader.images.hasResponsiveImages {
            loader.resources = resources
        }
        if let bridge {
            updateImages(resources: resources, policy: bridge.policy)
            loader.startPending(policy: bridge.policy, now: bridge.timers.now)
        }
        if navigation == nil {
            switch completion {
            case .interactive: break
            case .windowLoadAfterInstallation where awaitingInstallation:
                installedLoadDeadline = loadDeadline
            case .windowLoad, .windowLoadAfterInstallation:
                try await waitForLoad(.window, using: session, until: loadDeadline)
            }
        }
        if inlineFrameContext.ancestorURLs.isEmpty {
            documentIcons = DocumentIcons(
                resources: resources,
                policy: bridge?.policy ?? policy,
                scale: viewport?.scale ?? 1
            )
        }
        prepared = true
    }

    private func becomeInteractive(using network: DocumentNetwork, bridge: ScriptBridge?) throws {
        network.timing?.mark(.domInteractive, at: frameClock())
        bridge?.readyState = .interactive
        location.indicateTarget()
        try document.dispatchEvent(DOMEvent(type: "readystatechange"))
    }

    private func dispatchDOMContentLoaded(using network: DocumentNetwork) throws {
        if inlineFrameContext.ancestorURLs.isEmpty { network.navigation?.markDOMContentLoaded() }
        network.timing?.mark(.domContentLoadedEventStart, at: frameClock())
        try document.dispatchEvent(DOMEvent(type: "DOMContentLoaded", bubbles: true))
        network.timing?.mark(.domContentLoadedEventEnd, at: frameClock())
    }

    private func recordElementTiming(
        _ response: Response,
        initiator: String,
        renderBlocking: Bool = false
    ) {
        guard permitsScripting,
            let timing = PerformanceTimeline.ResourceTiming(
                element: initiator,
                response: response,
                client: url,
                clock: scripts?.performance.clock ?? PerformanceClock(now: frameClock, origin: timeOrigin),
                renderBlocking: renderBlocking,
                opaqueClient: sandboxedOrigin
            )
        else { return }
        if let scripts {
            scripts.performance.recordResource(timing)
        } else {
            pendingResourceTimings.append(timing)
        }
    }

    private func activateStyleSheet(_ node: Node, externalSheet: DocumentStyleSheets.Sheet? = nil) {
        authorSheets.activate(node, externalSheet: externalSheet)
        clientGeometry?.invalidate(reason: "stylesheet")
    }

    /// Initial documents share the embedder's policy and clock. A scriptless
    /// child can defer creating a realm until another window uses it.
    func inheritFramePolicy(_ policy: ScriptPolicy, from parent: Page, element: Node) {
        framePolicy = policy
        if let network = policy.network { console = network.console }
        permitsScripting =
            parent.permitsScripting && FrameSandbox.parse(element["sandbox"]).allowsScripts
        frameClock = parent.frameClock
        let resolvedOrigin = frameClock()
        timeOrigin = resolvedOrigin
        timeline = DocumentTimeline(now: frameClock, origin: resolvedOrigin)
        animationFrameInterval = parent.animationFrameInterval
        windowDocument.fetchClient.update(url: url, base: linkBaseURL, policy: policy)
    }

    func installScripts(policy: ScriptPolicy, session: BrowserSession) throws -> ScriptBridge {
        let bridge = ScriptBridge(
            document: document,
            permitsDocumentScripts: permitsScripting,
            loader: loader,
            windowTarget: windowTarget,
            windowDocument: windowDocument,
            authorSheets: authorSheets,
            url: url,
            location: location,
            referrer: documentReferrer,
            policy: policy,
            mediaPreferences: mediaPreferences,
            now: frameClock,
            timeOrigin: timeOrigin,
            focus: interaction.focus,
            clipboard: clipboard,
            audio: audio,
            fullscreen: fullscreen,
            clientGeometry: clientGeometry,
            screen: screenMetrics,
            windowMetrics: windowMetrics,
            timeline: timeline,
            computedStyle: { [weak self] node, pseudo in
                self?.computedStyle(for: node, pseudoElement: pseudo) ?? [:]
            },
            workerScriptLoader: workerScriptLoader,
            navigatorOverrides: navigatorOverrides
        )
        bridge.setAnimationFrameInterval(animationFrameInterval)
        bridge.mediaCapture = mediaCapture
        bridge.permissions = permissions
        bridge.midi.devices = midiDevices
        bridge.gamepads.devices = gamepads
        bridge.dialogHandler = { [weak self] request in
            self?.automationOptions.dialogHandler?(request) ?? PageDialogResponse(accept: false)
        }
        bridge.selectedFiles = { [weak self] node in
            self?.selectedFiles[ObjectIdentifier(node)] ?? []
        }
        bridge.clearSelectedFiles = { [weak self] node in
            self?.selectedFiles.removeValue(forKey: ObjectIdentifier(node))
        }
        bridge.openSelectPicker = { [weak self] select in
            guard let self else { return }
            self.pendingSelectPicker = self.interaction.openPicker(select)
        }
        bridge.emulatedMediaType = { [weak self] in
            self?.automationOptions.emulatedMediaType
        }
        bridge.animations.syncAnimations = { [weak self] scope in
            self?.syncAnimations(for: scope)
        }
        bridge.registeredPropertiesDidChange = { [weak self] in
            self?.invalidateRegisteredProperties()
        }
        requestedHidden = visibility.hidden
        bridge.documentHidden = requestedHidden
        bridge.performance.recordVisibility(hidden: requestedHidden, at: 0)
        bridge.pointerCapture = interaction.pointerCapture
        bridge.frames = FrameAccess(page: self, session: session)
        installVideoControls(bridge)
        func area(_ store: LocalStorage) -> LocalStorage.Area? {
            sandboxedOrigin ? nil : store.area(for: url, ancestors: inlineFrameContext.ancestorURLs)
        }
        bridge.installStorage(local: area(session.localStorage), session: area(sessionStorage))
        try console.install(in: bridge.context)
        bridge.reportHandlerDiagnostic = { [weak self] in self?.record($0) }
        bridge.reportFailure = { [weak self] in self?.recordRuntimeFailure($0, details: $1, origin: $2) }
        bridge.onStop = { [weak self] in self?.stopDocumentLoading() }
        windowRealm = bridge
        for timing in pendingResourceTimings { bridge.performance.recordResource(timing) }
        pendingResourceTimings.removeAll()
        return bridge
    }

    /// A document without author scripts still has a realm for explicit console
    /// input. Reuse the prepared policy and resources without
    /// replaying the parser or dispatching load events a second time.
    func consoleBridge(for console: PageConsole) throws -> ScriptBridge? {
        guard self.console === console else { return nil }
        if let scripts { return scripts }
        guard let session = loader.resources?.session else { return nil }
        return try scriptRealm(using: session)
    }

    func scriptRealm(using session: BrowserSession) throws -> ScriptBridge? {
        guard permitsScripting else { return nil }
        return try ensureWindowRealm(using: session)
    }

    /// FrameAccess has already checked same-origin access and the active document.
    func ensureWindowRealm(using session: BrowserSession) throws -> ScriptBridge? {
        if let windowRealm { return windowRealm }
        guard let framePolicy else { return nil }
        let bridge = try installScripts(policy: framePolicy, session: session)
        bridge.readyState = .complete
        if imageUpdate != nil {
            imageUpdate = nil
            bridge.mediaEnvironmentDidChange(resizedFrom: nil)
        }
        return bridge
    }

    package struct FrameDownload: Sendable {
        package let transfer: Download
        /// The element that holds the frame.
        package let frame: ObjectIdentifier
        /// What a remote control client calls the frame.
        package var automationID: String?
    }

    package struct TaskUpdate: Sendable {
        package var needsLayout: Bool
        var needsPaint = false
        var animatedStylesChanged = false
        package var animationTickImpact: DocumentTimeline.StyleTickImpact = .none
        var retainedStyleMutation: ScriptBridge.RetainedStyleMutation?
        var presentedStyleLayout: (id: ObjectIdentifier, targets: Set<ObjectIdentifier>?)?
        var refreshedLayout: ObjectIdentifier?
        package let styleAttributesChanged: Bool
        package let userActions: UserActionState
        /// Fields whose text, selection or marked range changed.
        var editedTextControls: Set<ObjectIdentifier> = []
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
        package var hasWheelListeners = false
        package var hasNonPassiveWheelListeners = false
        /// A file that a link in a frame led to, for the host to track.
        package var download: FrameDownload?
        /// What the pointer asked for a context menu on, unless the page kept the menu closed.
        package var contextMenu: ContextMenuTarget?
        /// The PNG that `MediaCommand.captureFrame` answered with.
        package var mediaFrame: Data?
        /// The history step a side button asked the host for.
        package var historyDelta = 0
        /// The picture-in-picture element of this document or of a frame in it changed. The host
        /// sets this from `takePictureInPictureChange()`.
        package var pictureInPicture: PictureInPictureChange?

        /// Apply document changes to the retained layout and report whether the frame needs painting.
        package func applyLayout(to layout: inout LayoutEngine?) -> Bool {
            if needsLayout, !animatedStylesChanged,
                userActions.isEmpty, editedTextControls.isEmpty, refreshedLayout == nil, history == nil,
                let current = layout,
                retainedStyleMutation != nil || presentedStyleLayout?.id == ObjectIdentifier(current)
            {
                if let mutation = retainedStyleMutation?.isolatedClassMutation,
                    let isolated = current.updateForIsolatedClassMutation(
                        target: mutation.target,
                        changedNames: mutation.names,
                        usesQuirksMode: mutation.usesQuirksMode
                    )
                {
                    switch isolated {
                    case .unchanged, .paintOnly, .reflow: return true
                    case .repositionedOutOfFlow: break
                    case .rebuild:
                        layout = nil
                        return true
                    }
                }
                switch retainedStyleMutation?.updateGeometry(in: current)
                    ?? current.updateForGeometry(inlineStyleTargets: presentedStyleLayout?.targets)
                {
                case .unchanged, .paintOnly, .repositionedOutOfFlow, .reflow:
                    if current.requiresPaintRebuild { layout = nil }
                    return true
                case .rebuild:
                    layout = nil
                    return true
                }
            }
            if needsLayout || (refreshedLayout != nil && refreshedLayout != layout.map(ObjectIdentifier.init))
            {
                layout = nil
                return true
            }
            let repaint = needsPaint || history.map { $0.current?.url != sourceEntry?.url } == true
            guard let current = layout else {
                return styleAttributesChanged || animatedStylesChanged || repaint
                    || !editedTextControls.isEmpty
            }
            var dirty = repaint
            if styleAttributesChanged {
                switch current.updateAttributeStyles() {
                case .unchanged: break
                case .paint: dirty = true
                case .rebuild:
                    layout = nil
                    return true
                }
            }
            if animatedStylesChanged {
                switch current.refreshAnimatedStyles() {
                case .unchanged: break
                case .paint, .rebuild: dirty = true
                }
            }
            if !editedTextControls.isEmpty {
                current.reflowTextControls(editedTextControls)
                dirty = true
            }
            return current.updateUserActions(userActions) || dirty
        }
    }

    /// A child document can handle input even when its embedding page has no scripts.
    package var hasScripts: Bool {
        scripts != nil || inlineFrames.values.contains { $0.page.hasScripts }
    }

    package var hasWheelListeners: Bool {
        document.hasDocumentWheelListeners || windowTarget.hasWheelListeners
            || scripts?.eventListeners.observes("wheel") == true
            || scripts?.eventListeners.observes("mousewheel") == true
    }

    package var hasNonPassiveWheelListeners: Bool {
        document.hasDocumentNonPassiveWheelListeners || windowTarget.hasNonPassiveWheelListeners
    }

    /// Called after the old page has unloaded and the new document owns the tab.
    /// Resources still loading at commit keep their existing completion task.
    package func didInstall(
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async {
        guard awaitingInstallation else { return }
        awaitingInstallation = false
        guard let bridge = scripts else { return }
        if let load = deferredWindowLoad {
            deferredWindowLoad = nil
            // Preparation acquired the cookie view for this task. Run its
            // listeners before yielding the committed document to another task.
            let writes = performTask(using: bridge, cookies: bridge.latestCookies, load)
            if !writes.isEmpty { await session.applyScriptCookieWrites(writes, for: url) }
            guard scripts === bridge else { return }
            startPendingWork(using: bridge, session: session)
            startFrameNavigations(using: session)
            // The host consumes a navigation from load as a document task,
            // just as it does when a pending resource delays the event.
            if location.pending != nil { bridge.timers.queueTask(for: document) { _ in } }
        }
        bridge.schedulePageReveal()
    }

    /// A complete navigation waits on the installed document's own event loop.
    /// Keep the original deadline, including time spent loading child frames.
    package func waitForInstalledLoad(
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        guard let deadline = installedLoadDeadline else { return }
        installedLoadDeadline = nil
        do {
            try await waitForLoad(.window, using: session, until: deadline, isolation: isolation)
        } catch {
            scripts?.pendingLoad = nil
            stopDocumentLoading()
            throw error
        }
        if let request = navigation {
            navigation = nil
            location.pending = request
            scripts?.timers.queueTask(for: document) { _ in }
        }
    }

    /// After preparation the page may still need document tasks before window.load.
    package var isLoadPending: Bool { scripts?.pendingLoad != nil }

    /// Native document event sources may post a task after the JavaScript and
    /// resource queues are briefly idle. Test drivers retain the document
    /// executor while a peer connection or MIDI session remains registered.
    package var hasActiveNativeEventSource: Bool {
        scripts?.rtcConnections.hasActiveConnections == true || scripts?.midi.hasActiveSessions == true
    }

    /// Hands the document and its frames to another host. A window's initial document starts with its
    /// opener's providers, and moves to its own tab's once that tab shows it.
    package func updateProviders(
        mediaCapture: (any ScriptMediaCaptureProvider)?,
        permissions: (any ScriptPermissionProvider)?
    ) {
        self.mediaCapture = mediaCapture
        self.permissions = permissions
        scripts?.mediaCapture = mediaCapture
        scripts?.permissions = permissions
        for child in inlineFrames.values {
            child.page.updateProviders(mediaCapture: mediaCapture, permissions: permissions)
        }
    }

    /// Each active document gets its own task and microtask checkpoint. Keep
    /// the requested value with the task even if the tab switches back first.
    package func updateVisibility(hidden: Bool) {
        if let scripts, requestedHidden != hidden {
            requestedHidden = hidden
            scripts.timers.queueTask(for: document) { [weak scripts] _ in
                guard let scripts else { return }
                scripts.documentHidden = hidden
                scripts.performance.recordVisibility(hidden: hidden)
                try scripts.document.dispatchEvent(DOMEvent(type: "visibilitychange", bubbles: true))
            }
        } else {
            requestedHidden = hidden
        }
        for child in inlineFrames.values { child.page.updateVisibility(hidden: hidden) }
    }

    /// A move to another display can leave every document's viewport unchanged.
    public func updateScreen(_ screen: ScreenMetrics) {
        guard screenMetrics != screen else { return }
        let sizeChanged = screenMetrics.size != screen.size
        screenMetrics = screen
        scripts?.screen.update(to: screen)
        if sizeChanged { invalidateMediaPreferences() }
        for child in inlineFrames.values { child.page.updateScreen(screen) }
    }

    /// A visible native window can use its display's cadence. Passing nil
    /// restores the standard 60 Hz scheduling used by headless documents.
    package func setAnimationFrameInterval(_ interval: Duration?) {
        guard animationFrameInterval != interval else { return }
        animationFrameInterval = interval
        scripts?.setAnimationFrameInterval(interval)
        for child in inlineFrames.values { child.page.setAnimationFrameInterval(interval) }
    }

    /// CSSOM View window geometry is distinct from the screen. Moving a native
    /// window updates these values without causing Screen change events.
    public func updateWindowMetrics(_ metrics: WindowMetrics) {
        setWindowMetrics(metrics, fromHost: true)
    }

    package func setWindowMetrics(_ metrics: WindowMetrics, fromHost: Bool) {
        guard windowMetrics != metrics || hasHostWindowMetrics != fromHost || !hasWindowMetrics else {
            return
        }
        windowMetrics = metrics
        hasWindowMetrics = true
        hasHostWindowMetrics = fromHost
        scripts?.clientWindow.update(to: metrics)
        for child in inlineFrames.values { child.page.setWindowMetrics(metrics, fromHost: fromHost) }
    }

    /// Update geometry and media matches before reflow. Listener mutations
    /// are reported by the subsequent document task.
    package func viewportDidResize(
        to size: CGSize,
        scale: Double = 1,
        scrollbarStyle: ScrollbarStyle = .overlay,
        preferences: ClientHintPreferences? = nil
    ) -> Bool {
        let previous = clientGeometry?.viewport
        if embeddingFrame == nil, !hasHostWindowMetrics {
            setWindowMetrics(WindowMetrics(viewport: size), fromHost: false)
        }
        documentNetwork?.clientHints.setViewport(size, scale: scale)
        clientGeometry?.resize(to: size, scale: scale, scrollbarStyle: scrollbarStyle)
        let widthChanged = viewportWidth != size.width
        viewportWidth = size.width
        viewportHeight = size.height
        let resizedFrom = previous?.size == size ? nil : previous?.size
        if resizedFrom != nil { scrollAnchor = nil }
        let scaleChanged = mediaScale != scale
        mediaScale = scale
        if updatePreferences(preferences, resizedFrom: resizedFrom) { return true }
        if scaleChanged {
            invalidateMediaPreferences(resizedFrom: resizedFrom)
            return true
        }
        if widthChanged { updateMediaLinks() }
        if previous?.size != size || previous?.scale != scale {
            mediaEnvironmentDidChange(resizedFrom: resizedFrom)
        }
        return false
    }

    private func mediaEnvironmentDidChange(resizedFrom previous: CGSize?, preferencesChanged: Bool = false) {
        if let scripts {
            scripts.mediaEnvironmentDidChange(
                resizedFrom: previous,
                preferences: preferencesChanged ? mediaPreferences : nil,
                pendingFullscreen: fullscreenViewportTransition
            )
        } else if imageUpdate == nil, loader.images.hasResponsiveImages {
            imageUpdate = frameClock()
        }
    }

    /// A native fullscreen presentation resizes the root viewport and any
    /// laid-out descendant documents as one transition.
    var fullscreenViewportTransition: DocumentFullscreen? {
        var root = self
        while let frame = root.embeddingFrame, let parent = frame.parent {
            root = parent
        }
        return root.fullscreen.waitsForViewport ? root.fullscreen : nil
    }

    private func updateMediaLinks() {
        documentIcons?.resize(to: viewportWidth)
        if let policy = scripts?.policy ?? framePolicy { reconcileFontLinks(policy: policy) }
    }

    /// Preference conditions are bound when parsing. Invalidate those sheets
    /// before listeners measure the document or issue their next request.
    @discardableResult
    func updatePreferences(_ values: ClientHintPreferences?, resizedFrom previous: CGSize? = nil) -> Bool {
        guard let values, displayPreferences != values else { return false }
        displayPreferences = values
        documentNetwork?.clientHints.preferences = values
        invalidateMediaPreferences(resizedFrom: previous)
        for child in inlineFrames.values { child.updatePreferences(values) }
        return true
    }

    package func updateFullscreenDisplayMode(_ fullscreen: Bool) {
        guard fullscreenDisplayMode != fullscreen else { return }
        fullscreenDisplayMode = fullscreen
        invalidateMediaPreferences(retainingParsedAuthorSheets: true)
        for child in inlineFrames.values { child.page.updateFullscreenDisplayMode(fullscreen) }
    }

    private func synchronizeFullscreenDisplayMode() {
        var root = self
        while let parent = root.embeddingFrame?.parent { root = parent }
        guard root.fullscreenDisplayMode != root.isFullscreen else { return }
        root.updateFullscreenDisplayMode(root.isFullscreen)
    }

    private func invalidateRegisteredProperties() {
        composedSheet = nil
        shadowSheets.removeAll()
        resolvedStyleSheet = nil
        computedStyles.removeAll()
        hiddenStyleRoots.removeAll()
        preparedLayout = nil
        clientGeometry?.invalidate(reason: "registerProperty")
    }

    private func invalidateMediaPreferences(
        resizedFrom previous: CGSize? = nil,
        retainingParsedAuthorSheets: Bool = false
    ) {
        linkedSheetPreparation = nil
        if !retainingParsedAuthorSheets {
            parsedAuthorSheets.removeAll()
            parsedShadowSheets.removeAll()
        }
        shadowSheets.removeAll()
        composedSheet = nil
        resolvedStyleSheet = nil
        computedStyles.removeAll()
        hiddenStyleRoots.removeAll()
        preparedLayout = nil
        clientGeometry?.invalidate(reason: "preferences")
        updateMediaLinks()
        mediaEnvironmentDidChange(resizedFrom: previous, preferencesChanged: true)
    }

    package func takeFocusChange() -> FocusChange? {
        interaction.focus.takeChange()
    }

    private enum TaskSource {
        case document
        case animation
        case fonts
        case preload
        case modulePreload
        case cssImageScan
        case cssImages
        case frame(InlineFrameDocument)
        case descendant(InlineFrameDocument)
    }

    private var isDocumentHidden: Bool {
        scripts?.documentHidden ?? requestedHidden
    }

    private var nextAnimationDeadline: ContinuousClock.Instant? {
        var earliest: ContinuousClock.Instant?
        if !isDocumentHidden {
            if let time = timeline.nextPaintDeadline {
                earliest = min(earliest ?? time, time)
            }
            if let time = timeline.nextStyleTick {
                earliest = min(earliest ?? time, time)
            }
            if let time = scrollOffsets.nextOverlayDeadline {
                earliest = min(earliest ?? time, time)
            }
            if let time = clientGeometry?.nextSmoothScrollDeadline {
                earliest = min(earliest ?? time, time)
            }
        }
        if scripts?.observesAnimationLifecycleEvents == true,
            let time = timeline.nextLifecycleEventDeadline
        {
            earliest = min(earliest ?? time, time)
        }
        return earliest
    }

    /// Network replies and child timers compete with the document's timers.
    /// Evaluate the next event from each source without keeping a second queue.
    private var nextTask: (source: TaskSource, deadline: ContinuousClock.Instant)? {
        let documentDeadline =
            scripts?.nextTaskDeadline ?? imageUpdate ?? loader.nextDeadline(now: frameClock())
        var next = documentDeadline.map { (source: TaskSource.document, deadline: $0) }
        if let time = nextAnimationDeadline, next.map({ time < $0.deadline }) ?? true {
            next = (.animation, time)
        }
        if let time = documentFonts?.nextDeadline, next.map({ time < $0.deadline }) ?? true {
            next = (.fonts, time)
        }
        if let time = documentFonts?.preloads.nextDeadline, next.map({ time < $0.deadline }) ?? true {
            next = (.preload, time)
        }
        if let time = modulePreloads?.nextDeadline, next.map({ time < $0.deadline }) ?? true {
            next = (.modulePreload, time)
        }
        if let time = cssImageScanDeadline, next.map({ time < $0.deadline }) ?? true {
            next = (.cssImageScan, time)
        }
        if let time = loader.nextCSSImageDeadline, next.map({ time < $0.deadline }) ?? true {
            next = (.cssImages, time)
        }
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
        until limit: ContinuousClock.Instant?,
        isolation: isolated (any Actor)? = #isolation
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
                if let request = update?.navigation {
                    navigation = request
                    if target == .window { return }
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

    package var pendingTaskSummary: String {
        var items: [String] = []
        if documentFonts?.isLoading == true { items.append("fonts") }
        if modulePreloads?.isLoading == true { items.append("module links") }
        if loader.hasPending { items.append("loader") }
        if let scripts {
            if scripts.fetches.hasPending { items.append("fetches") }
            if let workers = scripts.workers, workers.hasPending {
                items.append("workers(events:\(workers.hasEvents),blocked:\(workers.hasBlockedWorker))")
            }
            if scripts.webAudio.hasPending { items.append("webAudio") }
        }
        let loadingFrames = inlineFrames.values.filter(\.isLoading).count
        if loadingFrames > 0 { items.append("frames(\(loadingFrames))") }
        for child in inlineFrames.values {
            let summary = child.page.pendingTaskSummary
            if summary != "none" { items.append("child[\(summary)]") }
        }
        return items.isEmpty ? "none" : items.joined(separator: ", ")
    }

    private func observePendingWork(_ wake: AsyncStream<Void>.Continuation, waitForPaint: Bool) -> Bool {
        documentFonts?.observe(wake)
        modulePreloads?.observe(wake)
        loader.observe(wake)
        var fetching =
            documentFonts?.isLoading == true || modulePreloads?.isLoading == true || loader.hasPending
        if let scripts {
            scripts.fetches.observe(wake)
            scripts.focus.textEditing.spelling.observe { wake.yield() }
            fetching = fetching || scripts.focus.textEditing.spelling.checking
            scripts.rtcConnections.observe { wake.yield() }
            for queue in scripts.mediaRequests { queue.observe { wake.yield() } }
            scripts.mediaPresentation.observe { wake.yield() }
            scripts.windowDocument.inbox.observe { wake.yield() }
            scripts.storageEvents.observe { wake.yield() }
            scripts.clipboardChanges.observe { wake.yield() }
            scripts.navigatorChanges.observe { wake.yield() }
            scripts.mediaSources.observe(wake)
            scripts.workers?.observe(wake)
            scripts.loadedCanvases?.observe { wake.yield() }
            let hasAudio = audio.observeTasks(wake)
            let hasVideo = scripts.video.observeTasks(wake)
            let hasTracks = scripts.textTracks.observeTasks(wake)
            fetching =
                fetching || scripts.fetches.hasPending || hasActiveNativeEventSource
                || scripts.workers?.hasPending == true || scripts.webAudio.hasPending || hasAudio || hasVideo
                || hasTracks
            if waitForPaint {
                scripts.scrollWake = wake
                scripts.intersectionObservers.wake = wake
                scripts.resizeObservers.wake = wake
                fetching =
                    fetching || scripts.intersectionObservers.hasTargets || scripts.resizeObservers.hasTargets
                    || scripts.eventListeners.observes("scroll") || scripts.eventListeners.observes("storage")
                    || scripts.eventListeners.observes("scrollend")
                    || windowDocument.window.hasPeers
            } else {
                syncHeadlessAnimations(scripts)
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

    /// What the host has not been told yet about the picture-in-picture element of this document
    /// or of a frame in it. The host that shows the picture asks after a task; other callers of
    /// tasks leave the answer for it.
    package func takePictureInPictureChange() -> PictureInPictureChange? {
        let current = scripts?.pictureInPictureSource()
        let reported = reportedPictureInPicture
        if current?.source.nodeID != reported?.node || current?.decoder != reported?.decoder {
            reportedPictureInPicture = current.map { ($0.source.nodeID, $0.decoder) }
            return current.map { .entered($0.source) } ?? .left(ObjectIdentifier(document))
        }
        for frame in inlineFrames.values {
            if let change = frame.page.takePictureInPictureChange() { return change }
        }
        return nil
    }

    /// An update for a host that has something to hear while no task was due.
    package func idleUpdate() -> TaskUpdate {
        TaskUpdate(
            needsLayout: false,
            styleAttributesChanged: false,
            userActions: [],
            focus: nil,
            canceled: false,
            handledKeyboardActivation: false,
            selectPicker: nil,
            clipboardText: nil,
            title: nil,
            navigation: nil,
            link: nil,
            hasWheelListeners: hasWheelListeners,
            hasNonPassiveWheelListeners: hasNonPassiveWheelListeners
        )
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
            case .animation:
                return try await runAnimationTask(session: session, isolation: isolation)
            case .preload, .modulePreload:
                let event: (node: Node, success: Bool)?
                if case .modulePreload = task.source {
                    event = modulePreloads?.take(using: scripts?.modules)
                } else {
                    event = documentFonts?.preloads.take()
                }
                guard let event else { return nil }
                if !event.success { record(.resourceLoadFailure) }
                return try await runDocumentTask(session: session, preload: event, isolation: isolation)
            case .fonts:
                guard let documentFonts else { return nil }
                if !documentFonts.finish() { record(.resourceLoadFailure) }
                preparedLayout = nil
                fontRevision &+= 1
                clientGeometry?.invalidate(reason: "fonts")
                return TaskUpdate(
                    needsLayout: true,
                    styleAttributesChanged: false,
                    userActions: [],
                    focus: nil,
                    canceled: false,
                    handledKeyboardActivation: false,
                    selectPicker: nil,
                    clipboardText: nil,
                    title: nil,
                    navigation: nil,
                    link: nil,
                    hasWheelListeners: hasWheelListeners,
                    hasNonPassiveWheelListeners: hasNonPassiveWheelListeners
                )
            case .cssImageScan:
                guard let resources = loader.resources, let scripts else {
                    cssImageScanDeadline = nil
                    return nil
                }
                updateCSSImages(resources: resources, policy: scripts.policy)
                loader.startPending(policy: scripts.policy, now: scripts.timers.now)
                return nil
            case .cssImages:
                return finishCSSImageTask()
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

    private func runAnimationTask(
        session: BrowserSession,
        isolation: isolated (any Actor)?
    ) async throws -> TaskUpdate? {
        let now = frameClock()
        var needsPaint = false
        var animatedStylesChanged = false
        var tickImpact: DocumentTimeline.StyleTickImpact = .none

        if !isDocumentHidden {
            if let paintDeadline = timeline.nextPaintDeadline, paintDeadline <= now {
                timeline.requestRepaint()
                needsPaint = true
            }
            if let styleTick = timeline.nextStyleTick, styleTick <= now {
                tickImpact = timeline.consumeStyleTick()
                switch tickImpact {
                case .none: break
                case .paint:
                    animatedStylesChanged = true
                    needsPaint = true
                case .layout:
                    animatedStylesChanged = true
                    needsPaint = true
                    clientGeometry?.invalidate(reason: "animation")
                }
            }
            if scrollOffsets.consumeOverlayDeadline(at: now) { needsPaint = true }
            if clientGeometry?.advanceSmoothScrolls(at: now) == true {
                needsPaint = true
            }
        }

        let polledEvents = timeline.pollLifecycleEvents()
        if let bridge = scripts {
            bridge.animations.pruneUntrackedTerminatedHandles()
        } else {
            _ = timeline.pollTerminatedHandles()
        }
        let lifecycleEvents = scripts?.observesAnimationLifecycleEvents == true ? polledEvents : []
        let hasScriptFinishDue = scripts?.animations.nextDeadline.map { $0 <= now } ?? false

        guard let bridge = scripts, !lifecycleEvents.isEmpty || hasScriptFinishDue else {
            return TaskUpdate(
                needsLayout: false,
                needsPaint: needsPaint,
                animatedStylesChanged: animatedStylesChanged,
                animationTickImpact: tickImpact,
                styleAttributesChanged: false,
                userActions: [],
                focus: nil,
                canceled: false,
                handledKeyboardActivation: false,
                selectPicker: nil,
                clipboardText: nil,
                title: nil,
                navigation: nil,
                link: nil,
                hasWheelListeners: hasWheelListeners,
                hasNonPassiveWheelListeners: hasNonPassiveWheelListeners
            )
        }

        let sourceEntry = history.current
        let revision = history.revision
        formControlsChanged = false
        let cookies = await session.cookieView(for: url)
        try Task.checkCancellation()
        guard scripts === bridge else { return nil }
        bridge.needsLayout = false
        bridge.needsPaint = false
        bridge.animatedStylesChanged = false
        bridge.scrollChanged = false
        bridge.styleAttributesChanged = false
        bridge.titleChanged = false
        let writes = performTask(using: bridge, cookies: cookies) {
            for event in lifecycleEvents {
                switch event {
                case .animation(let detail):
                    try bridge.events.dispatchAnimation(
                        detail.kind.rawValue,
                        on: detail.target,
                        animationName: detail.animationName,
                        elapsedTime: detail.elapsedTime,
                        pseudoElement: detail.pseudoElement
                    )
                case .transition(let detail):
                    try bridge.events.dispatchTransition(
                        detail.kind.rawValue,
                        on: detail.target,
                        propertyName: detail.propertyName,
                        elapsedTime: detail.elapsedTime,
                        pseudoElement: detail.pseudoElement
                    )
                }
            }
            if hasScriptFinishDue {
                try bridge.animations.deliverDue()
            }
        }
        let focus = interaction.focus.takeChange()
        if bridge.location.rejected { record(.navigationPolicyRejected) }
        try await commit(writes, using: bridge, session: session)
        guard scripts === bridge else { return nil }
        if bridge.needsLayout || bridge.scrollChanged || !plannedSubmissions.isEmpty {
            startFrameNavigations(using: session)
        }
        var changes = interaction.takePendingChanges()
        if focus != nil { changes.formUnion([.focus, .focusVisible, .focusWithin]) }
        let styleAttributesChanged = bridge.styleAttributesChanged
        bridge.styleAttributesChanged = false
        let scrolled = bridge.scrollChanged
        let measuredScroll = scrolled && clientGeometry?.hasPresentedLayout != true
        let canRetainStyles =
            !formControlsChanged && !measuredScroll && !scrolled
            && !animatedStylesChanged && !bridge.animatedStylesChanged && plannedSubmissions.isEmpty
        let retainedStyleMutation = canRetainStyles ? bridge.takeRetainedStyleMutation() : nil
        return TaskUpdate(
            needsLayout: bridge.needsLayout || formControlsChanged || measuredScroll,
            needsPaint: needsPaint || scrolled || bridge.needsPaint || location.pendingScroll != nil,
            animatedStylesChanged: animatedStylesChanged || bridge.animatedStylesChanged,
            animationTickImpact: tickImpact,
            retainedStyleMutation: retainedStyleMutation,
            presentedStyleLayout: canRetainStyles && retainedStyleMutation == nil && bridge.needsLayout
                ? presentedStyleUpdate() : nil,
            styleAttributesChanged: styleAttributesChanged,
            userActions: changes,
            editedTextControls: document.takeEditedTextControls(),
            focus: focus,
            canceled: false,
            handledKeyboardActivation: false,
            selectPicker: takePendingSelectPicker(),
            clipboardText: nil,
            title: bridge.titleChanged ? title : nil,
            navigation: location.takeRequest(),
            link: nil,
            sourceEntry: sourceEntry,
            history: revision == history.revision ? nil : history,
            hasWheelListeners: hasWheelListeners,
            hasNonPassiveWheelListeners: hasNonPassiveWheelListeners
        )
    }

    private func handleInput(_ input: DocumentInput) throws -> DocumentInteraction.Result {
        var result: DocumentInteraction.Result
        if let scroll = input.presentedScroll, let clientGeometry {
            result = try clientGeometry.withPresentedScroll(scroll) { try interaction.handle(input) }
        } else {
            result = try interaction.handle(input)
        }
        if case .key(let key, true) = input.action,
            key.key == "Escape", !key.isComposing, !key.isRepeat,
            !key.modifiers.metaKey, !key.modifiers.ctrlKey, !key.modifiers.altKey,
            !result.canceled, !result.handledKeyboardActivation,
            let bridge = scripts,
            try bridge.processCloseWatcherRequest()
        {
            result.handledKeyboardActivation = true
        }
        if let direction = input.tabTraversal, !result.canceled, !result.handledKeyboardActivation,
            let layout = clientGeometry?.interactionLayout()
        {
            let next = direction.nextTarget(
                after: interaction.focus.focused.map(ObjectIdentifier.init),
                in: layout.focusTargets,
                tree: layout.programmaticFocusTargets
            )
            let moved = try interaction.handle(.focus(next?.id))
            result.changes.formUnion(moved.changes)
            result.handledKeyboardActivation = true
        }
        if !result.clipboardEntries.isEmpty {
            let representations: [ClipboardRepresentation] = result.clipboardEntries.map { entry in
                switch entry {
                case .string(let type, let value):
                    ClipboardRepresentation(type: type, data: Data(value.utf8))
                case .file(let file):
                    ClipboardRepresentation(type: file.type, data: file.data)
                }
            }
            clipboard.write([ClipboardRecord(representations: representations)])
        }
        return result
    }

    private func runDocumentTask(
        session: BrowserSession,
        input: DocumentInput? = nil,
        arrival: InlineFrameDocument? = nil,
        preload: (node: Node, success: Bool)? = nil,
        prompt: (source: String, console: PageConsole)? = nil,
        isolation: isolated (any Actor)?
    ) async throws -> TaskUpdate? {
        if let prompt, try consoleBridge(for: prompt.console) == nil { return nil }
        let sourceEntry = history.current
        let revision = history.revision
        formControlsChanged = false
        var outcome = DocumentInteraction.Result()
        var focus: FocusChange?
        var refreshedLayout: ObjectIdentifier?
        var imagesNeedLayout = false
        var download: FrameDownload?
        let wasFullscreen = isFullscreen
        func runDirectTask() throws {
            if let input {
                if case .key(let key, true) = input.action, key.key == "Escape",
                    try fullscreen.exitForUserInput(in: self)
                {
                    outcome.canceled = true
                    outcome.handledKeyboardActivation = true
                    return
                }
                audio.activated = input.action.activatesMedia
                defer { audio.activated = false }
                outcome = try handleInput(input)
            } else if let arrival {
                preparedLayout = nil
                clientGeometry?.invalidate(reason: "frame-navigation")
                download = try arrival.finishNavigation(parent: self, session: session).map {
                    FrameDownload(transfer: $0, frame: ObjectIdentifier(arrival.element))
                }
            } else if let preload {
                try preload.node.dispatchEvent(DOMEvent(type: preload.success ? "load" : "error"))
            }
        }
        if let bridge = scripts {
            let cookies = await session.cookieView(for: url)
            try Task.checkCancellation()
            guard scripts === bridge else { return nil }
            bridge.needsLayout = false
            bridge.needsPaint = false
            bridge.animatedStylesChanged = false
            bridge.scrollChanged = false
            bridge.styleAttributesChanged = false
            bridge.titleChanged = false
            let writes = performTask(using: bridge, cookies: cookies) {
                if let prompt {
                    bridge.evaluatePrompt(prompt.source, in: prompt.console)
                } else if input != nil || arrival != nil || preload != nil {
                    try runDirectTask()
                } else {
                    try bridge.runNextTask(session: session) { node, delivery in
                        guard case .resource(let result) = delivery else {
                            try executeInsertedScript(node, delivery: delivery, using: bridge)
                            return
                        }
                        if node.tag == "img" {
                            refreshedLayout = finishImage(
                                node,
                                result: result,
                                needsLayout: &imagesNeedLayout
                            )
                        } else {
                            try executeInsertedScript(node, delivery: delivery, using: bridge)
                        }
                    } styleSheet: { node, result in
                        try self.finishStyleSheet(node, result: result, using: bridge)
                    }
                }
            }
            focus = interaction.focus.takeChange()
            if bridge.location.rejected { record(.navigationPolicyRejected) }
            try await commit(writes, using: bridge, session: session)
            guard scripts === bridge else { return nil }
        } else if input != nil || arrival != nil || preload != nil {
            try runDirectTask()
            if input != nil { focus = interaction.focus.takeChange() }
            if let resources = loader.resources, let framePolicy {
                if updateImages(resources: resources, policy: framePolicy) { imagesNeedLayout = true }
                loader.startPending(policy: framePolicy, now: frameClock)
            }
        } else if let resources = loader.resources, let framePolicy {
            if imageUpdate != nil {
                imageUpdate = nil
                imagesNeedLayout = updateImages(resources: resources, policy: framePolicy)
            } else {
                _ = try loader.deliver(before: nil, now: frameClock()) { node, delivery in
                    guard case .resource(let result) = delivery else { return }
                    refreshedLayout = finishImage(node, result: result, needsLayout: &imagesNeedLayout)
                }
            }
            loader.startPending(policy: framePolicy, now: frameClock)
        }
        let scrolled = scripts?.scrollChanged == true
        if scripts?.needsLayout == true || scrolled || !plannedSubmissions.isEmpty {
            startFrameNavigations(using: session)
        }
        let followed = outcome.link.map { follow($0, from: input, session: session) }
        outcome.changes.formUnion(interaction.takePendingChanges())
        if focus != nil { outcome.changes.formUnion([.focus, .focusVisible, .focusWithin]) }
        let styleAttributesChanged = scripts?.styleAttributesChanged == true
        scripts?.styleAttributesChanged = false
        // A write measured after a mutation may have updated only a provisional
        // layout. Reflow the retained tree from the shared offsets in that case.
        let measuredScroll = scrolled && clientGeometry?.hasPresentedLayout != true
        let canRetainStyles =
            wasFullscreen == isFullscreen && arrival == nil && !formControlsChanged
            && !imagesNeedLayout && !measuredScroll && !scrolled && scripts?.animatedStylesChanged != true
            && plannedSubmissions.isEmpty && followed?.scrolledFrame != true
        let retainedStyleMutation = canRetainStyles ? scripts?.takeRetainedStyleMutation() : nil
        if scripts?.observesAnimationLifecycleEvents != true {
            _ = timeline.pollLifecycleEvents()
        }
        return TaskUpdate(
            needsLayout: wasFullscreen != isFullscreen || arrival != nil || scripts?.needsLayout == true
                || formControlsChanged
                || imagesNeedLayout
                || measuredScroll
                || followed?.scrolledFrame == true,
            needsPaint: scrolled || scripts?.needsPaint == true || refreshedLayout != nil
                || location.pendingScroll != nil,
            animatedStylesChanged: scripts?.animatedStylesChanged == true,
            retainedStyleMutation: retainedStyleMutation,
            presentedStyleLayout: canRetainStyles && retainedStyleMutation == nil
                && scripts?.needsLayout == true
                ? presentedStyleUpdate() : nil,
            refreshedLayout: refreshedLayout,
            styleAttributesChanged: styleAttributesChanged,
            userActions: outcome.changes,
            editedTextControls: document.takeEditedTextControls(),
            focus: focus,
            canceled: outcome.canceled,
            handledKeyboardActivation: outcome.handledKeyboardActivation,
            selectPicker: outcome.selectPicker ?? takePendingSelectPicker(),
            clipboardText: outcome.clipboardText,
            title: scripts?.titleChanged == true ? title : nil,
            navigation: location.takeRequest(),
            link: followed?.link,
            sourceEntry: sourceEntry,
            history: revision == history.revision ? nil : history,
            hasWheelListeners: hasWheelListeners,
            hasNonPassiveWheelListeners: hasNonPassiveWheelListeners,
            download: download,
            contextMenu: outcome.contextMenu,
            mediaFrame: outcome.mediaFrame,
            historyDelta: outcome.historyDelta
        )
    }

    private func runChildTask(
        _ child: InlineFrameDocument,
        session: BrowserSession,
        input: DocumentInput?,
        isolation: isolated (any Actor)?
    ) async throws -> TaskUpdate? {
        let wasFullscreen = isFullscreen
        guard
            let update = try await child.page.runDueTask(
                session: session,
                input: input,
                isolation: isolation
            ),
            inlineFrames[ObjectIdentifier(child.element)] === child
        else { return nil }
        if let navigation = update.navigation {
            child.navigate(navigation, parent: self, session: session)
        }
        // Painting asks the frame for its current picture, so a change inside
        // the frame leaves this layout intact. Scripts with access to both
        // documents can also have changed this one.
        let childChanged = child.updateAfterTask(update)
        return TaskUpdate(
            needsLayout: wasFullscreen != isFullscreen || (childChanged && canBeChanged(from: child)),
            needsPaint: childChanged,
            styleAttributesChanged: false,
            userActions: [],
            focus: update.focus,
            canceled: update.canceled,
            handledKeyboardActivation: update.handledKeyboardActivation,
            selectPicker: update.selectPicker,
            clipboardText: update.clipboardText,
            title: nil,
            navigation: nil,
            link: update.link,
            hasWheelListeners: hasWheelListeners,
            hasNonPassiveWheelListeners: hasNonPassiveWheelListeners,
            download: update.download,
            contextMenu: update.contextMenu,
            mediaFrame: update.mediaFrame,
            historyDelta: update.historyDelta
        )
    }

    private func takePendingSelectPicker() -> SelectPicker? {
        defer { pendingSelectPicker = nil }
        return pendingSelectPicker
    }

    package func updateFragment(to destination: URL, replace: Bool = false) {
        guard destination.hasSameDocumentURL(as: url) else { return }
        location.updateFragment(destination, replace: replace)
    }

    package func traverse(to target: NavigationHistory.Entry) -> Bool {
        guard target.document == history.current?.document, history.contains(target) else { return false }
        let old = url
        location.history.commit(target.url, replacing: target, restoring: true)
        location.restoreScroll()
        location.indicateTarget()
        scripts?.history.didTraverse(from: old)
        return true
    }

    /// The host can navigate within the document between tasks. Restyle a layout that it retains.
    package func restyleTarget(in layout: LayoutEngine?) {
        _ = layout?.updateUserActions(interaction.takePendingChanges())
    }

    private func loadAssets(using resources: Resources, viewport: LayoutViewport?, policy: ScriptPolicy)
        async throws
    {
        var nodes: [Node] = []
        Node.forEachShadowIncluding([document]) { node in
            if node !== document { nodes.append(node) }
        }
        let sheet = styleSheet
        let cssImages = sheet.referencedImages(in: nodes)
        let requests = loader.images
        let elements = requests.begin(
            in: document,
            elements: nodes,
            geometry: clientGeometry,
            viewport: viewport,
            base: scripts?.documentBaseURL,
            resources: resources,
            policy: policy
        )
        let initiators = elements + cssImages.sorted().map { (ImageResource($0), "css") }
        let sources = Set(initiators.map(\.source))
        var preloadedImageTasks: [(ImageResource<String>, SpeculativePreloads.FetchTask)] = []
        var remainingSources: Set<ImageResource<String>> = []
        if let speculative = speculativePreloads {
            for source in sources {
                if let target = Resources.resolve(source.address, relativeTo: resources.base),
                    let task = speculative.takeImage(url: target, width: source.width)
                {
                    preloadedImageTasks.append((source, task))
                } else {
                    remainingSources.insert(source)
                }
            }
        } else {
            remainingSources = sources
        }
        async let imageFiles = resources.fetchImages(remainingSources, policy: policy)
        guard let fonts = documentFonts else { throw CancellationError() }
        let target = viewport ?? LayoutViewport(size: .zero)
        let selectors = document.selectorRevision
        let sheets = authorSheets.revision
        // A local object image can replace its entire fallback subtree. Font demand
        // accumulates during discovery, so build that tree only after image decoding.
        let initialFonts = sheet.fontFaces.isEmpty ? [] : fontSources(for: sheet)
        let needsDiscovery = initialFonts.contains { $0.needsDownload(in: target.size) }
        let deferTree = needsDiscovery && nodes.contains { $0.tag == "object" && $0.imageSource != nil }
        var tree =
            needsDiscovery && !deferTree
            ? makeLayoutTree(for: target, sheet: sheet, initialFonts: initialFonts) : nil
        fonts.policy = policy
        var asynchronousInitialFonts = Set<String>()
        var fontDisplayDeadline: ContinuousClock.Instant?
        if !deferTree {
            let initialFontPaths = tree?.requestedFonts() ?? []
            fonts.retainEarlyDemand(for: initialFontPaths)
            if let tree {
                try await prepareFonts(
                    in: tree,
                    fonts: fonts,
                    sheet: sheet,
                    paths: initialFontPaths,
                    asynchronous: &asynchronousInitialFonts,
                    displayDeadline: &fontDisplayDeadline
                )
            }
        }
        var (files, failedImages, blocked, rejections) = try await imageFiles
        if !preloadedImageTasks.isEmpty {
            for (source, task) in preloadedImageTasks {
                switch await SpeculativePreloads.awaitValue(of: task) {
                case .success(let response):
                    files[source] = response
                case .failure(let error as ContentBlocked):
                    _ = error
                    blocked.insert(source)
                case .failure(let error as HTTPStatusError):
                    failedImages[source] = error.response
                case .failure(let rejection as CSPResourceRejection):
                    rejections.append(rejection)
                case .failure:
                    break
                }
            }
        }
        guard documentFonts === fonts else { throw CancellationError() }
        for rejection in rejections { scripts?.reportResourceViolation(rejection) }
        cssImageRevision = CSSImageRevision(
            selectors: selectors,
            sheets: sheets,
            preferences: mediaPreferences
        )
        attemptedCSSImages.formUnion(cssImages)
        if files.count != sources.count { record(.resourceLoadFailure) }
        // Preserve crop detail for replaced elements even when a background
        // references the same resolved image first.
        let candidates = Set(elements.compactMap { files[$0.source]?.url })
        // References that share one request also share one timing entry,
        // attributed to the first element that asked for it.
        var reported: Set<ImageResource<URL>> = []
        for (source, initiator) in initiators {
            guard let file = files[source] ?? failedImages[source], let request = file.timingRequestURL,
                reported.insert(ImageResource(request, width: source.width)).inserted
            else { continue }
            recordElementTiming(file, initiator: initiator)
        }
        for source in sources.sorted() {
            try Task.checkCancellation()
            guard let file = files[source] else { continue }
            self[image: source] = decodedImage(file, width: source.width, crop: candidates.contains(file.url))
        }
        try Task.checkCancellation()
        refreshResponsiveImages(requests)
        requests.finishInitial(nodes, notify: scripts != nil)
        var collapsedBlocked = false
        requests.forEachSelection {
            if blocked.contains($0.source), collapse($0.node) { collapsedBlocked = true }
        }
        if !files.isEmpty {
            imageRevision &+= 1
            if !collapsedBlocked,
                clientGeometry?.refreshMeasurementImages(images, provider: imageProvider) == true
            {
                measurementSnapshot?.key.imageRevision = imageRevision
            } else {
                clientGeometry?.invalidate(reason: "images")
            }
        }
        if deferTree { tree = makeLayoutTree(for: target, sheet: sheet) }
        if let tree {
            let hasImages = !images.isEmpty || !responsiveImages.isEmpty
            if !deferTree && hasImages {
                tree.updateImages(images, provider: imageProvider)
            }
            if deferTree || hasImages {
                let paths = tree.requestedFonts()
                if deferTree { fonts.retainEarlyDemand(for: paths) }
                try await prepareFonts(
                    in: tree,
                    fonts: fonts,
                    sheet: sheet,
                    paths: paths,
                    asynchronous: &asynchronousInitialFonts,
                    displayDeadline: &fontDisplayDeadline
                )
            }
            // A local or cached external response can finish while the other
            // initial assets settle. Install only replies already available;
            // this preserves a complete first snapshot without waiting for a
            // delayed external font.
            if let deadline = fontDisplayDeadline, !asynchronousInitialFonts.isEmpty {
                try await waitForInitialFontReply(fonts, until: deadline)
                guard documentFonts === fonts else { throw CancellationError() }
                while let loaded = fonts.finishAvailable() {
                    if !loaded { record(.resourceLoadFailure) }
                    tree.updateFonts(fontSources(for: sheet))
                    fontRevision &+= 1
                    clientGeometry?.invalidate(reason: "fonts")
                    try await prepareFonts(
                        in: tree,
                        fonts: fonts,
                        sheet: sheet,
                        paths: tree.requestedFonts(),
                        asynchronous: &asynchronousInitialFonts,
                        displayDeadline: &fontDisplayDeadline
                    )
                }
            }
            preparedLayout = (tree, target, selectors, sheets)
        }
    }

    /// Fonts first needed during final asset preparation can continue after
    /// load when they come from an external sheet and no earlier layout or
    /// matching preload has demanded them. Every other demand stays on the
    /// synchronous path, including mixed sheets and fallback sources.
    private func prepareFonts(
        in tree: PreparedLayout,
        fonts: DocumentFonts,
        sheet: StyleSheet,
        paths: Set<String>,
        asynchronous: inout Set<String>,
        displayDeadline: inout ContinuousClock.Instant?
    ) async throws {
        let candidates = paths.subtracting(asynchronous)
        let deferred = Set(
            candidates.filter {
                fonts.referrers[$0] != nil && !fonts.hasOutstandingRequest(for: $0)
            }
        )
        if !deferred.isEmpty, displayDeadline == nil {
            displayDeadline = ContinuousClock.now.advanced(by: .milliseconds(17))
        }
        fonts.request(deferred)
        asynchronous.formUnion(deferred)
        try await loadRequestedFonts(
            in: tree,
            fonts: fonts,
            sheet: sheet,
            paths: candidates.subtracting(deferred),
            excluding: asynchronous
        )
    }

    /// Wait only until the first asynchronous font reply or one display frame,
    /// whichever comes first. A reply already in the inbox wins the race.
    private func waitForInitialFontReply(_ fonts: DocumentFonts, until deadline: ContinuousClock.Instant)
        async throws
    {
        guard fonts.nextDeadline == nil, ContinuousClock.now < deadline else { return }
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        fonts.observe(wake)
        defer {
            fonts.observe(nil)
            wake.finish()
        }
        guard fonts.nextDeadline == nil, ContinuousClock.now < deadline else { return }
        let alarm = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            wake.yield()
        }
        defer { alarm.cancel() }
        var iterator = signals.makeAsyncIterator()
        _ = await withTaskCancellationHandler(
            operation: { await iterator.next() },
            onCancel: { wake.finish() }
        )
        try Task.checkCancellation()
    }

    private func loadRequestedFonts(
        in tree: PreparedLayout,
        fonts: DocumentFonts,
        sheet: StyleSheet,
        paths initial: Set<String>? = nil,
        excluding: Set<String> = []
    ) async throws {
        var paths = initial ?? tree.requestedFonts()
        while !paths.isEmpty {
            let loaded = try await fonts.load(paths)
            guard documentFonts === fonts else { throw CancellationError() }
            if !loaded { record(.resourceLoadFailure) }
            tree.updateFonts(fontSources(for: sheet))
            fontRevision &+= 1
            clientGeometry?.invalidate(reason: "fonts")
            paths = tree.requestedFonts().subtracting(excluding)
        }
    }

    private func refreshResponsiveImages(_ requests: DocumentImages) {
        responsiveImages.removeAll(keepingCapacity: true)
        requests.forEachSelection { _ = applyImage($0) }
    }

    // CSS images and ordinary img requests use the unqualified URL.
    // Never publish a width-specific response as that shared fallback.
    private subscript(image source: ImageResource<String>) -> DecodedImage? {
        get { source.width == nil ? images[source.address] : imageVariants[source] }
        set {
            if source.width == nil {
                images[source.address] = newValue
            } else {
                imageVariants[source] = newValue
            }
        }
    }

    func decodedImage(_ file: Response, width: Int?, crop: Bool) -> DecodedImage? {
        let key = ImageResource(file.url, width: width)
        // Two requests for one final URL can have different redirect chains.
        // Never reuse opaque pixels in a readable response.
        let clean =
            file.isCORS
            || !file.crossedOrigin
                && (file.url.hasScheme(.data) || matchesCSPOrigin(file.url, url))
        if let existing = decodedImages[key], existing.originClean == clean { return existing }
        var image: DecodedImage
        if file.mimeType == "image/svg+xml"
            || (file.mimeType == nil && file.url.pathExtension.lowercased() == "svg")
        {
            guard let root = SVGImage.parse(file.data), let decoded = Self.vectorImage(root) else {
                return nil
            }
            image = decoded
        } else {
            guard let decoded = Self.decode(file.data, keepCropSource: crop) else { return nil }
            image = decoded
        }
        image.originClean = clean
        decodedImages[key] = image
        return image
    }

    private func applyImage(_ selection: DocumentImages.Selection) -> Bool {
        guard selection.state != .broken, let image = self[image: selection.source] else { return false }
        if let candidate = selection.candidate {
            let adjusted = candidate.adjusted(image)
            responsiveImages[ObjectIdentifier(selection.node)] = adjusted
            selection.image = adjusted
        } else {
            selection.image = image
        }
        return true
    }

    @discardableResult
    private func updateImages(resources: Resources, policy: ScriptPolicy) -> Bool {
        let changed = loader.images.update(
            in: document,
            bridge: scripts,
            loader: loader,
            geometry: clientGeometry,
            resources: resources,
            policy: policy
        ) { self[image: $0] != nil }
        updateCSSImages(resources: resources, policy: policy)
        if changed {
            refreshResponsiveImages(loader.images)
            imageRevision &+= 1
            preparedLayout = nil
            clientGeometry?.invalidate(reason: "images")
            scripts?.needsLayout = true
        }
        return changed
    }

    private func updateCSSImages(resources: Resources, policy: ScriptPolicy) {
        let current = CSSImageRevision(
            selectors: document.selectorRevision,
            sheets: authorSheets.revision,
            preferences: mediaPreferences
        )
        guard let previous = cssImageRevision, previous != current else {
            cssImageScanDeadline = nil
            return
        }
        // Matching image selectors walks the whole document. Share that pass
        // across already runnable tasks, flushing at idle or after one frame
        // even if the page keeps changing or a queued task is cancelled.
        let now = frameClock()
        if let due = scripts?.nextTaskDeadline, due <= now {
            let deadline = cssImageScanDeadline ?? now + ScriptAnimationFrames.interval
            if now < deadline {
                cssImageScanDeadline = deadline
                return
            }
        }
        cssImageScanDeadline = nil
        cssImageRevision = current
        var nodes: [Node] = []
        Node.forEachShadowIncluding([document]) { node in
            if node !== document { nodes.append(node) }
        }
        let referenced = styleSheet.referencedImages(in: nodes)
        guard !referenced.isEmpty else { return }
        for source in referenced.sorted() {
            guard attemptedCSSImages.insert(source).inserted else { continue }
            guard self[image: ImageResource(source)] == nil else { continue }
            guard let url = resolveCSSImageURL(source, fallbackBase: resources.base) else {
                record(.resourceLoadFailure)
                continue
            }
            let blob =
                url.hasScheme(.blob)
                ? policy.blobURLs.resolve(url.absoluteString) : nil
            loader.enqueueCSSImage(source, url: url) { resources in
                try await resources.image(url, policy: policy, blob: blob)
            }
        }
    }

    private func resolveCSSImageURL(_ source: String, fallbackBase: URL) -> URL? {
        if source.prefix(5).lowercased() == "data:" {
            return Resources.resolve(source, relativeTo: fallbackBase)
        }
        if let base = scripts?.documentBaseURL {
            return URLRecord.parse(source, base: base).flatMap { URL(string: $0.href) }
        }
        return Resources.resolve(source, relativeTo: linkBaseURL)
    }

    private func finishCSSImageTask() -> TaskUpdate? {
        guard let (sources, result) = loader.takeCSSImage() else { return nil }
        var needsLayout = false
        let refreshed = finishCSSImage(sources, result: result, needsLayout: &needsLayout)
        if let policy = scripts?.policy ?? framePolicy {
            loader.startPending(policy: policy, now: scripts?.timers.now ?? frameClock)
        }
        return TaskUpdate(
            needsLayout: needsLayout,
            needsPaint: refreshed != nil,
            refreshedLayout: refreshed,
            styleAttributesChanged: false,
            userActions: [],
            focus: nil,
            canceled: false,
            handledKeyboardActivation: false,
            selectPicker: takePendingSelectPicker(),
            clipboardText: nil,
            title: nil,
            navigation: nil,
            link: nil,
            hasWheelListeners: hasWheelListeners,
            hasNonPassiveWheelListeners: hasNonPassiveWheelListeners
        )
    }

    private func finishCSSImage(
        _ sources: [String],
        result: Result<Response, Error>,
        needsLayout: inout Bool
    ) -> ObjectIdentifier? {
        let file: Response?
        switch result {
        case .success(let response):
            file = response
            recordElementTiming(response, initiator: "css")
        case .failure(let error as HTTPStatusError):
            file = nil
            recordElementTiming(error.response, initiator: "css")
        case .failure(let rejection as CSPResourceRejection):
            scripts?.reportResourceViolation(rejection)
            file = nil
        case .failure:
            file = nil
        }
        guard let file, let image = decodedImage(file, width: nil, crop: false) else {
            record(.resourceLoadFailure)
            return nil
        }
        for source in sources {
            self[image: ImageResource(source)] = image
        }
        imageRevision &+= 1
        preparedLayout = nil
        let refreshed = clientGeometry?.refreshImages(images, provider: imageProvider)
        if refreshed == nil { needsLayout = true }
        return refreshed
    }

    /// Takes the space of an element away when a filter list blocked what it shows.
    func collapse(_ element: Node, _ isCollapsed: Bool = true) -> Bool {
        let reasons = element.hidingReasons
        if isCollapsed {
            element.hidingReasons.insert(.blockedContent)
        } else {
            element.hidingReasons.remove(.blockedContent)
        }
        guard element.hidingReasons != reasons else { return false }
        preparedLayout = nil
        clientGeometry?.invalidate(reason: "content-blocker")
        return true
    }

    /// Applies the rules that CSS cannot express. Call this outside scripts, and before a layout.
    private func runProceduralHiding() {
        guard proceduralHiding?.run(in: self) == true else { return }
        preparedLayout = nil
        clientGeometry?.invalidate(reason: "content-blocker")
    }

    /// Removes an element for a rule, with the same effects as a removal by a script.
    func removeFiltered(_ node: Node) -> Bool {
        if let scripts { return (try? scripts.removeNode(node)) != nil }
        return node.parent?.remove(node) == true
    }

    private func finishImage(_ node: Node, result: Result<Response, Error>, needsLayout: inout Bool)
        -> ObjectIdentifier?
    {
        var loaded = false
        switch result {
        case .success(let file):
            recordElementTiming(file, initiator: node.tag)
        case .failure(let error as HTTPStatusError):
            recordElementTiming(error.response, initiator: node.tag)
        case .failure(let rejection as CSPResourceRejection):
            scripts?.reportResourceViolation(rejection)
        case .failure:
            break
        }
        // A pending replacement can have a different width from the visible image.
        let width = loader.images.requestedWidth(for: node)
        lazy var image: DecodedImage? = {
            guard let file = try? result.get(), let image = self.decodedImage(file, width: width, crop: true)
            else {
                self.record(.resourceLoadFailure)
                return nil
            }
            return image
        }()
        loader.images.finish(node, notify: scripts != nil) { selection in
            guard let image else { return false }
            self[image: selection.source] = image
            loaded = true
            return applyImage(selection)
        }
        if case .failure(let error) = result, error is ContentBlocked, collapse(node) { needsLayout = true }
        guard loaded else { return nil }
        imageRevision &+= 1
        preparedLayout = nil
        let refreshed = clientGeometry?.refreshImages(images, provider: imageProvider)
        if refreshed == nil { needsLayout = true }
        return refreshed
    }

    private func finishStyleSheet(
        _ node: Node,
        result: Result<DocumentLoader.LoadedStyleSheet, Error>,
        using bridge: ScriptBridge
    ) throws {
        guard scripts === bridge else { return }
        switch result {
        case .success(.link(let loaded)):
            guard authorSheets.hasCurrentRequest(for: node) else { return }
            for rejection in loaded.rejections { bridge.reportResourceViolation(rejection.violation) }
            for transfer in loaded.transfers {
                recordElementTiming(transfer.response, initiator: transfer.isImport ? "css" : "link")
            }
            guard let external = loaded.sheet else {
                record(.resourceLoadFailure)
                try node.dispatchEvent(DOMEvent(type: "error"))
                return
            }
            if loaded.failed { record(.resourceLoadFailure) }
            activateStyleSheet(
                node,
                externalSheet: .init(
                    node: node,
                    external: external,
                    imports: loaded.imports,
                    graph: loaded.graph
                )
            )
            bridge.needsLayout = true
            try node.dispatchEvent(DOMEvent(type: "load"))
        case .success(.style(let source, let loaded)):
            guard authorSheets.hasCurrentStyleRequest(for: node, source: source) else { return }
            for rejection in loaded.rejections { bridge.reportResourceViolation(rejection.violation) }
            for transfer in loaded.transfers {
                recordElementTiming(transfer.response, initiator: "css")
            }
            if loaded.failed { record(.resourceLoadFailure) }
            if let imports = loaded.imports {
                authorSheets.setImports(imports, graph: loaded.graph, of: node, source: source)
                authorSheets.invalidate()
                if !authorSheets.hasRuleEdit(for: node) {
                    bridge.styleSheetObjects[ObjectIdentifier(node)] = nil
                }
                bridge.needsLayout = true
            }
        case .failure(let error):
            if node.tag == "link" {
                guard authorSheets.hasCurrentRequest(for: node) else { return }
                if let statusError = error as? HTTPStatusError {
                    recordElementTiming(statusError.response, initiator: "link")
                }
                record(.resourceLoadFailure)
                try node.dispatchEvent(DOMEvent(type: "error"))
            }
        }
    }

    private func executeInsertedScript(
        _ node: Node,
        delivery: DocumentLoader.Delivery,
        using bridge: ScriptBridge
    ) throws {
        guard let inserted = bridge.loader.takeInsertedScript(for: node),
            node.nodeDocument === document, scripts === bridge
        else { return }
        let options = inserted.script.options
        switch delivery {
        case .module(let result):
            try runModule(
                result,
                event: moduleEvent(after: result, isExternal: inserted.script.isExternal),
                at: node,
                using: bridge
            )
        case .resource(.failure(let error)):
            if let statusError = error as? HTTPStatusError {
                recordElementTiming(statusError.response, initiator: "script")
            }
            recordScriptLoadFailure(error)
            if let rejection = error as? ScriptRequestRejection {
                bridge.reportScriptViolation(
                    of: inserted.url ?? rejection.url,
                    at: rejection.url,
                    options: options,
                    under: inserted.policy
                )
            }
            try node.dispatchEvent(DOMEvent(type: "error"))
        case .resource(.success(let response)):
            bridge.runWithCheckpoint(at: node) {
                performScriptOperation {
                    try bridge.evaluate(
                        String(decoding: response.data, as: UTF8.self),
                        sourceName: response.url.absoluteString,
                        sourceStart: bridge.scriptStart(response),
                        options: options
                    )
                }
            }
            try node.dispatchEvent(DOMEvent(type: "load"))
        }
    }

    private func recordScriptLoadFailure(_ error: Error) {
        switch error {
        case BrowserSessionError.policyRejected, BrowserSessionError.corsRejected, is ScriptRequestRejection:
            record(.scriptPolicyRejected)
        default: record(.resourceLoadFailure)
        }
    }

    private func executeParserScript(
        _ script: DocumentScript,
        at node: Node,
        using bridge: ScriptBridge,
        resources: inout Resources,
        policyStamp: SpeculativePreloads.PolicyStamp? = nil
    ) async throws -> [Node] {
        var pending: [Node] = []
        var insertion: ParserInsertion?
        if case .classic = script.kind, node["src"] == nil || node["async"] == nil {
            insertion = ParserInsertion(after: node, in: document) { [weak self, weak bridge] element in
                guard let self, let bridge else { return }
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
            insertion: insertion,
            policyStamp: policyStamp
        )
        return pending
    }

    /// Inline classic scripts can reenter the active parser synchronously.
    /// Leave resource loads and module preparation to the async document loop.
    private func processWritten(_ node: Node, using bridge: ScriptBridge) -> Bool {
        switch node.tag {
        case "base":
            speculativePreloads?.cancelRemaining()
            return false
        case "style":
            activateStyleSheet(node)
            bridge.needsLayout = true
        case "meta":
            if node["http-equiv"]?.lowercased() == "content-security-policy"
                || node["name"]?.lowercased() == "referrer"
            {
                speculativePreloads?.cancelRemaining()
            }
            bridge.policy.applyParserPolicy(node)
        case "script":
            guard node["src"] == nil else { return false }
            if case .module = node.scriptKind { return false }
            guard let script = node.prepareScript(in: document, parser: true),
                case .inline(let source) = script.source
            else { return true }
            if case .importMap = script.kind {
                bridge.processImportMap(script)
                return true
            }
            guard bridge.policy.allowsInlineScript(source, options: script.options) else {
                record(.scriptPolicyRejected)
                bridge.reportInlineViolation(
                    of: "script-src-elem",
                    source: source,
                    options: script.options,
                    element: node
                )
                return true
            }
            bridge.runWithCheckpoint(at: node) {
                performScriptOperation {
                    try bridge.evaluate(
                        source,
                        sourceName: bridge.documentBaseURL?.href,
                        options: script.options
                    )
                }
            }
        default:
            return false
        }
        return true
    }

    /// Only fetch completion crosses tasks. Execution and DOM access stay on
    /// the document's preparation task, including while a deferred script waits.
    private final class ParserAsyncScripts {
        typealias Fetch = SpeculativePreloads.FetchTask
        struct Item {
            let node: Node
            let script: DocumentScript
            let policy: ScriptPolicy
            let stamp: SpeculativePreloads.PolicyStamp
            let task: Fetch?
        }
        private enum Ready: Sendable {
            case script(Int)
            case deferred
        }

        private let events = AsyncStream<Ready>.makeStream()
        private var pending: [Int: Item] = [:]
        private var awaitingImports: [Int] = []

        func append(_ item: Item) {
            let index = pending.count
            pending[index] = item
            if let task = item.task {
                Task { [continuation = events.continuation] in
                    _ = await task.value
                    continuation.yield(.script(index))
                }
            } else {
                events.continuation.yield(.script(index))
            }
        }

        func cancel() {
            events.continuation.finish()
            for item in pending.values { item.task?.cancel() }
        }

        func run(
            on page: Page,
            using bridge: ScriptBridge,
            resources: inout Resources,
            until deferred: Fetch? = nil
        ) async throws {
            guard !pending.isEmpty else { return }
            if let deferred {
                Task { [continuation = events.continuation] in
                    _ = await deferred.value
                    continuation.yield(.deferred)
                }
            } else {
                // The graph loader can now await imports without holding up
                // the deferred queue or DOMContentLoaded.
                for index in awaitingImports { events.continuation.yield(.script(index)) }
                awaitingImports.removeAll()
            }
            for await event in events.stream {
                try Task.checkCancellation()
                guard case .script(let index) = event else { return }
                guard let item = pending[index] else { continue }
                if item.node.nodeDocument === page.document {
                    let response = await item.task?.value
                    if deferred != nil,
                        bridge.modules.needsImports(
                            for: item.script,
                            response: response,
                            policy: item.policy,
                            base: page.url
                        )
                    {
                        awaitingImports.append(index)
                        continue
                    }
                    try await page.execute(
                        item.script,
                        at: item.node,
                        using: bridge,
                        policy: item.policy,
                        resources: &resources,
                        prefetched: response,
                        prefetchedModule: item.task,
                        policyStamp: item.stamp
                    )
                }
                pending.removeValue(forKey: index)
                if pending.isEmpty { return }
            }
            try Task.checkCancellation()
        }
    }

    private struct PendingDeferredScript: Sendable {
        let index: Int
        let path: String
        let script: DocumentScript
        let policy: ScriptPolicy
    }

    private static func prefetchDeferredScripts(
        _ pending: [PendingDeferredScript],
        using resources: Resources
    ) async throws -> [Int: Result<Response, Error>] {
        guard !pending.isEmpty else { return [:] }
        var replies: [Int: Result<Response, Error>] = [:]
        replies.reserveCapacity(pending.count)
        try await withThrowingTaskGroup(of: (Int, Result<Response, Error>).self) { group in
            var next = pending.makeIterator()
            var available = resources.session.requestConcurrency
            while true {
                try Task.checkCancellation()
                while available > 0, let item = next.next() {
                    group.addTask { [resources] in
                        do {
                            try Task.checkCancellation()
                            let response = try await resources.script(
                                item.path,
                                script: item.script,
                                policy: item.policy
                            )
                            return (item.index, .success(response))
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return (item.index, .failure(error))
                        }
                    }
                    available -= 1
                }
                guard let (index, reply) = try await group.next() else { break }
                try Task.checkCancellation()
                available += 1
                replies[index] = reply
            }
        }
        try Task.checkCancellation()
        return replies
    }

    /// A blocking script pauses the parser, but its owning task can still
    /// deliver posts to the frame. No other task touches the script realm.
    private func loadFrameScript(
        _ path: String,
        script: DocumentScript,
        policy: ScriptPolicy,
        resources: Resources,
        bridge: ScriptBridge
    ) async throws -> Response {
        let inbox = windowDocument.inbox
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        inbox.observe { wake.yield() }
        defer { inbox.observe(nil) }
        if inbox.nextDeadline != nil { wake.yield() }
        async let response = {
            defer { wake.finish() }
            return try await resources.script(path, script: script, policy: policy)
        }()
        for await _ in signals {
            try await runTask(using: bridge, session: resources.session) {
                try bridge.deliverMessage()
            }
            if inbox.nextDeadline != nil { wake.yield() }
        }
        try Task.checkCancellation()
        return try await response
    }

    private func execute(
        _ script: DocumentScript,
        at node: Node,
        using bridge: ScriptBridge,
        policy: ScriptPolicy,
        resources: inout Resources,
        insertion: ParserInsertion? = nil,
        prefetched: Result<Response, Error>? = nil,
        prefetchedModule: SpeculativePreloads.FetchTask? = nil,
        policyStamp: SpeculativePreloads.PolicyStamp? = nil
    ) async throws {
        resources.base = url
        if case .module(let credentials) = script.kind, let entry = script.moduleEntry {
            try await executeModule(
                entry,
                of: script,
                at: node,
                credentials: credentials,
                using: bridge,
                policy: policy,
                resources: &resources,
                prefetchedModule: prefetchedModule,
                policyStamp: policyStamp
            )
            return
        }
        guard case .classic = script.kind else { return }
        let source: String
        let sourceName: String
        let start: JSSourcePosition?
        switch script.source {
        case .external(let path):
            do {
                let response: Response
                if let prefetched {
                    response = try prefetched.get()
                } else if insertion != nil, !inlineFrameContext.ancestorURLs.isEmpty {
                    response = try await loadFrameScript(
                        path,
                        script: script,
                        policy: policy,
                        resources: resources,
                        bridge: bridge
                    )
                } else if let target = URL(string: path),
                    let preloaded = speculativePreloads?.takeScript(
                        url: target,
                        kind: script.kind,
                        options: script.options,
                        policy: policyStamp
                    )
                {
                    response = try await SpeculativePreloads.awaitValue(of: preloaded).get()
                } else {
                    response = try await resources.script(path, script: script, policy: policy)
                }
                source = String(decoding: response.data, as: UTF8.self)
                sourceName = response.url.absoluteString
                start = bridge.scriptStart(response)
            } catch {
                try Task.checkCancellation()
                if let statusError = error as? HTTPStatusError {
                    recordElementTiming(statusError.response, initiator: "script")
                }
                recordScriptLoadFailure(error)
                try await runTask(using: bridge, session: resources.session) {
                    try withInsertionPoint(insertion, of: bridge) {
                        if let rejection = error as? ScriptRequestRejection {
                            bridge.reportScriptViolation(
                                of: URL(string: path) ?? rejection.url,
                                at: rejection.url,
                                options: script.options,
                                under: policy
                            )
                        }
                        try node.dispatchEvent(DOMEvent(type: "error"))
                    }
                }
                return
            }
        case .inline(let text):
            guard policy.allowsInlineScript(text, options: script.options) else {
                record(.scriptPolicyRejected)
                bridge.reportInlineViolation(
                    of: "script-src-elem",
                    source: text,
                    options: script.options,
                    element: node
                )
                return
            }
            source = text
            sourceName = linkBaseURL.absoluteString
            start = script.sourceStart.map {
                JSSourcePosition(address: url.absoluteString, line: $0.line, column: $0.column)
            }
        }
        try await runTask(using: bridge, session: resources.session) {
            try withInsertionPoint(insertion, of: bridge) {
                bridge.runWithCheckpoint(at: node) {
                    performScriptOperation {
                        try bridge.evaluate(
                            source,
                            sourceName: sourceName,
                            sourceStart: start,
                            options: script.options
                        )
                    }
                }
                if script.isExternal { try node.dispatchEvent(DOMEvent(type: "load")) }
            }
        }
    }

    /// A blocking script and its load or error event share one insertion point.
    private func withInsertionPoint(
        _ insertion: ParserInsertion?,
        of bridge: ScriptBridge,
        _ operation: () throws -> Void
    ) rethrows {
        bridge.parserInsertion = insertion
        defer {
            insertion?.write("", final: true)
            bridge.parserInsertion = nil
        }
        try operation()
    }

    private func executeModule(
        _ prepared: Result<String, Error>,
        of script: DocumentScript,
        at node: Node,
        credentials: ScriptCredentials,
        using bridge: ScriptBridge,
        policy: ScriptPolicy,
        resources: inout Resources,
        prefetchedModule: SpeculativePreloads.FetchTask? = nil,
        policyStamp: SpeculativePreloads.PolicyStamp? = nil
    ) async throws {
        // Policy stops an inline module during preparation, which fires nothing.
        if case .inline(let text) = script.source, !policy.allowsInlineScript(text, options: script.options) {
            record(.scriptPolicyRejected)
            bridge.reportInlineViolation(
                of: "script-src-elem",
                source: text,
                options: script.options,
                element: node
            )
            return
        }
        var result = prepared
        do {
            let identity = try prepared.get()
            let speculative = speculativePreloads
            var entryTask = prefetchedModule
            try await bridge.modules.prepareDependencies(
                of: identity,
                for: script,
                credentials: credentials,
                policy: policy,
                resources: &resources,
                preloaded: { requestURL in
                    guard requestURL.absoluteString == identity else { return nil }
                    if let task = entryTask {
                        entryTask = nil
                        return task
                    }
                    return speculative?.takeModule(
                        url: requestURL,
                        credentials: credentials,
                        options: script.options,
                        policy: policyStamp
                    )
                }
            )
        } catch {
            prefetchedModule?.cancel()
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            result = .failure(error)
        }
        let event = moduleEvent(after: result, isExternal: script.isExternal)
        if case .failure = result, event == nil { return }
        try await runTask(using: bridge, session: resources.session) {
            try runModule(result, event: event, at: node, using: bridge)
        }
    }

    /// The event that a module script fires. A module that cannot be parsed or resolved still counts as loaded.
    private func moduleEvent(after result: Result<String, Error>, isExternal: Bool) -> String? {
        if case .failure(let error) = result {
            if !recordScriptSyntaxOrBudgetFailure(error) { recordScriptLoadFailure(error) }
            if !(error is JSSyntaxDiagnostic || error is JSError) { return "error" }
        }
        return isExternal ? "load" : nil
    }

    private func runModule(
        _ result: Result<String, Error>,
        event: String?,
        at node: Node,
        using bridge: ScriptBridge
    ) throws {
        if case .success(let entry) = result {
            bridge.runWithCheckpoint(at: nil) {
                performScriptOperation { try bridge.modules.evaluate(entry) }
            }
        }
        if let event { try node.dispatchEvent(DOMEvent(type: event)) }
    }

    func runTask(
        using bridge: ScriptBridge?,
        session: BrowserSession,
        _ operation: () throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard let bridge else { return try operation() }
        let cookies = await session.cookieView(for: url)
        try Task.checkCancellation()
        let writes = performTask(using: bridge, cookies: cookies, operation)
        try await commit(writes, using: bridge, session: session)
    }

    func commit(
        _ writes: [ScriptCookieWrite],
        using bridge: ScriptBridge,
        session: BrowserSession,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        if !writes.isEmpty { await session.applyScriptCookieWrites(writes, for: url) }
        try Task.checkCancellation()
        guard scripts === bridge else { return }
        startPendingWork(using: bridge, session: session)
    }

    private func startPendingWork(using bridge: ScriptBridge, session: BrowserSession) {
        if bridge.needsLayout {
            baseHref = authorSheets.current.baseHref
            reconcileFontLinks(policy: bridge.policy)
            modulePreloads?.reconcile(
                authorSheets.current.moduleLinks,
                base: linkBaseURL,
                policy: bridge.policy
            )
        }
        windowDocument.fetchClient.update(url: url, base: linkBaseURL, policy: bridge.policy)
        bridge.fetches.startPending(session: session, now: bridge.timers.now)
        if let resources = loader.resources { updateImages(resources: resources, policy: bridge.policy) }
        loader.startPending(policy: bridge.policy, now: bridge.timers.now)
        bridge.workers?.startPending(session: session)
        bridge.frames?.startPendingRequests()
        windowDocument.flushCommands()
    }

    /// Start image and resource loads triggered by a same-origin mutation from another realm.
    func updatePendingResources(using session: BrowserSession) {
        guard let bridge = scripts else { return }
        if loader.resources == nil {
            loader.resources = Resources(base: url, session: session, network: bridge.policy.network)
        }
        if let resources = loader.resources { updateImages(resources: resources, policy: bridge.policy) }
        loader.startPending(policy: bridge.policy, now: bridge.timers.now)
    }

    private func reconcileFontLinks(policy: ScriptPolicy) {
        documentFonts?.preloads.reconcile(
            authorSheets.current.fontLinks,
            base: linkBaseURL,
            width: viewportWidth,
            policy: policy
        )
    }

    private func withScriptCancellation<T>(using bridge: ScriptBridge, _ operation: () -> T) -> T {
        bridge.context.withInterruptionCheck({ Task.isCancelled }, operation: operation)
    }

    func performTask(
        using bridge: ScriptBridge,
        cookies: CookieView?,
        _ operation: () throws -> Void
    ) -> [ScriptCookieWrite] {
        bridge.cookies = cookies
        defer {
            bridge.cookies = nil
            bridge.writes.removeAll()
        }
        withScriptCancellation(using: bridge) {
            bridge.runWithCheckpoint(at: nil) { performScriptOperation(operation) }
        }
        if bridge.styleAttributesChanged && !bridge.needsLayout { interaction.focus.reconcile() }
        if bridge.needsLayout { interaction.reconcile() }
        return bridge.writes
    }

    private func performScriptOperation(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch {
            if !recordScriptSyntaxOrBudgetFailure(error) {
                recordRuntimeFailure(error, details: scripts?.context.takeExceptionDetails())
            }
        }
    }

    private func recordScriptSyntaxOrBudgetFailure(_ error: Error) -> Bool {
        if let diagnostic = error as? JSSyntaxDiagnostic {
            record(diagnostic.unsupported ? .unsupportedScript : .scriptSyntaxFailure, syntax: diagnostic)
            return true
        }
        if case JSError.syntax = error {
            record(.scriptSyntaxFailure)
            return true
        }
        if case JSError.budgetExceeded = error {
            record(.scriptResourceLimit, details: scripts?.context.takeExceptionDetails())
            return true
        }
        return false
    }

    private func recordRuntimeFailure(
        _ error: Error,
        details: JSExceptionDetails?,
        origin: ScriptBridge.FailureOrigin = .host
    ) {
        if case JSError.budgetExceeded = error {
            record(.scriptResourceLimit, details: details)
            return
        }
        record(.scriptRuntimeFailure)
        let failure: PageDiagnostic.RuntimeFailure
        if let rejection = error as? PageConsole.Rejection {
            failure = rejection.failure
            console.record(rejection)
        } else {
            if origin == .host { hasHostRuntimeFailure = true }
            failure = PageDiagnostic.RuntimeFailure(error)
            console.record(failure, details: details)
        }
        if !runtimeFailures.contains(failure) { runtimeFailures.append(failure) }
    }

    func record(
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

    /// An SVG image can contain other images only as `data:` URLs.
    static func vectorImage(_ root: Node) -> DecodedImage? {
        SVGImage.standalone(root) { source in
            guard let url = Resources.dataURL(source), let file = try? dataURLResponse(url) else {
                return nil
            }
            guard file.mimeType == "image/svg+xml" else { return decode(file.data, keepCropSource: false) }
            return SVGImage.parse(file.data).flatMap(vectorImage)
        }
    }

    private static func decode(_ data: Data, keepCropSource: Bool) -> DecodedImage? {
        if let decoded = PNGDecoder.decode(
            data,
            maximumSide: DecodedImage.maximumTextureDimension,
            keepCropSource: keepCropSource
        ) {
            return decoded
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = metadata[kCGImagePropertyPixelWidth] as? Int,
            let height = metadata[kCGImagePropertyPixelHeight] as? Int,
            DecodedImage.canRepresentRGBA(width: width, height: height)
        else { return nil }
        // Keep native samples for the renderer's destination-specific filter.
        // Only sources that cannot fit a texture need a mip at decode time.
        let orientation = (metadata[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapsAxes = (5...8).contains(orientation)
        let orientedSize =
            swapsAxes ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        let maximumSide = DecodedImage.maximumTextureDimension
        if orientation == 1 {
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
            return bitmap.map { DecodedImage(bitmap: $0, naturalSize: orientedSize) }
        }
        let orientedOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(width, height), maximumSide),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard
            let orientedBitmap = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                orientedOptions as CFDictionary
            )
        else { return nil }
        var decoded = DecodedImage(bitmap: orientedBitmap, naturalSize: orientedSize)
        let rawBitmap: CGImage?
        if max(width, height) > maximumSide {
            let rawOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumSide,
                kCGImageSourceCreateThumbnailWithTransform: false,
            ]
            rawBitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, rawOptions as CFDictionary)
        } else {
            rawBitmap = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        if let rawBitmap {
            decoded.unoriented = (
                bitmap: rawBitmap,
                naturalSize: CGSize(width: width, height: height),
                cropSource: nil
            )
        }
        return decoded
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

    /// External styles resolve relative references against the sheet's final response URL.
    /// Inline declarations keep their original spelling in the DOM.
    static func rebaseStyleSheet(_ css: String, at base: URL) -> String {
        var result = ""
        var cursor = css.startIndex
        for reference in cssImageResourceURLs(in: css) {
            // An import keeps the URL that CSSOM exposes. Its loader knows the base.
            guard !reference.isImport, let target = Resources.resolve(reference.value, relativeTo: base),
                target.absoluteString != reference.value
            else { continue }
            result += css[cursor..<reference.range.lowerBound]
            result +=
                reference.isQuotedBareString
                ? serializedCSSString(target.absoluteString)
                : "url(\"\(target.absoluteString)\")"
            cursor = reference.range.upperBound
        }
        if cursor == css.startIndex { return css }
        result += css[cursor...]
        return result
    }
}

/// Manages speculative subresource fetches discovered by `HTMLPreloadScanner`
/// ahead of blocking scripts and deduplicates them against normal document loads.
private final class SpeculativePreloads {
    typealias FetchTask = Task<Result<Response, Error>, Never>

    struct PolicyStamp: Hashable, Sendable {
        let metaCSPs: [String]
        let referrer: ReferrerPolicy
    }

    private enum ScriptKindKey: Hashable, Sendable {
        case classicNoCORS
        case classicCORS(ScriptCredentials)
        case classicSameOriginOnly

        init?(_ kind: ScriptKind) {
            switch kind {
            case .classic(.noCORS): self = .classicNoCORS
            case .classic(.cors(let credentials)): self = .classicCORS(credentials)
            case .classic(.sameOriginOnly): self = .classicSameOriginOnly
            case .module, .importMap: return nil
            }
        }
    }

    private struct ScriptKey: Hashable, Sendable {
        let url: URL
        let kind: ScriptKindKey
        let integrity: String
        let nonce: String?
        let policy: PolicyStamp
    }

    private struct ModuleKey: Hashable, Sendable {
        let url: URL
        let credentials: ScriptCredentials
        let integrity: String
        let nonce: String?
        let policy: PolicyStamp
    }

    private struct ImageKey: Hashable, Sendable {
        let url: URL
        let width: Int?
    }

    private struct PlannedFetch {
        enum Target {
            case script(ScriptKey, DocumentScript, ScriptPolicy)
            case module(ModuleKey, ModuleMap.Request, ScriptPolicy)
            case image(ImageKey, ScriptPolicy)
            case stylePreload(StyleSheetRequest, ScriptPolicy)
        }
        let target: Target
    }

    private var scripts: [ScriptKey: FetchTask] = [:]
    private var modules: [ModuleKey: FetchTask] = [:]
    private(set) var orderedModuleFetches: [(url: URL, task: FetchTask)] = []
    private var images: [ImageKey: FetchTask] = [:]
    private var stylePreloads: [URL: FetchTask] = [:]
    private var consumedScripts: Set<ScriptKey> = []
    private var consumedModules: Set<ModuleKey> = []
    private var consumedImages: Set<ImageKey> = []

    /// Awaits a speculative fetch task while propagating structured cancellation to it.
    static func awaitValue(of task: FetchTask) async -> Result<Response, Error> {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Deterministic FIFO slot gate so speculative fetches stay within
    /// `session.requestConcurrency` (`httpMaximumConnectionsPerHost`) without races.
    private final class SlotGate: Sendable {
        private enum Entry {
            case waiting(CheckedContinuation<Bool, Never>?)
            case granted
            case cancelled
        }

        private struct State {
            var entries: [Entry]
            var next: Int
        }

        private let state: Mutex<State>

        init(limit: Int, count: Int) {
            let initial = min(max(1, limit), count)
            var entries = Array(repeating: Entry.waiting(nil), count: count)
            for index in 0..<initial {
                entries[index] = .granted
            }
            state = Mutex(State(entries: entries, next: initial))
        }

        func waitForTurn(_ id: Int) async -> Bool {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: Bool? = state.withLock { s in
                        switch s.entries[id] {
                        case .granted:
                            return true
                        case .cancelled:
                            return false
                        case .waiting:
                            s.entries[id] = .waiting(continuation)
                            return nil
                        }
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            } onCancel: {
                let pending: CheckedContinuation<Bool, Never>? = state.withLock { s in
                    guard case .waiting(let continuation) = s.entries[id] else { return nil }
                    s.entries[id] = .cancelled
                    return continuation
                }
                pending?.resume(returning: false)
            }
        }

        func release() {
            let toResume: CheckedContinuation<Bool, Never>? = state.withLock { s in
                while s.next < s.entries.count {
                    let index = s.next
                    s.next += 1
                    switch s.entries[index] {
                    case .waiting(let continuation):
                        s.entries[index] = .granted
                        return continuation
                    case .cancelled, .granted:
                        continue
                    }
                }
                return nil
            }
            toResume?.resume(returning: true)
        }
    }

    func start(
        html: String,
        baseURL: URL,
        scriptingEnabled: Bool,
        permitsScripting: Bool,
        policy initialPolicy: ScriptPolicy,
        network: DocumentNetwork,
        imageNetwork: DocumentNetwork?,
        resources: Resources,
        viewport: LayoutViewport?,
        mediaPreferences: MediaPreferences,
        scheduledSheetURLs: Set<URL>
    ) {
        let entries = HTMLPreloadScanner.scan(html, scriptingEnabled: scriptingEnabled)
        guard !entries.isEmpty else { return }

        let imageResources = Resources(
            base: resources.base,
            session: resources.session,
            network: imageNetwork
        )
        var scanBase = baseURL
        var scanPolicy = initialPolicy
        scanPolicy.network = network
        var metaCSPs: [String] = []
        var highPriority: [PlannedFetch] = []
        var normalPriority: [PlannedFetch] = []
        var lowPriority: [PlannedFetch] = []
        var plannedScripts: Set<ScriptKey> = []
        var plannedModules: Set<ModuleKey> = []
        var plannedImages: Set<ImageKey> = []
        var plannedStyles: Set<URL> = scheduledSheetURLs

        let viewportWidth = Double(viewport?.size.width ?? 0)
        let viewportHeight = viewport.map { Double($0.size.height) }

        func mediaMatches(_ media: String?) -> Bool {
            guard let media, !media.isEmpty else { return true }
            return MediaQuery(media, preferences: mediaPreferences)
                .matches(viewportWidth: viewportWidth, viewportHeight: viewportHeight)
        }

        func credentials(from value: String?) -> ScriptCredentials? {
            value.map { $0.asciiLowercased == "use-credentials" ? .include : .sameOrigin }
        }

        func referrerPolicy(from value: String?) -> ReferrerPolicy? {
            ReferrerPolicy(rawValue: value?.asciiLowercased ?? "")
        }

        func currentStamp() -> PolicyStamp {
            PolicyStamp(metaCSPs: metaCSPs, referrer: scanPolicy.referrerPolicy)
        }

        func resolveWebURL(_ raw: String) -> URL? {
            guard let resolved = URLRecord.resolve(raw, relativeTo: scanBase), resolved.isWebAddress else {
                return nil
            }
            return resolved
        }

        func isSupportedImageMIME(_ type: String?) -> Bool {
            guard let type, !type.isEmpty else { return true }
            let essence = type.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines)
                .asciiLowercased
            return essence.hasPrefix("image/")
        }

        func selectResponsiveCandidate(
            src: String?,
            srcset: String?,
            sizes: String?,
            sources: [HTMLPreloadScanner.PictureSource]
        ) -> (url: URL, width: Int?)? {
            var imgAttrs = AttributeList()
            if let src { imgAttrs["src"] = src }
            if let srcset { imgAttrs["srcset"] = srcset }
            if let sizes { imgAttrs["sizes"] = sizes }
            let img = Node(tag: "img", namespace: .html, attributes: imgAttrs)
            if !sources.isEmpty {
                let picture = Node(tag: "picture", namespace: .html)
                for source in sources {
                    var attrs = AttributeList()
                    attrs["srcset"] = source.srcset
                    if let s = source.sizes { attrs["sizes"] = s }
                    if let t = source.type { attrs["type"] = t }
                    if let m = source.media { attrs["media"] = m }
                    picture.append(Node(tag: "source", namespace: .html, attributes: attrs))
                }
                picture.append(img)
            }
            if let responsive = ResponsiveImage(img),
                let candidate = responsive.select(
                    for: viewport,
                    preferences: mediaPreferences,
                    autoWidth: nil
                ),
                !candidate.url.isEmpty,
                let url = resolveWebURL(candidate.url)
            {
                let width = imageResources.negotiatedImageWidth(candidate.imageWidth, for: url)
                return (url, width)
            }
            guard let src, !src.isEmpty, let url = resolveWebURL(src) else { return nil }
            return (url, nil)
        }

        for entry in entries {
            switch entry {
            case .base(let href):
                if let resolved = URLRecord.resolve(href, relativeTo: baseURL),
                    resolved.scheme != "javascript", resolved.scheme != "data"
                {
                    scanBase = resolved
                }

            case .meta(let name, let httpEquiv, let content, let inHead):
                if name?.lowercased() == "referrer", let content,
                    let referrer = ReferrerPolicy(
                        rawValue: content.trimmingCharacters(in: .whitespaces).lowercased()
                    )
                {
                    scanPolicy.referrerPolicy = referrer
                }
                if inHead, httpEquiv?.lowercased() == "content-security-policy", let content {
                    scanPolicy.enforce(meta: content)
                    metaCSPs.append(content)
                }

            case .styleSheet:
                // Stylesheets are already discovered in parser order and loaded
                // concurrently by StyleSheetLoader immediately after this scan.
                break

            case .preload(let preload):
                guard mediaMatches(preload.media) else { continue }
                switch preload.destination {
                case "font":
                    // Font preloads are already started by DocumentFonts.preloads.discover.
                    continue

                case "style":
                    guard let href = preload.href, let url = resolveWebURL(href) else { continue }
                    if let type = preload.type, !type.isEmpty, type.asciiLowercased != "text/css" {
                        continue
                    }
                    let creds = credentials(from: preload.crossorigin)
                    let rules = scanPolicy.styleSheetPolicy(cors: creds != nil, nonce: preload.nonce)
                    guard rules.allows(url), plannedStyles.insert(url).inserted else { continue }
                    let request = StyleSheetRequest(
                        url: url,
                        credentials: creds,
                        integrity: preload.integrity,
                        nonce: preload.nonce,
                        referrer: resources.base,
                        referrerPolicy: referrerPolicy(from: preload.referrerPolicy)
                            ?? scanPolicy.referrerPolicy
                    )
                    normalPriority.append(PlannedFetch(target: .stylePreload(request, scanPolicy)))

                case "script":
                    guard permitsScripting, let href = preload.href, let url = resolveWebURL(href) else {
                        continue
                    }
                    if let type = preload.type, !type.isEmpty,
                        ScriptKind.Language(typeAttribute: type) != .classic
                    {
                        continue
                    }
                    let creds = credentials(from: preload.crossorigin)
                    let kind: ScriptKind =
                        if let creds {
                            .classic(.cors(creds))
                        } else if !preload.integrity.isEmpty {
                            .classic(.sameOriginOnly)
                        } else {
                            .classic(.noCORS)
                        }
                    guard let kindKey = ScriptKindKey(kind) else { continue }
                    let options = ScriptFetchOptions(
                        nonce: preload.nonce,
                        integrity: preload.integrity,
                        parserInserted: true
                    )
                    guard scanPolicy.externalScriptRequestPolicy(for: kind, options: options).allows(url)
                    else { continue }
                    let key = ScriptKey(
                        url: url,
                        kind: kindKey,
                        integrity: preload.integrity,
                        nonce: preload.nonce,
                        policy: currentStamp()
                    )
                    guard plannedScripts.insert(key).inserted else { continue }
                    let docScript = DocumentScript(
                        url: url,
                        kind: kind,
                        options: options,
                        referrerPolicy: referrerPolicy(from: preload.referrerPolicy)
                    )
                    normalPriority.append(PlannedFetch(target: .script(key, docScript, scanPolicy)))

                case "image":
                    guard isSupportedImageMIME(preload.type) else { continue }
                    guard
                        let selected = selectResponsiveCandidate(
                            src: preload.href,
                            srcset: preload.imageSrcSet,
                            sizes: preload.imageSizes,
                            sources: []
                        )
                    else { continue }
                    guard scanPolicy.iconRequestPolicy.allows(selected.url) else { continue }
                    let key = ImageKey(url: selected.url, width: selected.width)
                    guard plannedImages.insert(key).inserted else { continue }
                    var imagePolicy = scanPolicy
                    if let imageNetwork { imagePolicy.network = imageNetwork }
                    normalPriority.append(PlannedFetch(target: .image(key, imagePolicy)))

                default:
                    continue
                }

            case .classicScript(let script):
                guard permitsScripting, let url = resolveWebURL(script.src) else { continue }
                let creds = credentials(from: script.crossorigin)
                let kind: ScriptKind =
                    if let creds {
                        .classic(.cors(creds))
                    } else if !script.integrity.isEmpty {
                        .classic(.sameOriginOnly)
                    } else {
                        .classic(.noCORS)
                    }
                guard let kindKey = ScriptKindKey(kind) else { continue }
                let options = ScriptFetchOptions(
                    nonce: script.nonce,
                    integrity: script.integrity,
                    parserInserted: true
                )
                guard scanPolicy.externalScriptRequestPolicy(for: kind, options: options).allows(url) else {
                    continue
                }
                let key = ScriptKey(
                    url: url,
                    kind: kindKey,
                    integrity: script.integrity,
                    nonce: script.nonce,
                    policy: currentStamp()
                )
                guard plannedScripts.insert(key).inserted else { continue }
                let docScript = DocumentScript(
                    url: url,
                    kind: kind,
                    options: options,
                    referrerPolicy: referrerPolicy(from: script.referrerPolicy)
                )
                let planned = PlannedFetch(target: .script(key, docScript, scanPolicy))
                if !script.isAsync && !script.isDeferred {
                    highPriority.append(planned)
                } else {
                    normalPriority.append(planned)
                }

            case .moduleScript(let script):
                guard permitsScripting, let url = resolveWebURL(script.src) else { continue }
                let creds = credentials(from: script.crossorigin) ?? .sameOrigin
                let kind = ScriptKind.module(creds)
                let options = ScriptFetchOptions(
                    nonce: script.nonce,
                    integrity: script.integrity,
                    parserInserted: true
                )
                guard scanPolicy.externalScriptRequestPolicy(for: kind, options: options).allows(url) else {
                    continue
                }
                let key = ModuleKey(
                    url: url,
                    credentials: creds,
                    integrity: script.integrity,
                    nonce: script.nonce,
                    policy: currentStamp()
                )
                guard plannedModules.insert(key).inserted else { continue }
                let referrer = ModuleMap.Referrer(
                    base: resources.base,
                    credentials: creds,
                    policy: referrerPolicy(from: script.referrerPolicy) ?? scanPolicy.referrerPolicy,
                    options: options.descendant()
                )
                let request = ModuleMap.Request(
                    url: url,
                    referrer: referrer,
                    integrity: script.integrity
                )
                normalPriority.append(PlannedFetch(target: .module(key, request, scanPolicy)))

            case .image(let image):
                guard !image.isLazy else { continue }
                guard
                    let selected = selectResponsiveCandidate(
                        src: image.src,
                        srcset: image.srcset,
                        sizes: image.sizes,
                        sources: image.sources
                    )
                else { continue }
                guard scanPolicy.iconRequestPolicy.allows(selected.url) else { continue }
                let key = ImageKey(url: selected.url, width: selected.width)
                guard plannedImages.insert(key).inserted else { continue }
                lowPriority.append(PlannedFetch(target: .image(key, scanPolicy)))
            }
        }

        // Launch blocking classic scripts first so lower-priority images never
        // crowd out the parser-blocking request under tight connection limits,
        // and bound active fetches to `session.requestConcurrency`.
        let planned = highPriority + normalPriority + lowPriority
        let gate = SlotGate(limit: resources.session.requestConcurrency, count: planned.count)
        for (id, item) in planned.enumerated() {
            let task: FetchTask
            switch item.target {
            case .script(let key, let docScript, let taskPolicy):
                task = Task { [resources] in
                    guard await gate.waitForTurn(id) else {
                        return .failure(CancellationError())
                    }
                    defer { gate.release() }
                    do {
                        try Task.checkCancellation()
                        return .success(
                            try await resources.script(
                                key.url.absoluteString,
                                script: docScript,
                                policy: taskPolicy
                            )
                        )
                    } catch {
                        return .failure(error)
                    }
                }
                scripts[key] = task
            case .module(let key, let request, let taskPolicy):
                task = Task { [resources] in
                    guard await gate.waitForTurn(id) else {
                        return .failure(CancellationError())
                    }
                    defer { gate.release() }
                    do {
                        try Task.checkCancellation()
                        return .success(try await resources.module(request, policy: taskPolicy))
                    } catch {
                        return .failure(error)
                    }
                }
                modules[key] = task
                orderedModuleFetches.append((key.url, task))
            case .image(let key, var taskPolicy):
                if let imageNetwork {
                    taskPolicy.network = imageNetwork
                }
                task = Task { [imageResources] in
                    guard await gate.waitForTurn(id) else {
                        return .failure(CancellationError())
                    }
                    defer { gate.release() }
                    do {
                        try Task.checkCancellation()
                        return .success(
                            try await imageResources.image(
                                key.url,
                                policy: taskPolicy,
                                imageWidth: key.width
                            )
                        )
                    } catch {
                        return .failure(error)
                    }
                }
                images[key] = task
            case .stylePreload(let request, let taskPolicy):
                task = Task { [resources] in
                    guard await gate.waitForTurn(id) else {
                        return .failure(CancellationError())
                    }
                    defer { gate.release() }
                    do {
                        try Task.checkCancellation()
                        return .success(try await resources.styleSheet(request, policy: taskPolicy))
                    } catch {
                        return .failure(error)
                    }
                }
                stylePreloads[request.url] = task
            }
        }
    }

    func takeScript(
        url: URL,
        kind: ScriptKind,
        options: ScriptFetchOptions,
        policy: PolicyStamp?
    ) -> FetchTask? {
        guard let policy, let kindKey = ScriptKindKey(kind) else { return nil }
        let key = ScriptKey(
            url: url,
            kind: kindKey,
            integrity: options.integrity,
            nonce: options.nonce,
            policy: policy
        )
        guard consumedScripts.insert(key).inserted else { return nil }
        return scripts.removeValue(forKey: key)
    }

    func takeModule(
        url: URL,
        credentials: ScriptCredentials,
        options: ScriptFetchOptions,
        policy: PolicyStamp?
    ) -> FetchTask? {
        guard let policy else { return nil }
        let key = ModuleKey(
            url: url,
            credentials: credentials,
            integrity: options.integrity,
            nonce: options.nonce,
            policy: policy
        )
        guard consumedModules.insert(key).inserted else { return nil }
        return modules.removeValue(forKey: key)
    }

    func takeImage(url: URL, width: Int?) -> FetchTask? {
        let key = ImageKey(url: url, width: width)
        guard consumedImages.insert(key).inserted else { return nil }
        return images.removeValue(forKey: key)
    }

    func cancelRemaining() {
        for task in scripts.values { task.cancel() }
        for task in modules.values { task.cancel() }
        for task in images.values { task.cancel() }
        for task in stylePreloads.values { task.cancel() }
        scripts.removeAll()
        modules.removeAll()
        orderedModuleFetches.removeAll()
        images.removeAll()
        stylePreloads.removeAll()
    }
}
