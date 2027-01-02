import CSS
import DOM
import Foundation
import HTML
import JavaScript
import Layout
import Networking
import WebAssemblyBindings

/// Non-owning indirect handle to `ScriptBridge`, cleared in `ScriptBridge.deinit`.
/// Uses `Unmanaged._withUnsafeGuaranteedRef` so hot DOM methods and getters borrow
/// `ScriptBridge` with zero retain/release side-table traffic while staying nil-safe
/// if a callback ever outlives its bridge.
final class ScriptBridgeRef {
    private var raw: Unmanaged<ScriptBridge>?

    func set(_ bridge: ScriptBridge) {
        raw = .passUnretained(bridge)
    }

    func clear() {
        raw = nil
    }

    @inline(__always)
    func withBridge<T>(_ body: (ScriptBridge) throws -> T) rethrows -> T? {
        guard let raw else { return nil }
        return try raw._withUnsafeGuaranteedRef(body)
    }
}

/// Installs the browser host objects in a fresh realm per document.
final class ScriptBridge {
    struct SelectorMutation {
        enum Kind {
            case classes(Set<String>)
            case attributes(Set<String>)
        }

        let target: Node
        let kind: Kind

        static func classes(target: Node, names: Set<String>) -> Self {
            .init(target: target, kind: .classes(names))
        }

        static func attributes(target: Node, names: Set<String>) -> Self {
            .init(target: target, kind: .attributes(names))
        }
    }

    struct RetainedStyleMutation: Sendable {
        struct TargetMutation: Sendable {
            var classNames: Set<String> = []
            var attributeNames: Set<String> = []
            var hasClassMutation = false
        }

        let inlineStyleTargets: Set<ObjectIdentifier>
        let selectorMutations: [ObjectIdentifier: TargetMutation]
        let usesQuirksMode: Bool

        /// Combine independent style writes until the browser needs the next
        /// layout. The layout engine classifies the complete batch before it
        /// reuses any retained subtree.
        init?(
            after previous: Self?,
            inline: Node?,
            selectorMutation: SelectorMutation?
        ) {
            guard inline != nil || selectorMutation != nil else { return nil }
            var inlineTargets = previous?.inlineStyleTargets ?? []
            var mutations = previous?.selectorMutations ?? [:]
            if let inline { inlineTargets.insert(ObjectIdentifier(inline)) }
            if let selectorMutation {
                let target = ObjectIdentifier(selectorMutation.target)
                var mutation = mutations[target] ?? TargetMutation()
                switch selectorMutation.kind {
                case .classes(let names):
                    mutation.classNames.formUnion(names)
                    mutation.hasClassMutation = true
                case .attributes(let names): mutation.attributeNames.formUnion(names)
                }
                mutations[target] = mutation
            }
            inlineStyleTargets = inlineTargets
            selectorMutations = mutations
            usesQuirksMode =
                previous?.usesQuirksMode == true
                || inline?.nodeDocument?.quirksMode == true
                || selectorMutation?.target.nodeDocument?.quirksMode == true
        }

        func updateGeometry(in layout: LayoutEngine) -> LayoutEngine.GeometryStyleUpdate {
            if selectorMutations.isEmpty {
                if inlineStyleTargets.count == 1, let target = inlineStyleTargets.first {
                    return layout.updateForGeometry(inlineStyleTarget: target)
                }
                return layout.updateForGeometry(inlineStyleTargets: inlineStyleTargets)
            }
            if !selectorMutations.values.contains(where: \.hasClassMutation) {
                if selectorMutations.count == 1,
                    let target = selectorMutations.keys.first,
                    inlineStyleTargets.isEmpty || inlineStyleTargets == [target]
                {
                    return layout.updateForGeometry()
                }
                if inlineStyleTargets.isEmpty { return layout.updateForGeometry() }
            }
            if let mutation = isolatedClassMutation {
                return layout.updateForGeometry(
                    classMutation: (mutation.target, mutation.names, mutation.usesQuirksMode)
                )
            }
            return reflowStyleSubtrees(in: layout)
        }

        func reflowStyleSubtrees(
            in layout: LayoutEngine,
            addingTextParent textParent: ObjectIdentifier? = nil
        ) -> LayoutEngine.GeometryStyleUpdate {
            layout.reflowStyleSubtrees(
                inlineStyleTargets: textParent.map { inlineStyleTargets.union([$0]) } ?? inlineStyleTargets,
                selectorTargets: Set(selectorMutations.keys),
                hasClassMutation: selectorMutations.values.contains(where: \.hasClassMutation),
                classNames: selectorMutations.values.reduce(into: Set<String>()) {
                    $0.formUnion($1.classNames)
                },
                attributeNames: selectorMutations.values.reduce(into: Set<String>()) {
                    $0.formUnion($1.attributeNames)
                },
                hasTextChange: textParent != nil
            )
        }

        var isolatedClassMutation: (target: ObjectIdentifier, names: Set<String>, usesQuirksMode: Bool)? {
            guard inlineStyleTargets.isEmpty, selectorMutations.count == 1,
                let (target, mutation) = selectorMutations.first,
                mutation.hasClassMutation, mutation.attributeNames.isEmpty
            else { return nil }
            return (target, mutation.classNames, usesQuirksMode)
        }
    }

    let selfRef = ScriptBridgeRef()
    var hasCustomElementDefinitions = false
    enum ReadyState: String { case loading, interactive, complete }

    let context = JSContext(limits: .init(), redactThrownValues: true)
    let prompt = ConsolePrompt()
    let automation = AutomationScriptSession()
    var dialogHandler: ((PageDialogRequest) -> PageDialogResponse)?
    var selectedFiles: ((Node) -> [SelectedFile])?
    var clearSelectedFiles: ((Node) -> Void)?
    var openSelectPicker: ((Node) -> Void)?
    var cachedFileSnapshots: [ObjectIdentifier: [SelectedFile]] = [:]
    var emulatedMediaType: (() -> String?)?
    let loader: DocumentLoader
    let modules: DocumentModules
    var imageRequests: DocumentImages { loader.images }
    let document: Node
    let permitsDocumentScripts: Bool
    let implementation = JSHostSlot("implementation")
    let authorSheets: DocumentStyleSheets
    let timers: ScriptTimers
    private let fileReading: ScriptTimers
    let audio: DocumentAudio
    let mediaPresentation: ScriptMediaPresentation
    let mediaCapturePermissions = ScriptMediaRequests<Bool>()
    let permissionGate: ScriptPermissionGate
    let activeInputLeases = NSHashTable<ScriptMediaCaptureLease>.weakObjects()
    let mediaEndRequests = ScriptMediaRequests<Void>()
    let displayCaptureRequests = ScriptMediaRequests<Result<ScriptDisplayCaptureResult, any Error>>()
    let audioOutputRequests = ScriptMediaRequests<Result<ScriptAudioOutputDevice, any Error>>()
    let webAudio = ScriptWebAudioTasks()
    let gamepads = ScriptGamepads()
    let midi = ScriptMIDI()
    let mediaSession = ScriptMediaSession()
    lazy var mediaRequests: [any ScriptMediaRequestQueue] = [
        mediaCapturePermissions, displayCaptureRequests, audioOutputRequests, mediaEndRequests,
        permissionGate, midi, webAudio, gamepads, mediaSession,
    ]
    /// Set by the browser shell after it has recorded a per-origin media grant.
    /// It remains nil for every document until that explicit decision is made.
    var mediaCapture: (any ScriptMediaCaptureProvider)?
    /// The shell's answers for geolocation, notifications and clipboard reads.
    /// Nil keeps each capability's engine default.
    var permissions: (any ScriptPermissionProvider)? {
        get { permissionGate.provider }
        set { permissionGate.provider = newValue }
    }
    let video = DocumentVideo()
    let mediaSources = ScriptMediaSource()
    let fullscreen: DocumentFullscreen
    let animationFrames: ScriptAnimationFrames
    let idleCallbacks: ScriptIdleCallback
    private(set) var isClosed = false
    /// Ends each remote control command that waits for a promise of this document.
    var automationWaits: [UUID: AsyncStream<Void>.Continuation] = [:]

    func endAutomationWaits() {
        for wait in automationWaits.values { wait.finish() }
    }
    let performance: PerformanceTimeline
    let trustedTypes: ScriptTrustedTypes
    let stringLists: DOMStringLists
    private var lastTaskWasMedia = false
    private var preferDueTask = false
    let windowDocument: WindowDocument
    let windowProxies = WeakKeyMap<WindowIdentity, JSObject>()
    /// Finds the proxy of a removed frame's window for as long as a script refers to it.
    let windowViews = WeakMap<WindowIdentity, WindowProxy>()
    weak var hold: RealmHold?
    /// The document left the frame tree, but scripts of other documents still refer to this realm.
    private(set) var isDetached = false
    var frames: FrameAccess?
    let frameObjects = WeakMap<JSObject, JSObject>()
    /// The page replaces this with the capture state its input handling uses.
    var pointerCapture = PointerCapture()

    let storageEvents = DocumentInbox<StorageEventTask>()
    let clipboardChanges = DocumentInbox<ClipboardChangeNotice>()
    var deliverClipboardChange: ((ClipboardChangeNotice) throws -> Void)?
    var storageObjects: [StorageEndpoint: JSObject] = [:]
    private var selectionEvents: [(target: Node, type: String)] = []
    private var pendingSelectionChanges = Set<ObjectIdentifier>()
    let fetches = ScriptFetches()
    var workers: WorkerHost?
    var policy: ScriptPolicy
    var currentMediaPreferences: MediaPreferences
    var constructingForms = Set<ObjectIdentifier>()
    private lazy var promiseRejections = ScriptPromiseRejectionTracker(
        events: events,
        receiver: window,
        taskOwner: document,
        timers: timers,
        reportException: { [weak self] in self?.reportException($0) },
        reportUnhandled: { [weak self] in self?.reportException($0) }
    )
    var cachedBaseURL: CachedBaseURL?
    var cachedNames: (revision: UInt64, names: [String: [Node]])?
    private var layoutRequired = false
    private var retainedStyleMutation: RetainedStyleMutation?
    var needsLayout: Bool {
        get { layoutRequired }
        set {
            if newValue {
                invalidateLayout()
            } else {
                layoutRequired = false
                retainedStyleMutation = nil
            }
        }
    }

    /// Media and resources of the changed nodes still have to be updated at the end of the task.
    /// The current layout stays valid.
    func changedOutsideDocument() {
        layoutRequired = true
        retainedStyleMutation = nil
    }

    func takeRetainedStyleMutation() -> RetainedStyleMutation? {
        defer { retainedStyleMutation = nil }
        return retainedStyleMutation
    }

    func invalidateLayout(
        changingChildrenOf parent: Node? = nil,
        previous: [Node]? = nil,
        reason: String? = nil,
        inlineStyleTarget: Node? = nil,
        selectorMutation: SelectorMutation? = nil
    ) {
        let invalidationReason = reason ?? (parent != nil ? "child-list" : "dom")
        if invalidationReason == "style-attribute", parent == nil, previous == nil,
            !layoutRequired || retainedStyleMutation != nil
        {
            retainedStyleMutation = RetainedStyleMutation(
                after: retainedStyleMutation,
                inline: inlineStyleTarget,
                selectorMutation: selectorMutation
            )
        } else {
            retainedStyleMutation = nil
        }
        layoutRequired = true
        clientGeometry?.invalidate(
            changingChildrenOf: parent,
            previous: previous,
            reason: invalidationReason,
            inlineStyleTarget: inlineStyleTarget,
            selectorMutation: selectorMutation
        )
    }

    var styleAttributesChanged = false
    let clientGeometry: ClientGeometry?
    let clientWindow: ScriptWindowMetrics
    var scrollChanged = false
    var needsPaint = false
    var animatedStylesChanged = false {
        didSet {
            if animatedStylesChanged { clientGeometry?.invalidate(reason: "animation") }
        }
    }
    var scrollWake: AsyncStream<Void>.Continuation?
    private var pendingScrolls: [Node] = []
    var pendingToggles: [PendingToggle.Key: PendingToggle] = [:]
    private var scrollDeadline: ContinuousClock.Instant?
    private var pendingScrollEnds: [Node] = []
    private var scrollEndDeadline: ContinuousClock.Instant?
    /// Positions arrive without a mark on the last one, so a scroll ends once they stop changing.
    private static let scrollSettleTime = Duration.milliseconds(100)
    let rectangles: RectangleInterfaces
    let screen: ScriptScreen
    let visualViewportTarget = DOMEventTarget()
    var documentHidden = false {
        didSet {
            if documentHidden && !oldValue {
                wakeLock?.documentDidBecomeHidden()
                viewTransitions.documentDidBecomeHidden()
            } else if oldValue && !documentHidden {
                schedulePageReveal()
            }
        }
    }
    var wakeLock: ScriptWakeLock?
    let viewTransitions = ScriptViewTransitions()
    let documentReferrer: String
    var titleChanged = false
    /// HTML §7.4.6.1, a document's "page showing".
    var isPageShowing = false
    var hasRevealedPage = false
    let navigatorChanges = DocumentInbox<NavigatorChange>()
    let navigatorOverrides: NavigatorOverrides?
    var networkObservation: UUID?
    var announcedOnline = true
    let windowTarget: DOMEventTarget
    var window: JSObject { context.globalObject }
    var readyState: ReadyState = .loading
    var documentStreamGeneration = UUID()
    var pendingLoad: (framesReady: () -> Bool, dispatch: () throws -> Void)?
    private var readyLoad: (() throws -> Void)? {
        guard let pendingLoad, !loader.delaysLoad, !imageRequests.hasEvents, pendingLoad.framesReady()
        else { return nil }
        return pendingLoad.dispatch
    }
    private(set) var currentScript: Node?
    let events: EventInterfaces
    let rtcConnections: ScriptRTCConnections
    let animations: ScriptAnimations
    weak var timeline: DocumentTimeline?
    var eventListeners: ScriptEventListeners { events.listeners }

    var observesAnimationLifecycleEvents: Bool {
        for type in Self.animationLifecycleEventTypes {
            if eventListeners.observes(type) { return true }
        }
        return false
    }

    private static let animationLifecycleEventTypes = [
        "animationstart", "animationiteration", "animationend", "animationcancel",
        "transitionrun", "transitionstart", "transitionend", "transitioncancel",
    ]
    private final class PendingMediaUpdate {
        weak var fullscreen: DocumentFullscreen?

        init(fullscreen: DocumentFullscreen? = nil) {
            self.fullscreen = fullscreen
        }
    }

    private var mediaQueryLists: [ScriptMediaQueryList] = []
    private var pendingMediaUpdate: PendingMediaUpdate?
    private var resizeFrom: CGSize?
    private var reportingError = false
    private var hasOpaqueScript = false
    var reportHandlerDiagnostic: (PageDiagnostic) -> Void = { _ in }
    enum FailureOrigin { case host, uncaught }
    var reportFailure: (Error, JSExceptionDetails?, FailureOrigin) -> Void = { _, _, _ in }
    var onStop: (() -> Void)?
    private lazy var mutationObservers = MutationObserverInstaller(bridge: self)
    lazy var intersectionObservers = IntersectionObservers(bridge: self)
    lazy var resizeObservers = ResizeObservers(bridge: self)
    private var objects: [ObjectIdentifier: JSObject] = [:]
    private var wrappedImageElements: [ObjectIdentifier: Node] = [:]

    // Wrappers already retain their native node. Only the forward map is
    // needed for identity, including when another realm wraps the same node.
    var wrappedNodes: some Sequence<Node> {
        objects.values.lazy.compactMap { $0.hostState as? Node }
    }

    var wrappedImageNodes: Dictionary<ObjectIdentifier, Node>.Values {
        wrappedImageElements.values
    }

    func nodeWrapperTarget(_ object: JSObject) -> Node? {
        context.hostState(of: object) as? Node
    }

    private let matrixPrototypeProvider: () -> JSObject
    var matrixPrototype: JSObject { matrixPrototypeProvider() }
    let datasetPrototype: JSObject
    lazy var collectionInterfaces = CollectionInterfaces(self)
    var attributeInterfaces: AttributeInterfaces { nodeInterfaces.attributes }
    lazy var customElements = CustomElements(self)
    private var cachedNodeInterfaces: NodeInterfaces?
    var nodeInterfaces: NodeInterfaces {
        if let cachedNodeInterfaces { return cachedNodeInterfaces }
        let created = NodeInterfaces(self)
        cachedNodeInterfaces = created
        return created
    }
    lazy var ranges = RangeInterfaces(self)
    lazy var selection = DocumentSelection(bridge: self)
    private(set) var loadedCanvases: CanvasBindings?
    var canvases: CanvasBindings {
        if let loadedCanvases { return loadedCanvases }
        let created = CanvasBindings(self)
        loadedCanvases = created
        return created
    }
    lazy var ruleInterfaces = RuleInterfaces(self)
    lazy var styleDeclarationPrototype = installStyleDeclarationPrototype(staged: true)
    lazy var sheetPrototype = installStyleSheets(staged: true)
    lazy var styleSheetBasePrototype: JSObject = installStyleSheetBase(staged: true)
    private var cssNamespace: JSObject?
    private var highlightInterfaces: (highlight: JSObject, registry: JSObject, object: JSObject)?
    /// Script-registered custom properties from `CSS.registerProperty()`.
    var registeredProperties: [String: PropertyRegistration] = [:]
    var registeredPropertiesDidChange: (() -> Void)?
    /// Live CSS Custom Highlight API entries and mutation hook.
    var customHighlightLayers: (() -> [CustomHighlightEntry])?
    var onHighlightsChange: (() -> Void)?
    /// The `document.fonts` of the document that this window shows, once a script has read it.
    weak var documentFontFaces: ScriptFontFaceSet?
    lazy var typedOM = TypedOMInterfaces(self)
    lazy var stylePropertyMaps = installStylePropertyMaps(staged: true)
    lazy var tokenListPrototype = installTokenListPrototype(staged: true)
    private(set) lazy var timeRangesPrototype = ScriptTimeRanges.install(in: context, staged: true)
    private(set) lazy var mediaErrorPrototype = installMediaErrorPrototype(staged: true)
    private(set) lazy var videoPlaybackQualityPrototype = installVideoPlaybackQualityPrototype(staged: true)
    private(set) lazy var pipInterfaces = installPictureInPictureInterfaces(staged: true)

    private func ensureHighlightInterfaces() -> (highlight: JSObject, registry: JSObject, object: JSObject) {
        if let highlightInterfaces { return highlightInterfaces }
        let triple = installHighlights(on: cssNamespace, staged: true)
        highlightInterfaces = triple
        return triple
    }

    private func exposeCSSOrStyleSheetGlobal(named name: String) {
        switch name {
        case "CSS":
            guard cssNamespace == nil else { return }
            let css = installCSSNamespaceObject()
            cssNamespace = css
            if let existing = highlightInterfaces {
                css.defineAccessor("highlights", getter: { .object(existing.object) })
            } else {
                highlightInterfaces = installHighlights(on: css, staged: true)
            }
        case "Highlight":
            context.exposeLazyGlobal(name, for: ensureHighlightInterfaces().highlight)
        case "HighlightRegistry":
            context.exposeLazyGlobal(name, for: ensureHighlightInterfaces().registry)
        case "StyleSheet":
            context.exposeLazyGlobal(name, for: styleSheetBasePrototype)
        case "CSSStyleSheet":
            context.exposeLazyGlobal(name, for: sheetPrototype)
        default:
            if let prototype = typedOM.prototype(named: name) {
                context.exposeLazyGlobal(name, for: prototype)
            }
        }
    }
    private var mediaStreamsInstalled: ScriptMedia.StreamInterfaces?
    private var canvasCaptureTrackPrototype: JSObject?
    private var webAudioInstalled = false
    private var webRTCInstalled = false
    private var domExceptionType: JSHostExceptionType?

    @discardableResult
    func ensureMediaStreams() -> ScriptMedia.StreamInterfaces {
        if let mediaStreamsInstalled { return mediaStreamsInstalled }
        let installed = ScriptMedia.installStreams(
            in: self,
            domException: domExceptionType,
            installExtras: false
        )
        mediaStreamsInstalled = installed
        return installed
    }

    @discardableResult
    func ensureCanvasCaptureTrack() -> JSObject? {
        if let canvasCaptureTrackPrototype { return canvasCaptureTrackPrototype }
        let streams = ensureMediaStreams()
        let prototype = canvases.installCaptureTrack(inheriting: streams.track)
        canvasCaptureTrackPrototype = prototype
        return prototype
    }

    private func ensureWebAudio() {
        guard !webAudioInstalled else { return }
        webAudioInstalled = true
        ScriptWebAudio.install(in: self)
    }

    private func ensureWebRTC() {
        guard !webRTCInstalled else { return }
        webRTCInstalled = true
        ensureMediaStreams()
        guard let blobPrototype = fetches.bodyPrototypes?.blob else { return }
        ScriptWebRTC.install(
            in: context,
            events: events,
            timers: timers,
            bridge: self,
            connections: rtcConnections,
            blobPrototype: blobPrototype
        )
    }

    let textTracks = ScriptTextTracks()
    let videoFrames = ScriptVideoFrameCallbacks()
    weak var pictureInPictureElement: Node?
    var pipWindowObject: JSObject?
    lazy var locationPrototype = context.installHostInterface("Location")
    let textEncoding: TextEncodingInstaller
    let webAssembly: LazyWebAssembly
    var styleSheetObjects:
        [ObjectIdentifier: (source: String, href: String?, originClean: Bool, object: JSObject)] = [:]

    let location: DocumentLocation
    let history: ScriptHistory
    let navigation: ScriptNavigation
    let focus: DocumentFocus
    let clipboard: ClipboardBackend
    var viewportWidth: Double { Double(clientGeometry?.viewport?.size.width ?? 0) }
    let computedStyle: (Node, String?) -> ComputedStyle
    var cookies: CookieView? {
        didSet { if let cookies { latestCookies = cookies } }
    }
    private(set) var latestCookies: CookieView?
    var writes: [ScriptCookieWrite] = []
    var parserInsertion: ParserInsertion?

    init(
        document: Node,
        permitsDocumentScripts: Bool = true,
        loader: DocumentLoader = DocumentLoader(),
        windowTarget: DOMEventTarget = DOMEventTarget(),
        windowDocument: WindowDocument? = nil,
        authorSheets: DocumentStyleSheets,
        url: URL,
        location: DocumentLocation? = nil,
        referrer: String = "",
        policy: ScriptPolicy,
        mediaPreferences: MediaPreferences? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        timeOrigin: ContinuousClock.Instant? = nil,
        focus: DocumentFocus,
        clipboard: ClipboardBackend = ClipboardBackend(),
        audio: DocumentAudio = DocumentAudio(),
        fullscreen: DocumentFullscreen = DocumentFullscreen(),
        clientGeometry: ClientGeometry? = nil,
        screen: ScreenMetrics = ScreenMetrics(size: .zero),
        windowMetrics: WindowMetrics = WindowMetrics(),
        timeline: DocumentTimeline? = nil,
        computedStyle: @escaping (Node, String?) -> ComputedStyle,
        workerScriptLoader: WorkerScriptLoader? = nil,
        navigatorOverrides: NavigatorOverrides? = nil
    ) {
        self.permitsDocumentScripts = permitsDocumentScripts
        self.loader = loader
        modules = DocumentModules(context: context)
        self.policy = policy
        currentMediaPreferences = mediaPreferences ?? policy.mediaPreferences
        self.windowTarget = windowTarget
        self.navigatorOverrides = navigatorOverrides
        timers = ScriptTimers(now: now)
        fileReading = ScriptTimers(now: now)
        mediaPresentation = ScriptMediaPresentation(now: now, audio: audio)
        let origin = timeOrigin ?? now()
        let clock = PerformanceClock(now: now, origin: origin)
        animationFrames = ScriptAnimationFrames(clock: clock)
        idleCallbacks = ScriptIdleCallback(now: now)
        self.document = document
        self.authorSheets = authorSheets
        self.focus = focus
        self.clipboard = clipboard
        self.audio = audio
        self.fullscreen = fullscreen
        audio.video = video
        self.clientGeometry = clientGeometry
        clientWindow = ScriptWindowMetrics(windowMetrics)
        self.screen = ScriptScreen(screen)
        self.computedStyle = computedStyle
        let location = location ?? DocumentLocation(url: url)
        self.location = location
        documentReferrer = referrer
        datasetPrototype = context.installHostInterface("DOMStringMap")
        rectangles = RectangleInterfaces(context)
        self.windowDocument =
            windowDocument
            ?? WindowDocument(
                window: WindowIdentity(),
                origin: WindowOrigin(url, sandboxed: policy.opaqueOrigin)
            )
        if windowDocument == nil { self.windowDocument.window.activate(self.windowDocument) }
        let clientHintPolicy = policy.network?.clientHints.policy
        permissionGate = ScriptPermissionGate(
            site: { [document = self.windowDocument] in document.site },
            origin: { [document = self.windowDocument] in document.origin.serialized },
            isAllowed: { name in
                guard policy.isSecureContext else { return false }
                // Notifications have no Permissions Policy feature that could delegate them to a frame
                // from another origin.
                if name == "notifications" {
                    return policy.ancestorURLs.isEmpty || clientHintPolicy?.isFirstParty != false
                }
                return clientHintPolicy?.allowsFeature(name) ?? true
            },
            hasTransientActivation: { [activation = self.windowDocument.activation, now] in
                activation.isActive(at: now())
            },
            now: now
        )

        events = EventInterfaces(context: context, clock: clock, isSecureContext: policy.isSecureContext)
        rtcConnections = ScriptRTCConnections(events: events, now: now)
        self.timeline = timeline
        animations = ScriptAnimations(
            context: context,
            events: events,
            clock: clock,
            origin: origin,
            timeline: timeline
        )
        history = ScriptHistory(location: location, context: context, events: events, now: now)
        navigation = ScriptNavigation(location: location, context: context, events: events)
        var permissionOverride: (String) -> String? = { _ in nil }
        let shared = WebGlobals.installShared(
            in: context,
            rectanglePrototype: rectangles.mutable,
            events: events,
            clock: clock,
            fetches: fetches,
            timers: timers,
            fileReading: fileReading,
            isWindow: true,
            mediaSources: mediaSources,
            activation: self.windowDocument.activation,
            isSecureContext: policy.isSecureContext,
            allowsHighEntropyValues: clientHintPolicy?.allowsHighEntropyValues ?? true,
            navigatorOverrides: navigatorOverrides,
            policyAllows: { feature in clientHintPolicy?.allowsFeature(feature) ?? true },
            permissionStateOverride: { permissionOverride($0) },
            permissions: permissionGate
        )
        domExceptionType = shared.domException
        matrixPrototypeProvider = shared.matrixPrototype
        textEncoding = shared.textEncoding
        webAssembly = shared.webAssembly
        performance = shared.performance
        trustedTypes = shared.trustedTypes
        stringLists = shared.stringLists
        selfRef.set(self)
        permissionOverride = ScriptMedia.permissionStateOverride(in: self)
        trustedTypes.policy = { [weak self] in self?.policy ?? policy }
        trustedTypes.documentURL = { [weak self] in
            self?.location.documentURL.absoluteString ?? url.absoluteString
        }
        trustedTypes.referrer = { [weak self] in
            guard let ref = self?.documentReferrer, !ref.isEmpty else { return nil }
            return ref
        }
        loader.installModules(
            modules,
            baseURL: { [weak self] in self?.documentBaseURL.flatMap { URL(string: $0.href) } },
            referrerPolicy: { [weak self] in self?.policy.referrerPolicy ?? .noReferrer },
            didReject: { [weak self] request, address in
                guard let self else { return }
                reportScriptViolation(
                    of: request.url,
                    at: address,
                    options: request.referrer.options.descendant(integrity: request.integrity),
                    under: self.policy
                )
            }
        )
        fetches.reporting?.document = document
        if let timing = policy.network?.timing {
            performance.recordNavigation(timing)
            if url.isWebAddress { fetches.reporting?.documentStatus = timing.status }
        }
        events.wrapNode = { [weak self] in self?.wrap($0) ?? .null }
        events.scrollOffset = { [weak self] in
            self?.clientGeometry?.viewport?.scrollOffset ?? .zero
        }
        events.targetOffset = { [weak self] node, point in
            guard let box = self?.clientGeometry?.box(for: node), let origin = box.layoutRects.first?.origin
            else { return nil }
            let point = box.layoutPoint(point)
            return CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        }
        events.afterCallback = { [weak self] in self?.checkpoint() }
        events.reportException = { [weak self] in self?.reportException($0) }
        events.reportThrownValue = { [weak self] in self?.reportThrownValue($0) }
        // Scripts of one origin call into each other's realms, so each realm checks this itself.
        context.setInterruptionCheck { UnloadBudget.isSpent }
        context.promiseRejectionTracker = { [weak self] event in
            self?.trackPromiseRejection(event)
        }
        context.installGlobalInterface("Window", inheriting: events.targetPrototype)
        let host = context.makeHostObject(
            prototype: nodeInterfaces.prototype(for: document, htmlInterface: nil)
        )
        document.documentWindow = windowTarget
        document.didAdoptElement = { [weak self] in self?.installContentHandlers(on: $0) }
        document.textSelectionDidChange = { [weak self] control, explicit in
            self?.queueSelectionEvents(on: control, explicit: explicit)
        }
        document.queueToggleEvent = { [weak self] node, kind, details in
            self?.queueToggleEvent(on: node, kind: kind, details: details)
        }
        context.hostObjectCache = self
        animations.bridge = self
        objects[ObjectIdentifier(windowTarget)] = window
        window["document"] = bind(document, to: host, origin: self.windowDocument.origin.httpOrigin)
        _ = customElements
        _ = ranges
        selection.install(in: self)
        mediaSources.installLazy(in: self)
        ScriptBeacon.install(on: shared.navigator, in: self)
        gamepads.installLazy(on: shared.navigator, in: self)
        mediaSession.installLazy(on: shared.navigator, in: self, objectFreeze: shared.objectFreeze)
        let streamSchema =
            shared.domException != nil
            ? LazyWebAPIs.mediaStreamsWithError
            : LazyWebAPIs.mediaStreams
        context.defineLazyGlobals(schema: streamSchema) { [weak self] _ in
            _ = self?.ensureMediaStreams()
        }
        context.defineLazyGlobals(schema: LazyWebAPIs.canvasCapture) { [weak self] _ in
            _ = self?.ensureCanvasCaptureTrack()
        }
        context.defineLazyGlobals(schema: LazyWebAPIs.webAudio) { [weak self] _ in
            self?.ensureWebAudio()
        }
        context.defineLazyGlobals(schema: LazyWebAPIs.mediaStreamTrackEvent) { [weak self] _ in
            _ = self?.ensureMediaStreams()
        }
        if policy.isSecureContext {
            midi.install(on: shared.navigator, in: self)
            context.defineLazyGlobals(schema: LazyWebAPIs.audioWorklet) { [weak self] _ in
                self?.ensureWebAudio()
            }
            let navigatorObject = shared.navigator.object
            let mediaDevicesSlot = JSHostSlot("mediaDevices")
            let ensureMediaDevices: () -> JSObject = { [weak self, weak navigatorObject] in
                if let navigatorObject, case .object(let existing)? = mediaDevicesSlot[navigatorObject] {
                    return existing
                }
                guard let self else {
                    preconditionFailure("Bridge closed during MediaDevices installation")
                }
                let streams = self.ensureMediaStreams()
                let devices = ScriptMedia.installDevicesObject(in: self, using: streams)
                if let navigatorObject { mediaDevicesSlot[navigatorObject] = .object(devices) }
                return devices
            }
            context.defineLazyGlobals(schema: LazyWebAPIs.mediaDevices) { _ in _ = ensureMediaDevices() }
            shared.navigator.defineGetter("mediaDevices") { .object(ensureMediaDevices()) }

            let objectFreeze = shared.objectFreeze
            var cookieStoreInstalled = false
            context.defineLazyGlobals(schema: LazyWebAPIs.cookieStore) { [weak self] _ in
                guard let self, !cookieStoreInstalled else { return }
                cookieStoreInstalled = true
                ScriptCookieStore.install(in: self, objectFreeze: objectFreeze)
            }

            let clipboardSlot = JSHostSlot("clipboard")
            let ensureClipboard: () -> JSObject = { [weak self, weak navigatorObject] in
                if let navigatorObject, case .object(let existing)? = clipboardSlot[navigatorObject] {
                    return existing
                }
                guard let self else {
                    preconditionFailure("Bridge closed during Clipboard installation")
                }
                let installed = ScriptClipboard.install(in: self, objectFreeze: objectFreeze)
                if let navigatorObject { clipboardSlot[navigatorObject] = .object(installed) }
                return installed
            }
            context.defineLazyGlobals(schema: LazyWebAPIs.clipboard) { _ in _ = ensureClipboard() }
            shared.navigator.defineGetter("clipboard") { .object(ensureClipboard()) }

            let wakeLockSlot = JSHostSlot("wakeLock")
            let ensureWakeLock: () -> JSObject = { [weak self, weak navigatorObject] in
                if let navigatorObject, case .object(let existing)? = wakeLockSlot[navigatorObject] {
                    return existing
                }
                guard let self else {
                    preconditionFailure("Bridge closed during WakeLock installation")
                }
                let (installed, object) = ScriptWakeLock.installInterfaces(in: self)
                self.wakeLock = installed
                if let navigatorObject { wakeLockSlot[navigatorObject] = .object(object) }
                return object
            }
            context.defineLazyGlobals(schema: LazyWebAPIs.wakeLock) { _ in _ = ensureWakeLock() }
            shared.navigator.defineGetter("wakeLock") { .object(ensureWakeLock()) }
        }
        installDOMParser()
        _ = mutationObservers
        _ = intersectionObservers
        _ = resizeObservers
        window.defineAccessor("window") { [weak window] in window.map(JSValue.object) ?? .undefined }
        for name in ["self", "frames"] {
            window.defineThrowingAccessor(
                name,
                getter: { [weak window] in window.map(JSValue.object) ?? .undefined },
                setter: { [weak context] value in context?.setGlobal(name, value: value) }
            )
        }
        installWindowNames()
        installWindowMembers()
        location.install(
            document: host,
            window: window,
            prototype: locationPrototype,
            stringLists: stringLists,
            in: context
        )
        history.installLazy(in: self)
        navigation.installLazy(in: self)
        viewTransitions.install(in: self)
        context.defineLazyGlobals(schema: LazyWebAPIs.styleAndMedia.schema) { [weak self] index in
            guard let self else { return }
            let name = LazyWebAPIs.styleAndMedia[index]
            switch name {
            case "CSSStyleDeclaration":
                self.context.exposeLazyGlobal(name, for: self.styleDeclarationPrototype)
            case "StylePropertyMapReadOnly":
                self.context.exposeLazyGlobal(name, for: self.stylePropertyMaps.readOnly)
            case "StylePropertyMap":
                self.context.exposeLazyGlobal(name, for: self.stylePropertyMaps.prototype)
            case "DOMTokenList":
                self.context.exposeLazyGlobal(name, for: self.tokenListPrototype)
            case "TimeRanges":
                self.context.exposeLazyGlobal(name, for: self.timeRangesPrototype)
            case "MediaError":
                self.context.exposeLazyGlobal(name, for: self.mediaErrorPrototype)
            case "VideoPlaybackQuality":
                self.context.exposeLazyGlobal(name, for: self.videoPlaybackQualityPrototype)
            case "PictureInPictureWindow":
                self.context.exposeLazyGlobal(name, for: self.pipInterfaces.window)
            case "PictureInPictureEvent":
                self.context.exposeLazyGlobal(name, for: self.pipInterfaces.event)
            default:
                if let prototype = self.ruleInterfaces.prototype(named: name) {
                    self.context.exposeLazyGlobal(name, for: prototype)
                } else {
                    self.exposeCSSOrStyleSheetGlobal(named: name)
                }
            }
        }
        textTracks.installLazy(in: self)
        window.hostState = windowTarget
        for type in Self.globalEventHandlerTypes {
            eventListeners.installHandler(type, on: window, target: windowTarget)
        }
        for type in Self.windowEventHandlerTypes {
            eventListeners.installHandler(type, on: window, target: windowTarget)
        }
        document.measureDispatch = { [weak performance] event, target in
            performance?.measureDispatch(of: event, to: target)
        }
        performance.resolveURL = { [weak self] in
            URLRecord.parse($0, base: self?.documentBaseURL)?.href
        }
        performance.awaitsPresentation = { [weak clientGeometry] in
            clientGeometry?.awaitsPresentation ?? false
        }
        clientGeometry?.didScroll = { [weak self] node in
            self?.performance.endContentfulPaints()
            guard let self else { return }
            let target = node ?? document
            scrollEndIsPending(for: target)
            guard context.isExecuting || eventListeners.observes("scroll") else { return }
            guard !pendingScrolls.contains(where: { $0 === target }) else { return }
            pendingScrolls.append(target)
            if pendingScrolls.count == 1 {
                scrollDeadline = timers.now()
                scrollWake?.yield()
            }
        }
        observeNetworkStatus()
        installViewportMetrics()
        self.screen.installLazy(in: self)
        installMediaQueries()
        installWindowDialogs()
        installComputedStyle()
        animationFrames.install(in: context)
        idleCallbacks.install(in: context)
        let rtcSchema =
            DOMException.baseType(in: context) != nil
            ? LazyWebAPIs.webRTCWithError
            : LazyWebAPIs.webRTC
        context.defineLazyGlobals(schema: rtcSchema) { [weak self] _ in
            self?.ensureWebRTC()
        }
        installMessaging()
        fetches.install(in: context, isWindow: true) { [weak self] in
            (self?.location.url ?? url, { [weak self] in self?.documentBaseURL }, self?.policy ?? policy)
        }
        workers = WorkerHost(
            context: context,
            base: url,
            events: events,
            policy: { [weak self] in self?.policy ?? policy },
            loader: workerScriptLoader
        )
    }

    private func scrollEndIsPending(for target: Node) {
        guard context.isExecuting || eventListeners.observes("scrollend") else { return }
        if !pendingScrollEnds.contains(where: { $0 === target }) { pendingScrollEnds.append(target) }
        scrollEndDeadline = timers.now() + Self.scrollSettleTime
        if pendingScrollEnds.count == 1 { scrollWake?.yield() }
    }

    func evaluate(
        _ source: String,
        sourceName: String? = nil,
        sourceStart: JSSourcePosition? = nil,
        options: ScriptFetchOptions = .default
    ) throws {
        _ = try context.reportingExceptions(to: events.reportThrownValue) {
            try context.evaluate(
                source,
                sourceName: sourceName,
                sourceStart: sourceStart,
                hostDefined: modules.hostDefined(for: options),
                wantsValue: false
            )
        }
    }

    func scriptStart(_ response: Response) -> JSSourcePosition {
        if let timing = PerformanceTimeline.ResourceTiming(
            element: "script",
            response: response,
            client: location.url,
            clock: performance.clock
        ) {
            performance.recordResource(timing)
        }
        // Attach the fetch decision to the parsed code. Two callbacks with
        // identical source URLs can have different disclosure requirements.
        let muted =
            !response.isCORS && response.url.isWebAddress
            && (policy.opaqueOrigin || response.crossedOrigin
                || !matchesCSPOrigin(response.url, location.url))
        if muted { hasOpaqueScript = true }
        return JSSourcePosition(address: response.url.absoluteString, redactErrors: muted)
    }

    func reportException(_ error: Error) {
        reportFailure(error, context.takeExceptionDetails(), .host)
    }

    /// HTML report an exception. Save the original stack before a listener
    /// can throw. A nested failure goes to the console without another event.
    func reportThrownValue(_ value: JSValue, allowMuting: Bool = true) {
        let details = allowMuting ? context.takeExceptionDetails() : nil
        let position = details?.frames.lazy.compactMap(\.position).first
        // An unlocated throw cannot safely be attributed to a public source.
        let muted = allowMuting && (position?.redactErrors ?? hasOpaqueScript)
        let info: ScriptErrorInfo =
            muted
            ? .muted
            : .describe(
                value,
                filename: position?.address ?? location.url.absoluteString,
                position: position
            )
        do {
            if try !dispatchWindowError(info, error: muted ? .null : value) { return }
        } catch {
            reportException(error)
        }
        reportFailure(value.redactedError, details, .uncaught)
    }

    func dispatchWindowError(_ info: ScriptErrorInfo, error: JSValue = .null) throws -> Bool {
        guard !reportingError else { return true }
        reportingError = true
        defer { reportingError = false }
        return try events.dispatchError(info, on: window, error: error)
    }

    /// HTML restores currentScript after script cleanup, including the
    /// microtask checkpoint when the outermost execution context exits.
    func runWithCheckpoint(at element: Node?, _ operation: () -> Void) {
        let previous = currentScript
        currentScript = element?.root(composed: false).shadowOptions == nil ? element : nil
        func run() {
            operation()
            checkpoint()
        }
        if let timeline {
            timeline.withScriptTime(run)
        } else {
            run()
        }
        currentScript = previous
    }

    /// Selection API §6.2 coalesces selectionchange per target. HTML's select
    /// event gets its own task for each explicit change of extent or direction.
    private func queueSelectionEvents(on control: Node, explicit: Bool) {
        if pendingSelectionChanges.insert(ObjectIdentifier(control)).inserted {
            selectionEvents.append((control, "selectionchange"))
        }
        if explicit { selectionEvents.append((control, "select")) }
    }

    func queueDocumentSelectionChange() {
        if pendingSelectionChanges.insert(ObjectIdentifier(document)).inserted {
            selectionEvents.append((document, "selectionchange"))
        }
    }

    /// A removed frame no longer runs document tasks. Objects retained by another
    /// realm can still enqueue promise reactions in its JavaScript context.
    private var pendingDetachedContext: JSContext? {
        guard let page = frames?.page, page.windowRealm === self else { return nil }
        for frame in page.detachedFrames.allObjects {
            guard let realm = frame.windowRealm, realm.isDetached else { continue }
            if !realm.context.isExecuting, realm.context.hasQueuedJobs { return realm.context }
        }
        return nil
    }

    var nextTaskDeadline: ContinuousClock.Instant? {
        // Sibling frames compete by posting time, independent of traversal order.
        let other = nextNonRenderingDeadline(now: timers.now(), animationsDeadline: animations.nextDeadline)
        var task = includingWindowMessages(other)
        if let frame = animationFrames.nextDeadline { task = min(task ?? frame, frame) }
        if let idle = idleCallbacks.nextDeadline { task = min(task ?? idle, idle) }
        return task
    }

    private func includingWindowMessages(_ deadline: ContinuousClock.Instant?) -> ContinuousClock.Instant? {
        guard let posted = windowDocument.inbox.nextDeadline else { return deadline }
        return min(deadline ?? posted, posted)
    }

    private func nextNonRenderingDeadline(
        now: ContinuousClock.Instant,
        animationsDeadline: ContinuousClock.Instant?,
        includingVideo: Bool = true
    ) -> ContinuousClock.Instant? {
        // A script can scroll first and listen later in the same task, but not after it.
        if scrollEndDeadline != nil, !context.isExecuting, !eventListeners.observes("scrollend") {
            scrollEndDeadline = nil
            pendingScrollEnds.removeAll()
        }
        var deadline = timers.nextDeadline
        if let file = fileReading.nextDeadline { deadline = min(deadline ?? file, file) }
        // A task of another frame can settle a promise of this one.
        if !context.isExecuting, context.hasQueuedJobs || pendingDetachedContext != nil { return now }
        if readyLoad != nil || screen.hasChanges { return now }
        if let scrollDeadline { deadline = min(deadline ?? scrollDeadline, scrollDeadline) }
        if let scrollEndDeadline { deadline = min(deadline ?? scrollEndDeadline, scrollEndDeadline) }
        if let ready = intersectionObservers.deadline { deadline = min(deadline ?? ready, ready) }
        if let ready = resizeObservers.deadline { deadline = min(deadline ?? ready, ready) }
        if let reply = fetches.nextDeadline { deadline = min(deadline ?? reply, reply) }
        if let reply = rtcConnections.nextDeadline { deadline = min(deadline ?? reply, reply) }
        for queue in mediaRequests {
            if let reply = queue.nextDeadline { deadline = min(deadline ?? reply, reply) }
        }
        if let frame = mediaPresentation.nextDeadline { deadline = min(deadline ?? frame, frame) }
        if let event = audio.nextDeadline { deadline = min(deadline ?? event, event) }
        if let event = textTracks.nextDeadline { deadline = min(deadline ?? event, event) }
        if includingVideo {
            if let event = video.nextDeadline { deadline = min(deadline ?? event, event) }
            if let event = mediaSources.nextDeadline { deadline = min(deadline ?? event, event) }
        }
        if let ready = focus.textEditing.spelling.nextDeadline { deadline = min(deadline ?? ready, ready) }
        if let ready = history.nextDeadline { deadline = min(deadline ?? ready, ready) }
        if let ready = storageEvents.nextDeadline { deadline = min(deadline ?? ready, ready) }
        if let ready = clipboardChanges.nextDeadline { deadline = min(deadline ?? ready, ready) }
        if let ready = navigatorChanges.nextDeadline { deadline = min(deadline ?? ready, ready) }
        if let ready = animationsDeadline { deadline = min(deadline ?? ready, ready) }
        if !selectionEvents.isEmpty || imageRequests.hasEvents
            || workers?.hasEvents == true || loadedCanvases?.hasFrames == true
        {
            deadline = min(deadline ?? now, now)
        }
        if let reply = loader.nextDeadline(now: now) {
            deadline = min(deadline ?? reply, reply)
        }
        return deadline
    }

    var hasDueTask: Bool {
        nextTaskDeadline.map { $0 <= timers.now() } ?? false
    }

    func runNextTask(
        session: BrowserSession,
        execute: (Node, DocumentLoader.Delivery) throws -> Void,
        styleSheet: ((Node, Result<DocumentLoader.LoadedStyleSheet, Error>) throws -> Void)? = nil
    ) throws {
        let giveOthersTurn = lastTaskWasMedia
        lastTaskWasMedia = false
        // The checkpoint after this task runs them.
        if context.hasQueuedJobs { return }
        if let detached = pendingDetachedContext {
            try detached.performMicrotaskCheckpoint()
            return
        }
        if let load = readyLoad {
            pendingLoad = nil
            try load()
            return
        }
        if screen.hasChanges {
            try screen.dispatchChanges()
            return
        }
        // Give older tasks a turn during continuous scrolling. When rendering
        // wins, dispatch the coalesced scrolls before the due animation callbacks
        // in the same opportunity, so another scroll can't postpone those callbacks.
        let now = timers.now()
        let animDeadline = animations.nextDeadline
        let nonMessage = nextNonRenderingDeadline(
            now: now,
            animationsDeadline: animDeadline,
            includingVideo: false
        )
        let next = includingWindowMessages(nonMessage)
        // A stream of posted messages or expired timers must not hold a
        // media notification or data channel drain behind the entire queue.
        // Alternate task sources while both are ready, preserving the normal
        // microtask checkpoint and rendering opportunity after each task.
        let otherDue =
            next.map { $0 <= now } == true || animationFrames.nextDeadline.map { $0 <= now } == true
        if !giveOthersTurn || !otherDue {
            let output = video.nextDeadline
            if let append = mediaSources.nextDeadline, append <= now, append <= (output ?? append) {
                lastTaskWasMedia = true
                try mediaSources.deliver(in: self)
                return
            }
            if let output, output <= now {
                lastTaskWasMedia = true
                try video.deliver(in: self, session: session)
                return
            }
            if rtcConnections.nextIsChannelTraffic, try deliverRTC(before: now, since: now) {
                lastTaskWasMedia = true
                return
            }
        }
        // Keep posting times for task delivery, but let overdue rendering
        // proceed between messages. Scroll events share that opportunity.
        let beforeRendering: ContinuousClock.Instant?
        if let frame = animationFrames.nextDeadline, frame < now, next != nonMessage,
            case .message? = windowDocument.inbox.first?.message
        {
            beforeRendering = nonMessage
        } else {
            beforeRendering = next
        }
        let frameFirst =
            animationFrames.nextDeadline.map { frame in
                frame <= now
                    && (beforeRendering.map {
                        frame < $0 || (frame == $0 && frame == resizeObservers.deadline)
                    } ?? true)
            } ?? false
        if frameFirst || (scrollDeadline != nil && scrollDeadline == beforeRendering) {
            try revealPageIfNeeded()
            let targets = pendingScrolls
            pendingScrolls.removeAll()
            scrollDeadline = nil
            for target in targets {
                try target.dispatchEvent(DOMEvent(type: "scroll", bubbles: target === document))
                if target === document {
                    try visualViewportTarget.dispatchEvent(DOMEvent(type: "scroll"))
                }
            }
            animationFrames.run(in: context, events: events, sample: timeline?.currentInstant)
            return
        }
        if let file = fileReading.nextDeadline, file <= now, file == next {
            try deliverFileReads(since: now)
            return
        }
        if let ready = scrollEndDeadline, ready == next {
            let targets = pendingScrollEnds
            pendingScrollEnds.removeAll()
            scrollEndDeadline = nil
            for target in targets {
                try target.dispatchEvent(DOMEvent(type: "scrollend", bubbles: target === document))
                if target === document {
                    try visualViewportTarget.dispatchEvent(DOMEvent(type: "scrollend"))
                }
            }
            return
        }
        if let ready = focus.textEditing.spelling.nextDeadline, ready == next {
            if focus.textEditing.spelling.deliver() { needsPaint = true }
            return
        }
        if let ready = navigatorChanges.nextDeadline, ready == next,
            let change = navigatorChanges.take(before: ready)?.message
        {
            try deliverNavigatorChange(change)
            return
        }
        if let ready = resizeObservers.deadline, ready == next {
            try resizeObservers.deliver()
            return
        }
        if let ready = intersectionObservers.deadline, ready == next {
            intersectionObservers.deliver()
            return
        }
        if let ready = history.nextDeadline, ready == next {
            try history.deliver(in: self)
            return
        }
        if let ready = storageEvents.nextDeadline, ready == next,
            let event = storageEvents.take(before: ready)?.message
        {
            try deliverStorageEvent(event)
            return
        }
        if let ready = clipboardChanges.nextDeadline, ready == next,
            let notice = clipboardChanges.take(before: ready)?.message
        {
            try deliverClipboardChange?(notice)
            return
        }
        for queue in mediaRequests {
            if let ready = queue.nextDeadline, ready == next {
                queue.deliver(before: ready)
                return
            }
        }
        if let ready = animDeadline, ready <= now, next.map({ ready <= $0 }) ?? true {
            try animations.deliverDue()
            return
        }
        if !selectionEvents.isEmpty {
            let (target, type) = selectionEvents.removeFirst()
            if type == "selectionchange" { pendingSelectionChanges.remove(ObjectIdentifier(target)) }
            try target.dispatchEvent(DOMEvent(type: type, bubbles: true))
            return
        }
        if imageRequests.hasEvents {
            try imageRequests.deliver(in: context)
            return
        }
        if let loadedCanvases, loadedCanvases.hasFrames {
            loadedCanvases.takeFrames()
            return
        }
        if let ready = mediaPresentation.nextDeadline, ready <= now, ready <= (next ?? ready) {
            let update = try mediaPresentation.deliver(before: ready, in: self)
            if update.didPresent {
                if update.sizeChanged { needsLayout = true } else { needsPaint = true }
            }
            return
        }
        // Alternate when both queues are ready so a stream of messages
        // cannot starve timers or native tasks, and vice versa.
        let replyDue = fetches.nextDeadline.map { $0 <= now } == true
        if !preferDueTask || (!timers.isDue && !replyDue) {
            if try deliverRTC(before: next, since: now) { return }
            if windowDocument.inbox.nextDeadline != nil {
                preferDueTask = true
                try deliverMessage()
                return
            }
            if try workers?.deliverNext(checkpoint: checkpoint) == true {
                preferDueTask = true
                return
            }
        }
        if try loader.deliver(
            before: timers.nextDeadline,
            now: timers.now(),
            execute: execute,
            styleSheet: styleSheet
        ) {
            return
        }
        if let event = audio.nextDeadline, event <= timers.now(),
            event <= (timers.nextDeadline ?? event), event <= (fetches.nextDeadline ?? event)
        {
            try audio.deliver(in: self, session: session)
        } else if let event = textTracks.nextDeadline, event <= timers.now() {
            try textTracks.deliver(in: self, session: session)
        } else if try fetches.deliver(before: timers.nextDeadline, now: timers.now(), in: context) {
            preferDueTask = false
        } else {
            if idleCallbacks.hasExpiredTimeout(at: timers.now()) {
                idleCallbacks.run(
                    in: context,
                    events: events,
                    nextTimerDeadline: timers.nextDeadline,
                    onlyExpired: true
                )
            } else if timers.isDue {
                preferDueTask = false
                _ = try context.reportingExceptions(to: events.reportThrownValue) {
                    try timers.runNext(in: context)
                    return .undefined
                }
            } else if idleCallbacks.hasPending {
                idleCallbacks.run(
                    in: context,
                    events: events,
                    nextTimerDeadline: timers.nextDeadline
                )
            }
        }
    }

    private func deliverRTC(before deadline: ContinuousClock.Instant?, since start: ContinuousClock.Instant)
        throws -> Bool
    {
        guard try rtcConnections.deliver(before: deadline, in: context, checkpoint: checkpoint) else {
            return false
        }
        preferDueTask = true
        if fileReading.isDue {
            checkpoint()
            if timers.now() < start + ScriptAnimationFrames.interval, !context.interruptionRequested {
                try deliverFileReads(since: start)
            }
        }
        return true
    }

    // Use the file reading task source independently of timers. A reader
    // can queue its next slice immediately, or on a channel drain. Share
    // one frame budget, checking for aborts after each task's microtasks.
    private func deliverFileReads(since start: ContinuousClock.Instant) throws {
        let limit = start + ScriptAnimationFrames.interval
        while fileReading.isDue {
            _ = try context.reportingExceptions(to: events.reportThrownValue) {
                try fileReading.runNext(in: context)
                return .undefined
            }
            checkpoint()
            let now = timers.now()
            guard now < limit, !context.interruptionRequested else { return }
            if !fileReading.isDue, rtcConnections.nextIsChannelTraffic,
                try rtcConnections.deliver(before: now, in: context, checkpoint: checkpoint, until: limit)
            {
                checkpoint()
                guard timers.now() < limit, !context.interruptionRequested else { return }
            }
        }
    }

    private func trackPromiseRejection(_ event: JSPromiseRejectionEvent) {
        promiseRejections.track(
            event,
            report: { PageConsole.Rejection($0, frames: context.rejectionFrames) }
        )
    }

    /// Native callbacks may finish with an empty script stack even while
    /// event dispatch continues. A nested callback returns to its caller first.
    func checkpoint() {
        guard !context.isExecuting, !reportingError, !promiseRejections.isNotifying else { return }
        defer { if needsLayout { reconcileStyleLinks() } }
        do {
            if needsLayout { try audio.reconcile(in: context) }
            try video.reconcile(in: self)
            try mediaPresentation.reconcile(in: self)
            textTracks.registerAllTracks(in: document, bridge: self)
            let result = try context.withExceptionCapture { take in
                try context.performMicrotaskCheckpoint { error in
                    if let value = take() { reportThrownValue(value) } else { reportException(error) }
                }
            }
            if needsLayout {
                try video.reconcile(in: self)
                try mediaPresentation.reconcile(in: self)
            }
            if result.pendingJobs == 0, !context.interruptionRequested {
                promiseRejections.queueNotification()
            }
            loadedCanvases?.realm.sendFrames()
        } catch {
            reportException(error)
        }
    }

    /// Ends everything the document started and leaves its objects usable.
    func detach() {
        stop()
        isDetached = true
    }

    func close() {
        if !isDetached { stop() }
        isDetached = false
        windowProxies.removeAllObjects()
        windowViews.removeAllObjects()
        frameObjects.removeAllObjects()
        attributeInterfaces.close()
        loadedCanvases?.close()
        cachedFileSnapshots.removeAll()
        clearPrimaryWrappers()
        context.invalidate()
        objects.removeAll()
        wrappedImageElements.removeAll()
        styleSheetObjects.removeAll()
    }

    private func clearPrimaryWrappers() {
        let ownerID = ObjectIdentifier(self)
        for object in objects.values {
            if let node = object.hostState as? Node, node.primaryWrapperOwnerID == ownerID {
                node.primaryWrapperOwnerID = nil
                node.primaryWrapperObject = nil
            }
        }
    }

    private func stop() {
        isClosed = true
        endAutomationWaits()
        video.close()
        videoFrames.close()
        textTracks.close()
        pictureInPictureElement = nil
        pipWindowObject = nil
        mediaSources.close()
        pendingScrolls.removeAll()
        scrollDeadline = nil
        pendingScrollEnds.removeAll()
        scrollEndDeadline = nil
        if let networkObservation { NetworkStatus.shared.remove(networkObservation) }
        networkObservation = nil
        navigatorChanges.removeAll { _ in true }
        eventListeners.removeAll()
        mediaQueryLists.removeAll()
        pendingMediaUpdate = nil
        resizeFrom = nil
        if document.documentWindow === windowTarget {
            document.documentWindow = nil
            document.didAdoptElement = nil
            document.textSelectionDidChange = nil
            document.queueToggleEvent = nil
            document.resetCustomControl = nil
        }
        selectionEvents.removeAll()
        pendingSelectionChanges.removeAll()
        pendingToggles.removeAll()
        context.promiseRejectionTracker = nil
        focus.textEditing.spelling.reset()
        promiseRejections.close()
        timers.cancelAll()
        fileReading.cancelAll()
        animationFrames.cancelAll()
        idleCallbacks.cancelAll()
        animations.close()
        windowDocument.listening.store(false, ordering: .releasing)
        windowDocument.inbox.removeAll { _ in true }
        closeStorage()
        clipboardChanges.removeAll { _ in true }
        deliverClipboardChange = nil
        registeredPropertiesDidChange = nil
        customHighlightLayers = nil
        onHighlightsChange = nil
        fetches.cancelAll()
        rtcConnections.discard()
        // Input tracks and their clones can outlive a peer connection or a detached document.
        for lease in activeInputLeases.allObjects { lease.stopTracks() }
        for queue in mediaRequests { queue.cancelAll() }
        mediaPresentation.close()
        workers?.close()
        workers = nil
        pendingLoad = nil
        loader.cancelAll()
        mutationObservers.close()
        intersectionObservers.close()
        resizeObservers.close()
        wakeLock?.close()
        wakeLock = nil
        viewTransitions.close()
        automation.releaseAll()
    }

    func attributeDidChange(_ name: String, on node: Node, updatesFormOwners: Bool = true) {
        let name = name.asciiLowercased
        if name.utf8.count > 2 {
            let u = name.utf8
            if u[u.startIndex] == 111 && u[u.index(after: u.startIndex)] == 110 {
                updateContentHandler(name, on: node)
            }
        }
        if node.namespace == .html {
            if node.tag == "img",
                name == "src" || name == "srcset" || name == "sizes" || name == "loading"
            {
                imageRequests.sourceDidChange(node)
            } else if node.tag == "track" {
                textTracks.attributeDidChange(name, on: node, in: self)
            }
        }
        if name == "src", node.tag == "script", node["src"] != nil { prepareInsertedScript(node) }
        if node.isStyleSheetOwner || node.isBaseElement,
            node.affectsStyleSheets(attribute: name), isInRenderedDocument(node)
        {
            authorSheets(for: node).invalidate()
        }
        if node.hasOnlyStyleEffects(for: name) {
            guard isInRenderedDocument(node), clientGeometry?.usesStyleAttribute(name) != false else {
                return
            }
            styleAttributesChanged = true
            invalidateLayout(
                rendering: node,
                reason: "style-attribute",
                selectorMutation: .attributes(target: node, names: [name])
            )
        } else if name == "class" || name == "style" {
            invalidateLayout(rendering: node, reason: "style-attribute")
        } else {
            invalidateLayout(rendering: node)
        }
        if updatesFormOwners && hasCustomElementDefinitions {
            customElements.updateFormOwners(afterChanging: name)
        }
    }

    deinit {
        selfRef.clear()
        clearPrimaryWrappers()
    }

    /// Coalesce changes until the document gets a turn. Even without event
    /// listeners the commit can select new images for this viewport or scale.
    func mediaEnvironmentDidChange(
        resizedFrom previous: CGSize?,
        preferences: MediaPreferences? = nil,
        pendingFullscreen: DocumentFullscreen? = nil
    ) {
        let width = viewportWidth
        if previous?.width != CGFloat(width) || preferences != nil {
            if let preferences { currentMediaPreferences = preferences }
            let type = emulatedMediaType?()
            for list in mediaQueryLists {
                list.update(width: width, preferences: preferences, emulatedType: type)
            }
        }
        if resizeFrom == nil, eventListeners.observes("resize") || pendingFullscreen != nil {
            resizeFrom = previous
        }
        if let pending = pendingMediaUpdate {
            if let pendingFullscreen, pending.fullscreen !== pendingFullscreen {
                let update = PendingMediaUpdate(fullscreen: pendingFullscreen)
                pendingMediaUpdate = update
                queueMediaChanges(for: update)
            }
            return
        }
        guard
            resizeFrom != nil || mediaQueryLists.contains(where: \.hasChange)
                || imageRequests.hasResponsiveImages
        else { return }
        let update = PendingMediaUpdate(fullscreen: pendingFullscreen)
        pendingMediaUpdate = update
        queueMediaChanges(for: update)
    }

    private func queueMediaChanges(for update: PendingMediaUpdate) {
        let queue = { [weak self, weak update] in
            guard let self, let update, !self.isClosed, self.pendingMediaUpdate === update else { return }
            self.timers.queueTask(for: self.document) { [weak self, weak update] _ in
                guard let update else { return }
                self?.dispatchMediaChanges(for: update)
            }
        }
        if let pendingFullscreen = update.fullscreen {
            pendingFullscreen.queueMediaChangesAfterResolution { [weak update, weak pendingFullscreen] in
                guard let update, let pendingFullscreen, update.fullscreen === pendingFullscreen else {
                    return
                }
                update.fullscreen = nil
                queue()
            }
        } else {
            queue()
        }
    }

    private func dispatchMediaChanges(for update: PendingMediaUpdate) {
        guard pendingMediaUpdate === update else { return }
        if let pendingFullscreen = frames?.page?.fullscreenViewportTransition {
            update.fullscreen = pendingFullscreen
            queueMediaChanges(for: update)
            return
        }
        pendingMediaUpdate = nil
        let previous = resizeFrom
        resizeFrom = nil
        let changed = mediaQueryLists.filter { $0.takeChange() }
        if let previous, previous != clientGeometry?.viewport?.size {
            do {
                try windowTarget.dispatchEvent(DOMEvent(type: "resize"))
                try visualViewportTarget.dispatchEvent(DOMEvent(type: "resize"))
            } catch {
                reportException(error)
            }
        }
        for list in changed {
            let event = DOMEvent(type: "change")
            event.mediaQueryList = MediaQueryListEventDetails(media: list.media, matches: list.matches)
            do {
                try list.target.dispatchEvent(event)
            } catch {
                reportException(error)
            }
        }
    }

    func appendMediaQueryList(_ list: ScriptMediaQueryList) {
        mediaQueryLists.append(list)
    }

    func register(_ object: JSObject, for target: DOMEventTarget) {
        objects[ObjectIdentifier(target)] = object
        if let node = target as? Node {
            let ownerID = ObjectIdentifier(self)
            if node.primaryWrapperOwnerID == nil || node.primaryWrapperOwnerID == ownerID {
                node.primaryWrapperOwnerID = ownerID
                node.primaryWrapperObject = object
            }
        }
    }

    func wrapNewNode(_ node: Node, using object: JSObject? = nil) -> JSValue {
        if node.nodeDocument == nil { node.ownerDocument = document }
        return bind(node, to: object)
    }

    func wrapNewTextNode(_ node: Node, prototype: JSObject) -> JSValue {
        let object = context.makeHostObject(prototype: prototype)
        objects[ObjectIdentifier(node)] = object
        object.hostState = node
        let ownerID = ObjectIdentifier(self)
        if node.primaryWrapperOwnerID == nil || node.primaryWrapperOwnerID == ownerID {
            node.primaryWrapperOwnerID = ownerID
            node.primaryWrapperObject = object
        }
        return .object(object)
    }

    func wrapNewElement(_ node: Node) -> JSValue {
        let htmlInterface = node.htmlInterface
        let interfaces = cachedNodeInterfaces ?? nodeInterfaces
        let object = context.makeHostObject(
            prototype: interfaces.elementPrototype(for: node, htmlInterface: htmlInterface)
        )
        let id = ObjectIdentifier(node)
        objects[id] = object
        object.hostState = node
        let ownerID = ObjectIdentifier(self)
        if node.primaryWrapperOwnerID == nil || node.primaryWrapperOwnerID == ownerID {
            node.primaryWrapperOwnerID = ownerID
            node.primaryWrapperObject = object
        }
        if let htmlInterface {
            if htmlInterface == .webHTMLImageElement {
                wrappedImageElements[id] = node
            } else if htmlInterface == .webHTMLSelectElement || htmlInterface == .webHTMLFormElement {
                installElementCollections(on: object, scope: node, for: htmlInterface)
            } else if htmlInterface == .webHTMLVideoElement {
                _ = video.element(for: node)
            } else if htmlInterface == .webHTMLAudioElement {
                retainAudioState(of: node, on: object)
            }
        }
        return .object(object)
    }

    func wrapNode(_ node: Node?) -> JSValue {
        guard let node else { return .null }
        if node.primaryWrapperOwnerID == ObjectIdentifier(self), let cached = node.primaryWrapperObject {
            return .object(unsafeDowncast(cached, to: JSObject.self))
        }
        let id = ObjectIdentifier(node)
        if let cached = objects[id] { return .object(cached) }
        if node.isDocument, node !== document, let page = frames?.owner(of: node) {
            return wrapFrameDocument(page)
        }
        return bind(node)
    }

    func wrapNewDocument(
        _ node: Node,
        origin: HTTPOrigin?,
        address: String = "about:blank",
        using instance: JSObject? = nil
    ) -> JSValue {
        bind(node, to: instance, origin: origin, address: address)
    }

    func parseHTMLDocument(
        _ source: String,
        address: String? = nil,
        allowDeclarativeShadowRoots: Bool = false
    ) -> JSValue {
        let parsed = parseInertHTML(source, allowDeclarativeShadowRoots: allowDeclarativeShadowRoots)
        return bind(
            parsed,
            origin: windowDocument.origin.httpOrigin,
            address: address ?? location.documentURL.absoluteString
        )
    }

    func parseInertHTML(
        _ source: String,
        fragmentContext: Node? = nil,
        allowDeclarativeShadowRoots: Bool = false
    ) -> Node {
        HTMLParser.parseInert(
            source,
            fragmentContext: fragmentContext,
            allowDeclarativeShadowRoots: allowDeclarativeShadowRoots
        )
    }

    func cloneNode(_ source: JSValue, into destination: Node? = nil, options: JSValue) throws -> JSValue {
        let node = try treeNode(from: source)
        let subtree =
            if let destination {
                try importSubtree(options, into: destination)
            } else {
                options.isTruthy
            }
        guard let node else {
            return try attributeInterfaces.clone(source, into: destination, in: self)
        }
        if destination != nil, node.tag == "#document" {
            throw JSHostException("NotSupportedError", "Cannot import a document")
        }
        let copy: Node
        do {
            copy = try node.clone(
                in: destination ?? node.ownerDocument,
                subtree: subtree,
                step: context.hostIterationStep
            )
        } catch Node.CloneError.shadowRoot {
            throw JSHostException("NotSupportedError", "Cannot clone a shadow root")
        } catch Node.CloneError.limitExceeded {
            throw JSError.range("Cannot clone a tree deeper than the available stack")
        }
        if node.tag == "#document", let metadata = documentMetadata(for: node) {
            return bind(copy, origin: metadata.origin, address: metadata.address)
        }
        let result = bind(copy)
        customElements.upgradeSubtree(copy)
        return result
    }

    func wrap(_ target: DOMEventTarget?) -> JSValue {
        guard let target else { return .null }
        let id = ObjectIdentifier(target)
        if let cached = objects[id] { return .object(cached) }
        guard let node = target as? Node else { return .null }
        if node.tag == "#document", node !== document, let page = frames?.owner(of: node) {
            return wrapFrameDocument(page)
        }
        return bind(node)
    }

    func wrapFrameDocument(_ page: Page) -> JSValue {
        if let cached = objects[ObjectIdentifier(page.document)] { return .object(cached) }
        return bind(
            page.document,
            origin: page.windowDocument.origin.httpOrigin,
            address: page.location.documentURL.absoluteString,
            framePage: page
        )
    }

    private func bind(
        _ node: Node,
        to instance: JSObject? = nil,
        origin: HTTPOrigin? = nil,
        address: String = "about:blank",
        framePage: Page? = nil
    ) -> JSValue {
        let htmlInterface = node.isElement ? node.htmlInterface : nil
        let object =
            instance
            ?? context.makeHostObject(
                prototype: nodeInterfaces.prototype(for: node, htmlInterface: htmlInterface)
            )
        let id = ObjectIdentifier(node)
        objects[id] = object
        object.hostState = node
        let ownerID = ObjectIdentifier(self)
        if node.primaryWrapperOwnerID == nil || node.primaryWrapperOwnerID == ownerID {
            node.primaryWrapperOwnerID = ownerID
            node.primaryWrapperObject = object
        }
        if node.tag == "img" { wrappedImageElements[id] = node }
        if let htmlInterface { installElementCollections(on: object, scope: node, for: htmlInterface) }
        if node.tag == "#document" {
            node.installControlValidators()
            installDocument(on: object, for: node, origin: origin, address: address, framePage: framePage)
            return .object(object)
        }
        guard node.isElement else { return .object(object) }
        if node.namespace == .html, node.tag == "audio" { retainAudioState(of: node, on: object) }
        if htmlInterface == .webHTMLVideoElement { _ = video.element(for: node) }
        return .object(object)
    }

    private func htmlElement(_ receiver: JSValue) throws -> Node {
        try wrappedElement(receiver, as: .webHTMLElement)
    }

    /// HTML §3.2.6: global attributes exposed by `HTMLElement.prototype`.
    func installHTMLElementReflection(on interface: JSHostInterface) {
        interface.accessor(
            "innerText",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .domString(try innerText(of: htmlElement(receiver)))
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                try setInnerText(value, on: htmlElement(receiver))
            }
        )
        installGlobalAttributes(interface)
        interface.accessor(
            "hidden",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let value = try htmlElement(receiver)["hidden"]
                if value?.asciiLowercased == "until-found" { return .string("until-found") }
                return .boolean(value != nil)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try htmlElement(receiver)
                if case .string(let text) = value, text.text.asciiLowercased == "until-found" {
                    node.setAttribute("hidden", value: "until-found")
                } else if value.isTruthy {
                    node.setAttribute("hidden", value: "")
                } else {
                    node.removeAttribute("hidden")
                }
                attributeDidChange("hidden", on: node)
            }
        )
    }
}

extension JSReferenceGraph {
    /// Either wrapper can expose the other, so they share a lifetime.
    mutating func visitCached(_ object: JSObject, alongside owner: JSObject) {
        visitCached(object)
        link(object, to: owner)
        link(owner, to: object)
    }
}

extension ScriptBridge: JSHostObjectCache {
    func cachedWrapper(for node: Node) -> JSObject? {
        if node.primaryWrapperOwnerID == ObjectIdentifier(self), let cached = node.primaryWrapperObject {
            return unsafeDowncast(cached, to: JSObject.self)
        }
        return objects[ObjectIdentifier(node)]
    }

    func visitCachedObjects(_ graph: inout JSReferenceGraph) {
        // A reference to any part of a detached tree makes the others
        // accessible through traversal, including shadow and template contents.
        var representatives: [ObjectIdentifier: JSObject] = [:]
        var roots: [ObjectIdentifier: Node] = [:]
        var path: [ObjectIdentifier] = []
        let checkAttributes = !attributeInterfaces.isEmpty
        let canvases = loadedCanvases
        func treeRoot(of node: Node) -> Node {
            // Only cache ancestors. A leaf cannot occur on another node's
            // path, and its immediate parent may already be the root.
            guard var root = node.parent ?? node.documentFragmentHost else { return node }
            path.removeAll(keepingCapacity: true)
            while let parent = root.parent ?? root.documentFragmentHost {
                let id = ObjectIdentifier(root)
                if let known = roots[id] {
                    root = known
                    break
                }
                path.append(id)
                root = parent
            }
            for id in path { roots[id] = root }
            return root
        }
        // Prefer the existing root wrapper. Only trees whose root has
        // never been wrapped need a separately recorded representative.
        func representative(for root: Node) -> JSObject? {
            cachedWrapper(for: root) ?? representatives[ObjectIdentifier(root)]
        }
        var hasDetachedTrees = false
        for object in objects.values {
            guard let node = object.hostState as? Node else { continue }
            if node.isConnected && node.isOwnedBy(document) { continue }
            let root = treeRoot(of: node)
            guard root !== document else { continue }
            hasDetachedTrees = true
            if root === node {
                graph.visitCached(object)
            } else if let representative = representative(for: root) {
                graph.visitCached(object, alongside: representative)
            } else {
                graph.visitCached(object)
                representatives[ObjectIdentifier(root)] = object
            }
            if checkAttributes {
                attributeInterfaces.visitCachedObjects(for: node, alongside: object, in: &graph)
            }
            canvases?.visitCachedContext(for: node, alongside: object, in: &graph)
            // A detached leaf can still expose its windowless owner document.
            if !node.isOwnedBy(document), let owner = node.ownerDocument, owner !== document,
                owner !== root, let wrapper = cachedWrapper(for: owner)
            {
                graph.link(object, to: wrapper)
            }
        }

        // Native queues can expose a node again before any script holds its
        // wrapper. Keep the tree live until the operation or registration ends.
        guard hasDetachedTrees else { return }
        func retainTree(_ node: Node) {
            let root = treeRoot(of: node)
            if root !== document, let object = representative(for: root) {
                graph.link(window, to: object)
            }
        }
        if let currentScript { retainTree(currentScript) }
        pendingScrolls.forEach(retainTree)
        pendingScrollEnds.forEach(retainTree)
        for event in selectionEvents { retainTree(event.target) }
        mutationObservers.visitPendingNodes(retainTree)
        intersectionObservers.visitActiveNodes(retainTree)
        resizeObservers.visitActiveNodes(retainTree)
        eventListeners.visitActiveNodes(retainTree)
        animations.visitActiveNodes(retainTree)
        audio.visitActiveNodes(retainTree)
        video.visitActiveNodes(retainTree)
        loader.visitPendingNodes(retainTree)
        imageRequests.visitPendingNodes(retainTree)
    }

    func removeCachedObject(_ object: JSObject) {
        guard let node = object.hostState as? Node else { return }
        let id = ObjectIdentifier(node)
        guard objects[id] === object else { return }
        objects[id] = nil
        if node.primaryWrapperOwnerID == ObjectIdentifier(self) && node.primaryWrapperObject === object {
            node.primaryWrapperOwnerID = nil
            node.primaryWrapperObject = nil
        }
        if !wrappedImageElements.isEmpty { wrappedImageElements[id] = nil }
        if !attributeInterfaces.isEmpty { attributeInterfaces.forget(node) }
        loadedCanvases?.forget(node)
        if node.isElement {
            if node.tag == "video" || node.tag == "audio" { video.forget(node, in: self) }
            if hasCustomElementDefinitions { customElements.forget(node) }
            if node.tag == "img" || node.tag == "object" || node.tag == "video" || node.tag == "image" {
                imageRequests.forget(node)
            }
            if !styleSheetObjects.isEmpty { styleSheetObjects[id] = nil }
        }
    }
}

extension Node {
    /// Autonomous custom elements can use their own attributes for script
    /// state. Keep native invalidation for global attributes, tree assignment,
    /// focus, named access and dimensions used by the formatting context.
    fileprivate func hasOnlyStyleEffects(for name: String) -> Bool {
        guard namespace == .html else { return false }
        if name.hasPrefix("data-") {
            switch tag {
            case "base", "iframe", "link", "meta", "script", "style", "template":
                return false
            default:
                return true
            }
        }
        if name.hasPrefix("aria-") {
            return !(name == "aria-label" && tag == "select")
        }
        switch name {
        case "role", "tabindex", "spellcheck", "autocorrect", "autocapitalize", "translate":
            return true
        default:
            break
        }
        guard tag.utf8.contains(45), Node.isValidCustomElementName(tag),
            !name.hasPrefix("on")
        else { return false }
        switch name {
        case "class", "style", "id", "name", "slot", "is", "part", "exportparts",
            "hidden", "inert", "contenteditable", "autofocus", "disabled",
            "dir", "lang", "title", "width", "height",
            "colspan", "rowspan", "span",
            "popover", "draggable", "accesskey", "form":
            return false
        default: return true
        }
    }
}
