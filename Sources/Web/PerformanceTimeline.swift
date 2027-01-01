import DOM
import Foundation
import JavaScript
import Layout
import Networking

/// The buffer is in insertion order. Named measures resolve the last mark
/// recorded, even when explicit start times would put a different mark last.
final class PerformanceTimeline {
    /// In the alphabetical order of `supportedEntryTypes`.
    private enum Kind: String, CaseIterable {
        case event
        case firstInput = "first-input"
        case largestContentfulPaint = "largest-contentful-paint"
        case mark, measure, navigation, paint, resource
        case visibilityState = "visibility-state"

        var isWindowOnly: Bool { ![.mark, .measure, .resource].contains(self) }

        /// The Timing Entry Names Registry sets how many entries wait for a buffered observer
        /// when `performance.getEntries()` does not expose the type.
        var observerBufferSize: Int? {
            switch self {
            case .event, .largestContentfulPaint: 150
            case .firstInput: 1
            default: nil
            }
        }
    }
    private typealias Record = (value: Entry, object: JSObject)
    private lazy var serverTimings = ServerTimingInterface(in: context)

    /// Timing snapshot for a completed resource fetch.
    final class ResourceTiming: Sendable {
        let name: String
        let initiatorType: String
        let startTime: Double
        let duration: Double
        private let deliveryType: String
        private let nextHopProtocol: String
        private let redirectStart: Double
        private let redirectEnd: Double
        private let fetchStart: Double
        private let domainLookupStart: Double
        private let domainLookupEnd: Double
        private let connectStart: Double
        private let connectEnd: Double
        private let secureConnectionStart: Double
        private let requestStart: Double
        private let responseStart: Double
        private let responseEnd: Double
        private let transferSize: Double
        private let encodedBodySize: Double
        private let decodedBodySize: Double
        private let responseStatus: Int
        private let contentType: String
        private let contentEncoding: String
        private let renderBlocking: Bool
        let serverTiming: [ServerTiming]

        /// Keep network completion time even when the document consumes a
        /// deferred script or commits a prepared frame much later.
        convenience init?(
            element: String,
            response: Response,
            client: URL,
            clock: PerformanceClock,
            renderBlocking: Bool = false,
            opaqueClient: Bool = false
        ) {
            guard let request = response.timingRequestURL, request.isWebAddress,
                let fetch = response.navigationTiming
            else { return nil }
            self.init(
                requestURL: request,
                client: client,
                response: response,
                initiatorType: element,
                clock: clock,
                fallbackStart: fetch.fetchStart,
                fallbackEnd: fetch.responseEnd,
                decodedSize: response.data.count,
                renderBlocking: renderBlocking,
                opaqueClient: opaqueClient
            )
        }

        init(
            requestURL: URL,
            client: URL,
            response: Response,
            initiatorType: String,
            clock: PerformanceClock,
            fallbackStart: ContinuousClock.Instant,
            fallbackEnd: ContinuousClock.Instant,
            decodedSize: Int,
            renderBlocking: Bool = false,
            opaqueClient: Bool = false,
            timingOverride: NavigationFetchTiming? = nil
        ) {
            name = String(requestURL.absoluteString.prefix { $0 != "#" })
            self.initiatorType = initiatorType
            self.renderBlocking = renderBlocking
            let fetch = timingOverride ?? response.navigationTiming
            let fetchStartTime = clock.timestamp(at: fetch?.fetchStart ?? fallbackStart)
            let endInstant =
                if let fetchedEnd = fetch?.responseEnd, fetchedEnd > fallbackEnd {
                    fetchedEnd
                } else {
                    fallbackEnd
                }
            let responseEndTime = max(fetchStartTime, clock.timestamp(at: endInstant))
            fetchStart = fetchStartTime
            responseEnd = responseEndTime

            let scheme = response.url.scheme?.lowercased()
            let sameOrigin =
                scheme == "blob" || scheme == "data"
                || (!response.crossedOrigin && matchesCSPOrigin(response.url, client)
                    && matchesCSPOrigin(requestURL, client))
            let timingAllowPassed: Bool
            if opaqueClient {
                timingAllowPassed = false
            } else if sameOrigin {
                timingAllowPassed = true
            } else if let passed = response.timingAllowPassed {
                timingAllowPassed = passed
            } else {
                let clientOrigin = HTTPOrigin(client)?.serialized
                timingAllowPassed = response.timingAllowOrigin.contains { header in
                    header.split(separator: ",").contains { raw in
                        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        return token == "*" || (clientOrigin != nil && token == clientOrigin)
                    }
                }
            }

            // Server Timing §3. The metrics follow the same check as the other details.
            serverTiming = timingAllowPassed ? ServerTiming.parse(response) : []
            if timingAllowPassed {
                let rStart = fetch?.redirectStart.map(clock.timestamp(at:)) ?? 0
                let rEnd = fetch?.redirectEnd.map(clock.timestamp(at:)) ?? 0
                redirectStart = rStart
                redirectEnd = rEnd
                let dnsStart = fetch.map { clock.timestamp(at: $0.domainLookupStart) } ?? fetchStartTime
                let dnsEnd = max(
                    dnsStart,
                    fetch.map { clock.timestamp(at: $0.domainLookupEnd) } ?? dnsStart
                )
                let connStart = max(
                    dnsEnd,
                    fetch.map { clock.timestamp(at: $0.connectStart) } ?? dnsEnd
                )
                let connEnd = max(
                    connStart,
                    fetch.map { clock.timestamp(at: $0.connectEnd) } ?? connStart
                )
                let secStart = fetch?.secureConnectionStart.map(clock.timestamp(at:)) ?? 0
                let reqStart = max(
                    connEnd,
                    fetch.map { clock.timestamp(at: $0.requestStart) } ?? fetchStartTime
                )
                let resStart = max(
                    reqStart,
                    fetch.map { clock.timestamp(at: $0.responseStart) } ?? responseEndTime
                )
                domainLookupStart = dnsStart
                domainLookupEnd = dnsEnd
                connectStart = connStart
                connectEnd = connEnd
                secureConnectionStart = secStart
                requestStart = reqStart
                responseStart = min(resStart, responseEndTime)
                nextHopProtocol = fetch?.nextHopProtocol ?? ""
                deliveryType = fetch?.cached == true ? "cache" : ""
                // Timing-Allow-Origin permits measuring a transfer. It cannot
                // expose the status or MIME type of an opaque response.
                let exposeResponse = !response.isOpaque && (sameOrigin || response.isCORS)
                responseStatus = exposeResponse ? response.status : 0
                contentType = exposeResponse ? (response.mimeType ?? "") : ""
                let encoding =
                    !response.contentEncoding.isEmpty
                    ? response.contentEncoding
                    : (response.headerValues(for: "Content-Encoding").first?.lowercased() ?? "")
                contentEncoding = exposeResponse ? encoding : ""
                let safeDecoded = max(0, decodedSize)
                decodedBodySize = Double(safeDecoded)
                let encoded: Int64
                if encoding.isEmpty || encoding == "identity" {
                    encoded = Int64(safeDecoded)
                } else {
                    encoded = max(0, fetch?.encodedBodySize ?? response.contentLength ?? 0)
                }
                encodedBodySize = Double(encoded)
                // W3C Resource Timing substitutes 300 bytes for private HTTP headers.
                transferSize = fetch?.cached == false ? Double(encoded) + 300 : 0
                startTime = rStart > 0 ? rStart : fetchStartTime
            } else {
                redirectStart = 0
                redirectEnd = 0
                domainLookupStart = 0
                domainLookupEnd = 0
                connectStart = 0
                connectEnd = 0
                secureConnectionStart = 0
                requestStart = 0
                responseStart = 0
                nextHopProtocol = ""
                deliveryType = ""
                responseStatus = 0
                contentType = ""
                contentEncoding = ""
                decodedBodySize = 0
                encodedBodySize = 0
                transferSize = 0
                startTime = fetchStartTime
            }
            duration = max(0, responseEndTime - startTime)
        }

        func value(for name: String) -> JSValue {
            switch name {
            case "initiatorType": return .string(initiatorType)
            case "deliveryType": return .string(deliveryType)
            case "nextHopProtocol": return .string(nextHopProtocol)
            case "redirectStart": return .number(redirectStart)
            case "redirectEnd": return .number(redirectEnd)
            case "fetchStart": return .number(fetchStart)
            case "domainLookupStart": return .number(domainLookupStart)
            case "domainLookupEnd": return .number(domainLookupEnd)
            case "connectStart": return .number(connectStart)
            case "connectEnd": return .number(connectEnd)
            case "secureConnectionStart": return .number(secureConnectionStart)
            case "requestStart": return .number(requestStart)
            case "finalResponseHeadersStart", "responseStart": return .number(responseStart)
            case "responseEnd": return .number(responseEnd)
            case "transferSize": return .number(transferSize)
            case "encodedBodySize": return .number(encodedBodySize)
            case "decodedBodySize": return .number(decodedBodySize)
            case "responseStatus": return .number(Double(responseStatus))
            case "renderBlockingStatus": return .string(renderBlocking ? "blocking" : "non-blocking")
            case "contentType": return .string(contentType)
            case "contentEncoding": return .string(contentEncoding)
            case "workerMatchedSourceType", "workerFinalSourceType": return .string("")
            default: return .number(0)
            }
        }
    }

    private final class EntryList: JSReferenceHolder {
        let entries: [Record]

        init(_ entries: [Record]) {
            self.entries = entries
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            for entry in entries { graph.visit(.object(entry.object)) }
        }
    }

    private final class Observer {
        enum Mode { case single, multiple }

        var mode: Mode?
        var types = Set<Kind>()
        var records: [Record] = []
        var reportDrops = false
        var durationThreshold = PerformanceTimeline.defaultDurationThreshold

        func accepts(_ entry: Entry) -> Bool {
            types.contains(entry.kind) && (entry.kind != .event || entry.duration >= durationThreshold)
        }

        func takeRecords() -> [Record] {
            defer { records = [] }
            return records
        }
    }

    private final class Entry {
        let kind: Kind
        let name: String
        let start: Double
        private let measuredDuration: Double
        let navigation: NavigationTiming?
        let resource: ResourceTiming?
        /// Values of the members that only this kind of entry has.
        let members: [String: JSValue]
        private(set) weak var node: Node?
        var duration: Double { navigation?.duration ?? resource?.duration ?? measuredDuration }

        init(
            _ kind: Kind,
            name: String,
            start: Double,
            duration: Double = 0,
            members: [String: JSValue] = [:],
            node: Node? = nil
        ) {
            self.members = members
            self.node = node
            self.kind = kind
            self.name = name
            self.start = start
            measuredDuration = duration
            navigation = nil
            resource = nil
        }

        init(_ navigation: NavigationTiming) {
            members = [:]
            kind = .navigation
            name = navigation.name
            start = 0
            measuredDuration = 0
            self.navigation = navigation
            resource = nil
        }

        init(_ resource: ResourceTiming) {
            members = [:]
            kind = .resource
            name = resource.name
            start = resource.startTime
            measuredDuration = resource.duration
            navigation = nil
            self.resource = resource
        }

        func json(in context: JSContext) throws -> JSObject {
            let result = try context.makeObject()
            result["name"] = .string(name)
            result["entryType"] = .string(kind.rawValue)
            result["startTime"] = .number(start)
            result["duration"] = .number(duration)
            for (name, value) in members { result[name] = value }
            return result
        }

        var serverTiming: [ServerTiming]? { navigation?.serverTiming ?? resource?.serverTiming }

        func matches(_ name: String?) -> Bool {
            guard let name else { return true }
            return self.name.utf16.elementsEqual(name.utf16)
        }

        static func read(_ receiver: JSValue) throws -> Entry {
            guard case .object(let object) = receiver, let entry = object.hostState as? Entry else {
                throw JSError.type("Expected a PerformanceEntry")
            }
            return entry
        }
    }

    /// A legacy PerformanceTiming object reads the live navigation record.
    /// Its weak link avoids extending a discarded document's lifetime.
    private final class LegacyTiming {
        weak var timeline: PerformanceTimeline?
    }

    private final class LegacyNavigation {
        weak var timeline: PerformanceTimeline?
    }

    // W3C Resource Timing §4.5: initial resource timing buffer size limit is 250.
    private static let defaultResourceTimingBufferSize: UInt32 = 250
    // W3C Event Timing §3.5 and §3.6. Shorter events are not buffered, and no observer can ask below 16.
    private static let defaultDurationThreshold = 104.0
    private static let minimumDurationThreshold = 16.0
    /// W3C Event Timing §3.3, without the continuous events it excludes.
    private static let measuredEventTypes = [
        "auxclick", "beforeinput", "click", "compositionend", "compositionstart", "compositionupdate",
        "contextmenu", "dblclick", "dragend", "dragenter", "dragleave", "dragover", "dragstart", "drop",
        "gotpointercapture", "input", "keydown", "keypress", "keyup", "lostpointercapture", "mousedown",
        "mouseenter", "mouseleave", "mouseout", "mouseover", "mouseup", "pointercancel", "pointerdown",
        "pointerenter", "pointerleave", "pointerout", "pointerover", "pointerup", "touchcancel", "touchend",
        "touchstart",
    ]

    private let context: JSContext
    private let events: EventInterfaces
    private let timers: ScriptTimers
    private let supportedTypes: [Kind]
    let clock: PerformanceClock
    private let isWindow: Bool
    private let detail = JSHostSlot("detail")
    private var entries: [Record] = []
    private var resourceTimingBufferCount = 0
    private var maxResourceTimingBufferSize: UInt32 = defaultResourceTimingBufferSize
    private var resourceTimingSecondaryBuffer: [Record] = []
    private var resourceTimingBufferFullEventPending = false
    private let performanceTarget = DOMEventTarget()
    private var performanceObject: JSObject?
    private var legacyTimingObject: JSObject?
    private var legacyNavigationObject: JSObject?
    private var interfacesInstalled = false
    private var entryPrototype: JSObject!
    private var measurePrototype: JSObject!
    private var performanceConstructorPrototype: JSObject?
    private var observerPrototype: JSObject?
    private var legacyTimingPrototype: JSObject?
    private var legacyNavigationPrototype: JSObject?
    private var eventCountsPrototype: JSObject?
    private var resourcePrototype: JSObject?
    private var navigationPrototype: JSObject?
    private var paintPrototype: JSObject?
    private var visibilityPrototype: JSObject?
    private var pendingNavigation: NavigationTiming?
    private var pendingNavigationQueued = false
    private var pendingEntries: [Entry] = []
    private var awaitsFirstPaint = true
    private var awaitsContentfulPaint = true
    private var eventPrototype: JSObject?
    private var largestPaintPrototype: JSObject?
    private var observerBuffers: [Kind: [Record]] = [:]
    private var droppedEntries: [Kind: Int] = [:]
    private var eventCounts = Dictionary(uniqueKeysWithValues: measuredEventTypes.map { ($0, 0) })
    private var interactionCount = 0
    private var hasFirstInput = false
    private struct MeasuredEvent {
        let type: String
        let start: Double
        let processingStart: Double
        let processingEnd: Double
        let cancelable: Bool
        let interaction: Int
        weak var target: Node?
    }
    private var measuredEvents: [MeasuredEvent] = []
    /// Whether a changed document still has to present a frame.
    var awaitsPresentation: () -> Bool = { false }
    var resolveURL: (String) -> String? = { _ in nil }
    private var reportsLargestPaint = true
    private var largestPaint = 0.0
    /// The content each element has shown: an image source, or an empty string for text.
    private let shownContent = NSMapTable<Node, NSString>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )
    private let observerCallback = JSHostSlot("callback")
    // Registration keeps the JS observer alive and establishes delivery order.
    private var observers: [(object: JSObject, state: Observer)] = []
    private var deliveryScheduled = false

    init(
        context: JSContext,
        events: EventInterfaces,
        timers: ScriptTimers,
        clock: PerformanceClock,
        isWindow: Bool
    ) {
        self.context = context
        self.timers = timers
        supportedTypes = Kind.allCases.filter { isWindow || !$0.isWindowOnly }
        self.events = events
        self.clock = clock
        self.isWindow = isWindow
        let group = isWindow ? LazyWebAPIs.performanceWindow : LazyWebAPIs.performanceWorker
        context.defineLazyGlobals(schema: group.schema) { [weak self, weak context] index in
            guard let self, let context else { return }
            self.ensureInterfaces()
            let name = group[index]
            if name == "performance" {
                guard let performance = self.performanceObject else { return }
                context.globalObject.defineThrowingAccessor(
                    "performance",
                    getter: { .object(performance) },
                    setter: { [weak context] in context?.setGlobal("performance", value: $0) }
                )
                return
            }
            let prototype: JSObject? =
                switch name {
                case "PerformanceEntry": self.entryPrototype
                case "PerformanceMeasure": self.measurePrototype
                case "PerformanceMark": self.markPrototype
                case "PerformanceServerTiming": self.serverTimings.prototype
                case "PerformanceResourceTiming": self.resourcePrototype
                case "PerformanceNavigationTiming": self.navigationPrototype
                case "PerformancePaintTiming": self.paintPrototype
                case "VisibilityStateEntry": self.visibilityPrototype
                case "PerformanceEventTiming": self.eventPrototype
                case "LargestContentfulPaint": self.largestPaintPrototype
                case "Performance": self.performanceConstructorPrototype
                case "PerformanceTiming": self.legacyTimingPrototype
                case "PerformanceNavigation": self.legacyNavigationPrototype
                case "EventCounts": self.eventCountsPrototype
                case "PerformanceObserver": self.observerPrototype
                case "PerformanceObserverEntryList": self.entryListPrototype
                default: nil
                }
            if let prototype { context.exposeLazyGlobal(name, for: prototype) }
        }
    }

    private func ensureInterfaces() {
        guard !interfacesInstalled else { return }
        interfacesInstalled = true
        entryPrototype = context.makeLazyHostInterface("PerformanceEntry") { [detail] interface in
            interface.getter("name") { .string(try Entry.read($0).name) }
            interface.getter("entryType") { .string(try Entry.read($0).kind.rawValue) }
            interface.getter("startTime") { .number(try Entry.read($0).start) }
            interface.getter("duration") { .number(try Entry.read($0).duration) }
            interface.method("toJSON", length: 0) { [weak context] receiver, _ in
                let entry = try Entry.read(receiver)
                guard let context, case .object(let object) = receiver else { return .undefined }
                let result = try entry.json(in: context)
                if entry.kind == .mark || entry.kind == .measure { result["detail"] = detail[object] }
                return .object(result)
            }
        }
        measurePrototype = context.makeLazyHostInterface(
            "PerformanceMeasure",
            inheriting: entryPrototype
        ) { [detail] in
            Self.installDetail($0, kind: .measure, detail: detail)
        }
        _ = markPrototype
        _ = serverTimings
        let resource = installTimingInterface(
            "PerformanceResourceTiming",
            inheriting: entryPrototype,
            fields: NavigationTiming.resourceFields,
            isNavigation: false
        )
        resourcePrototype = resource
        if isWindow {
            navigationPrototype = installTimingInterface(
                "PerformanceNavigationTiming",
                inheriting: resource,
                fields: NavigationTiming.navigationFields,
                isNavigation: true
            )
            paintPrototype =
                context.makeLazyHostInterface("PerformancePaintTiming", inheriting: entryPrototype) { _ in }
            visibilityPrototype =
                context.makeLazyHostInterface("VisibilityStateEntry", inheriting: entryPrototype) { _ in }
            eventPrototype = installMembers(
                "PerformanceEventTiming",
                kinds: [.event, .firstInput],
                members: ["processingStart", "processingEnd", "cancelable", "interactionId"],
                node: "target"
            )
            largestPaintPrototype = installMembers(
                "LargestContentfulPaint",
                kinds: [.largestContentfulPaint],
                members: ["renderTime", "loadTime", "size", "id", "url"],
                node: "element"
            )
        }
        installPerformance(inheriting: events.targetPrototype)
        installPerformanceObserver()

        if let navigation = pendingNavigation {
            pendingNavigation = nil
            recordNavigation(navigation)
        }
        if !pendingEntries.isEmpty {
            let queued = pendingEntries
            pendingEntries = []
            for entry in queued {
                switch entry.kind {
                case .resource:
                    if let resource = entry.resource { recordResource(resource) }
                case .visibilityState:
                    if let visibilityPrototype { record(entry, prototype: visibilityPrototype) }
                case .paint:
                    if let paintPrototype { record(entry, prototype: paintPrototype) }
                case .event, .firstInput:
                    if let eventPrototype { recordForObservers(entry, prototype: eventPrototype) }
                case .largestContentfulPaint:
                    if let largestPaintPrototype {
                        recordForObservers(entry, prototype: largestPaintPrototype)
                    }
                default: break
                }
            }
        }
        if pendingNavigationQueued {
            pendingNavigationQueued = false
            queueNavigationEntry()
        }
    }

    private lazy var entryListPrototype = context.makeLazyHostInterface("PerformanceObserverEntryList") {
        interface in
        installQueries(on: interface) { receiver in
            guard case .object(let object) = receiver, let list = object.hostState as? EntryList else {
                throw JSError.type("Expected a PerformanceObserverEntryList")
            }
            return list.entries
        }
    }

    private func installPerformanceObserver() {
        _ = entryListPrototype
        let interface = context.makeLazyHostInterface("PerformanceObserver", length: 1) {
            [observerCallback] object, arguments in
            guard let callback = arguments.first, callback.isCallable else {
                throw JSError.type("Expected a performance observer callback")
            }
            observerCallback[object] = callback
            object.hostState = Observer()
        }
        observerPrototype = interface.prototype
        func observer(_ receiver: JSValue) throws -> (JSObject, Observer) {
            guard case .object(let object) = receiver, let state = object.hostState as? Observer else {
                throw JSError.type("Expected a PerformanceObserver")
            }
            return (object, state)
        }
        interface.method("observe", length: 1) { [weak self] receiver, arguments in
            let (object, state) = try observer(receiver)
            try self?.observe(state, object: object, options: arguments.first ?? .undefined)
            return .undefined
        }
        interface.method("disconnect", length: 0) { [weak self] receiver, _ in
            let (_, state) = try observer(receiver)
            self?.observers.removeAll { $0.state === state }
            state.types.removeAll()
            state.records.removeAll()
            return .undefined
        }
        interface.method("takeRecords", length: 0) { [weak context] receiver, _ in
            let (_, state) = try observer(receiver)
            return try context?.makeArray(state.takeRecords().map { .object($0.object) }) ?? .undefined
        }
        if case .object(let constructor) = interface.prototype["constructor"] {
            let cache = JSHostSlot("supportedEntryTypes")
            let freeze = context.objectFreeze()
            constructor.defineThrowingAccessor("supportedEntryTypes") { [weak self, weak constructor] in
                guard let self, let constructor else { return .undefined }
                if let cached = cache[constructor] { return cached }
                let types = try context.makeArray(supportedTypes.map { .string($0.rawValue) })
                let frozen = try context.invoke(freeze.get(), arguments: [types])
                cache[constructor] = frozen
                return frozen
            }
        }
    }

    /// Performance Timeline §5.2. The first call chooses the observer mode.
    /// A list replaces the subscription, while single types accumulate.
    private func observe(_ state: Observer, object: JSObject, options: JSValue) throws {
        guard case .object = options else { throw JSError.type("Expected PerformanceObserverInit") }
        let buffered = try member("buffered", in: options)
        let threshold = try member("durationThreshold", in: options).map(finite)
        let entryTypes = try member("entryTypes", in: options).map { sequence in
            guard case .object = sequence else { throw JSError.type("Expected a sequence of entry types") }
            return try context.iterate(sequence).map { try context.string($0) }
        }
        let type = try member("type", in: options).map { try context.string($0) }
        guard entryTypes != nil || type != nil else { throw JSError.type("An entry type is required") }
        guard entryTypes == nil || (type == nil && buffered == nil && threshold == nil) else {
            throw JSError.type("entryTypes cannot be combined with other options")
        }
        let mode: Observer.Mode = entryTypes == nil ? .single : .multiple
        if let previous = state.mode, previous != mode {
            throw JSHostException("InvalidModificationError", "Cannot change observer mode")
        }
        state.mode = mode
        state.reportDrops = true
        if let entryTypes {
            let requested = Set(entryTypes.compactMap(Kind.init(rawValue:))).intersection(supportedTypes)
            guard !requested.isEmpty else { return }
            state.types = requested
            state.durationThreshold = Self.defaultDurationThreshold
        } else if let type, let kind = Kind(rawValue: type), supportedTypes.contains(kind) {
            state.types.insert(kind)
            if kind == .event {
                state.durationThreshold = max(
                    Self.minimumDurationThreshold,
                    threshold ?? Self.defaultDurationThreshold
                )
            }
            if buffered?.isTruthy == true {
                state.records += (observerBuffers[kind] ?? entries).filter {
                    $0.value.kind == kind && state.accepts($0.value)
                }
                if !state.records.isEmpty { scheduleDelivery() }
            }
        } else {
            return
        }
        if !observers.contains(where: { $0.state === state }) {
            observers.append((object, state))
        }
    }

    private func notifyObservers(of entry: Entry, object: JSObject) {
        for (_, state) in observers where state.accepts(entry) {
            state.records.append((entry, object))
            scheduleDelivery()
        }
    }

    private func scheduleDelivery() {
        guard !deliveryScheduled else { return }
        deliveryScheduled = true
        timers.queueTask(for: self) { [weak self] _ in self?.deliverObservers() }
    }

    private func deliverObservers() {
        deliveryScheduled = false
        // Take a snapshot of registrations. Each observer drains its own queue
        // at callback time so earlier callbacks can disconnect later observers.
        for (object, state) in observers {
            guard !state.records.isEmpty, let callback = observerCallback[object] else { continue }
            let list = context.makeHostObject(prototype: entryListPrototype)
            list.hostState = EntryList(state.takeRecords())
            do {
                let options = try context.makeObject()
                if state.reportDrops {
                    let dropped = state.types.reduce(0) { $0 + (droppedEntries[$1] ?? 0) }
                    options["droppedEntriesCount"] = .number(Double(dropped))
                    state.reportDrops = false
                }
                try events.invoke(
                    context.callback(from: callback),
                    this: .object(object),
                    arguments: [.object(list), .object(object), .object(options)]
                )
            } catch {
                events.reportException(error)
            }
            events.afterCallback()
        }
    }

    private func serverTiming(of receiver: JSValue) throws -> JSValue {
        guard let metrics = try Entry.read(receiver).serverTiming, case .object(let object) = receiver else {
            throw JSError.type("Expected a PerformanceResourceTiming")
        }
        return try serverTimings.value(metrics, of: object, in: context)
    }

    private func installTimingInterface(
        _ name: String,
        inheriting parent: JSObject,
        fields: [String],
        isNavigation: Bool
    ) -> JSObject {
        context.makeLazyHostInterface(name, inheriting: parent) { [weak self, weak context] interface in
            func readValue(_ receiver: JSValue, field: String) throws -> JSValue {
                let entry = try Entry.read(receiver)
                if isNavigation {
                    guard let timing = entry.navigation else {
                        throw JSError.type("Expected a " + name)
                    }
                    return timing.value(for: field)
                }
                if let resource = entry.resource { return resource.value(for: field) }
                if let navigation = entry.navigation { return navigation.value(for: field) }
                throw JSError.type("Expected a " + name)
            }
            for field in fields {
                interface.getter(field) { try readValue($0, field: field) }
            }
            if !isNavigation {
                interface.getter("serverTiming") { try self?.serverTiming(of: $0) ?? .undefined }
            }
            interface.method("toJSON", length: 0) { receiver, _ in
                let entry = try Entry.read(receiver)
                if isNavigation {
                    guard let navigation = entry.navigation else {
                        throw JSError.type("Expected a " + name)
                    }
                    guard let context else { return .undefined }
                    let result = try entry.json(in: context)
                    for field in NavigationTiming.resourceFields + NavigationTiming.navigationFields {
                        result[field] = navigation.value(for: field)
                    }
                    result["serverTiming"] = try self?.serverTiming(of: receiver)
                    return .object(result)
                }
                guard let context else { return .undefined }
                let valueFor: (String) -> JSValue
                if let resource = entry.resource {
                    valueFor = resource.value(for:)
                } else if let navigation = entry.navigation {
                    valueFor = navigation.value(for:)
                } else {
                    throw JSError.type("Expected a " + name)
                }
                let result = try entry.json(in: context)
                for field in NavigationTiming.resourceFields {
                    result[field] = valueFor(field)
                }
                result["serverTiming"] = try self?.serverTiming(of: receiver)
                return .object(result)
            }
        }
    }

    func recordResource(
        requestURL: URL,
        client: URL,
        response: Response,
        initiatorType: String,
        startTime: ContinuousClock.Instant,
        endTime: ContinuousClock.Instant,
        decodedSize: Int,
        timing: NavigationFetchTiming? = nil
    ) {
        let timing = ResourceTiming(
            requestURL: requestURL,
            client: client,
            response: response,
            initiatorType: initiatorType,
            clock: clock,
            fallbackStart: startTime,
            fallbackEnd: endTime,
            decodedSize: decodedSize,
            timingOverride: timing
        )
        recordResource(timing)
    }

    func recordResource(_ timing: ResourceTiming) {
        let entry = Entry(timing)
        guard let resourcePrototype else {
            pendingEntries.append(entry)
            return
        }
        let object = context.makeHostObject(prototype: resourcePrototype)
        object.hostState = entry
        let item: Record = (entry, object)
        // Per W3C Resource Timing §4.5, observers still receive entries even when the buffer is full.
        notifyObservers(of: entry, object: object)
        addResourceTimingEntry(item)
    }

    private var canAddResourceTimingEntry: Bool {
        resourceTimingBufferCount < Int(maxResourceTimingBufferSize)
    }

    /// W3C Resource Timing §4.5 "add a PerformanceResourceTiming entry".
    private func addResourceTimingEntry(_ record: Record) {
        if canAddResourceTimingEntry && !resourceTimingBufferFullEventPending {
            entries.append(record)
            resourceTimingBufferCount += 1
            return
        }
        resourceTimingSecondaryBuffer.append(record)
        guard !resourceTimingBufferFullEventPending else { return }
        resourceTimingBufferFullEventPending = true
        timers.queueTask(for: self) { [weak self] _ in self?.fireResourceTimingBufferFullEvent() }
    }

    /// W3C Resource Timing §4.5 "fire a buffer full event".
    private func fireResourceTimingBufferFullEvent() {
        while !resourceTimingSecondaryBuffer.isEmpty {
            let excessBefore = resourceTimingSecondaryBuffer.count
            if !canAddResourceTimingEntry, let performanceObject {
                do {
                    try events.dispatch(DOMEvent(type: "resourcetimingbufferfull"), on: performanceObject)
                } catch {
                    events.reportException(error)
                }
            }
            while !resourceTimingSecondaryBuffer.isEmpty && canAddResourceTimingEntry {
                entries.append(resourceTimingSecondaryBuffer.removeFirst())
                resourceTimingBufferCount += 1
            }
            let excessAfter = resourceTimingSecondaryBuffer.count
            if excessBefore <= excessAfter {
                resourceTimingSecondaryBuffer.removeAll()
                break
            }
        }
        resourceTimingBufferFullEventPending = false
    }

    func recordNavigation(_ timing: NavigationTiming) {
        guard let navigationPrototype else {
            if pendingNavigation == nil { pendingNavigation = timing }
            return
        }
        guard entries.first?.value.navigation == nil else { return }
        let entry = Entry(timing)
        let object = context.makeHostObject(prototype: navigationPrototype)
        object.hostState = entry
        entries.insert((entry, object), at: 0)
    }

    /// The entry is readable during parsing. HTML queues it for observers
    /// only when the document has finished loading.
    func queueNavigationEntry() {
        guard interfacesInstalled else {
            pendingNavigationQueued = true
            return
        }
        guard let record = entries.first, record.value.kind == .navigation else { return }
        notifyObservers(of: record.value, object: record.object)
    }

    var needsPresentationTiming: Bool {
        awaitsContentfulPaint || reportsLargestPaint || !measuredEvents.isEmpty
    }

    /// W3C Paint Timing: the first frame that shows anything, and the first
    /// that shows text or an image of this document. Embedded documents
    /// report their own content.
    func didPresent(_ result: LayoutResult, content: () -> [ContentRegion]) {
        reportEvents(presentedAt: clock.currentTime)
        if reportsLargestPaint { recordLargestPaint(in: content()) }
        guard awaitsContentfulPaint, isWindow else { return }
        let painted = result.displayList.paintedContent
        guard !painted.isEmpty else { return }
        let time = clock.currentTime
        if awaitsFirstPaint {
            awaitsFirstPaint = false
            let entry = Entry(.paint, name: "first-paint", start: time)
            if let paintPrototype {
                record(entry, prototype: paintPrototype)
            } else {
                pendingEntries.append(entry)
            }
        }
        let embedded = result.embeddedDisplayLists.reduce(0) { $0 + $1.paintedContent.contentCount }
        guard painted.contentCount > embedded else { return }
        awaitsContentfulPaint = false
        let entry = Entry(.paint, name: "first-contentful-paint", start: time)
        if let paintPrototype {
            record(entry, prototype: paintPrototype)
        } else {
            pendingEntries.append(entry)
        }
    }

    /// W3C Largest Contentful Paint §4. Each element counts once per content, when it first shows.
    private func recordLargestPaint(in regions: [ContentRegion]) {
        guard isWindow else { return }
        var candidate: ContentRegion?
        for region in regions {
            let content = (region.imageSource ?? "") as NSString
            guard shownContent.object(forKey: region.node) != content else { continue }
            shownContent.setObject(content, forKey: region.node)
            if region.area > candidate?.area ?? largestPaint { candidate = region }
        }
        guard let candidate else { return }
        largestPaint = candidate.area
        let time = clock.currentTime
        let url = candidate.imageSource.map { resolveURL($0) ?? $0 } ?? ""
        let load =
            entries.last { $0.value.kind == .resource && $0.value.matches(url) }?.value
            ?? pendingEntries.last { $0.kind == .resource && $0.matches(url) }
        let entry = Entry(
            .largestContentfulPaint,
            name: "",
            start: time,
            members: [
                "renderTime": .number(time),
                "loadTime": .number(
                    candidate.imageSource == nil ? 0 : load.map { $0.start + $0.duration } ?? time
                ),
                "size": .number(candidate.area.rounded()),
                "id": .string(candidate.node["id"] ?? ""),
                "url": .string(url),
            ],
            node: candidate.node
        )
        if let largestPaintPrototype {
            recordForObservers(entry, prototype: largestPaintPrototype)
        } else {
            pendingEntries.append(entry)
        }
    }

    /// Input and scrolling change what the page shows, so later content is not part of loading it.
    func endContentfulPaints() { reportsLargestPaint = false }

    /// W3C Event Timing §3.4. Returns the step to run after the event's listeners.
    func measureDispatch(of event: DOMEvent, to target: Node) -> (() -> Void)? {
        let type = event.type
        guard isWindow, let count = eventCounts[type] else { return nil }
        eventCounts[type] = count + 1
        let interaction: Int
        switch type {
        case "pointerdown",
            "keydown" where event.keyboard?.isRepeat != true:
            interactionCount += 1
            interaction = interactionCount
            endContentfulPaints()
        case "keydown", "keyup", "pointerup", "click":
            interaction = interactionCount
        default:
            interaction = 0
        }
        let begun = clock.currentTime
        let start = min(begun, clock.timestamp(at: event.created))
        let cancelable = event.cancelable
        return { [weak self, weak target] in
            guard let self else { return }
            measuredEvents.append(
                MeasuredEvent(
                    type: type,
                    start: start,
                    processingStart: begun,
                    processingEnd: clock.currentTime,
                    cancelable: cancelable,
                    interaction: interaction,
                    target: target
                )
            )
            guard measuredEvents.count == 1 else { return }
            // Default actions can still change the document after the listeners.
            timers.queueTask(for: self) { [weak self] _ in
                guard let self, !awaitsPresentation() else { return }
                reportEvents(presentedAt: nil)
            }
        }
    }

    /// An event that changed nothing visible ends when its listeners do.
    private func reportEvents(presentedAt time: Double?) {
        guard isWindow, !measuredEvents.isEmpty else { return }
        let events = measuredEvents
        measuredEvents = []
        for event in events {
            func entry(_ kind: Kind) -> Entry {
                // §3.2 limits the resolution of a duration to 8 milliseconds.
                let duration = max(0, (time ?? event.processingEnd) - event.start)
                return Entry(
                    kind,
                    name: event.type,
                    start: event.start,
                    duration: (duration / 8).rounded() * 8,
                    members: [
                        "processingStart": .number(event.processingStart),
                        "processingEnd": .number(event.processingEnd),
                        "cancelable": .boolean(event.cancelable),
                        "interactionId": .number(Double(event.interaction)),
                    ],
                    node: event.target
                )
            }
            let ev = entry(.event)
            if let eventPrototype {
                recordForObservers(ev, prototype: eventPrototype)
            } else {
                pendingEntries.append(ev)
            }
            if !hasFirstInput, event.interaction > 0 {
                hasFirstInput = true
                let fi = entry(.firstInput)
                if let eventPrototype {
                    recordForObservers(fi, prototype: eventPrototype)
                } else {
                    pendingEntries.append(fi)
                }
            }
        }
    }

    private func recordForObservers(_ entry: Entry, prototype: JSObject) {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = entry
        if entry.kind != .event || entry.duration >= Self.defaultDurationThreshold {
            if observerBuffers[entry.kind, default: []].count < entry.kind.observerBufferSize ?? .max {
                observerBuffers[entry.kind, default: []].append((entry, object))
            } else {
                droppedEntries[entry.kind, default: 0] += 1
            }
        }
        notifyObservers(of: entry, object: object)
    }

    private func installMembers(
        _ interfaceName: String,
        kinds: [Kind],
        members: [String],
        node: String
    ) -> JSObject {
        context.makeLazyHostInterface(interfaceName, inheriting: entryPrototype) { interface in
            func read(_ receiver: JSValue) throws -> Entry {
                let entry = try Entry.read(receiver)
                guard kinds.contains(entry.kind) else { throw JSError.type("Expected a " + interfaceName) }
                return entry
            }
            for member in members {
                interface.getter(member) { try read($0).members[member] ?? .undefined }
            }
            interface.getter(node) { [weak events] receiver in
                guard let node = try read(receiver).node, node.root(composed: true) === node.nodeDocument
                else { return .null }
                return events?.wrapNode(node) ?? .null
            }
        }
    }

    private func installEventCounts() -> JSObject {
        func timeline(_ receiver: JSValue) throws -> PerformanceTimeline {
            guard case .object(let object) = receiver, let state = object.hostState as? EventCounts,
                let timeline = state.timeline
            else { throw JSError.type("Expected an EventCounts") }
            return timeline
        }
        let prototype = context.makeLazyHostInterface("EventCounts") { [weak context] interface in
            interface.getter("size") { .number(Double(try timeline($0).eventCounts.count)) }
            interface.method("get", length: 1) { receiver, arguments in
                let timeline = try timeline(receiver)
                return timeline.eventCounts[try timeline.name(arguments)].map { .number(Double($0)) }
                    ?? .undefined
            }
            interface.method("has", length: 1) { receiver, arguments in
                let timeline = try timeline(receiver)
                return .boolean(timeline.eventCounts[try timeline.name(arguments)] != nil)
            }
            context?.installPairIteration("EventCounts", on: interface, require: timeline) {
                timeline,
                index in
                guard Self.measuredEventTypes.indices.contains(index) else { return nil }
                let type = Self.measuredEventTypes[index]
                return (type, .number(Double(timeline.eventCounts[type] ?? 0)))
            }
        }
        eventCountsPrototype = prototype
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = EventCounts(self)
        return object
    }

    private final class EventCounts {
        weak var timeline: PerformanceTimeline?
        init(_ timeline: PerformanceTimeline) { self.timeline = timeline }
    }

    /// HTML records the initial state at the time origin, then every change.
    func recordVisibility(hidden: Bool, at time: Double? = nil) {
        guard isWindow else { return }
        let state = hidden ? "hidden" : "visible"
        let entry = Entry(.visibilityState, name: state, start: time ?? clock.currentTime)
        guard let visibilityPrototype else {
            pendingEntries.append(entry)
            return
        }
        record(entry, prototype: visibilityPrototype)
    }

    private func record(_ entry: Entry, prototype: JSObject) {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = entry
        entries.append((entry, object))
        notifyObservers(of: entry, object: object)
    }

    private static func installDetail(_ interface: JSHostInterface, kind: Kind, detail: JSHostSlot) {
        interface.getter("detail") { [detail] receiver in
            guard try Entry.read(receiver).kind == kind, case .object(let object) = receiver else {
                throw JSError.type("Expected a matching PerformanceEntry")
            }
            return detail[object] ?? .null
        }
    }

    private lazy var markPrototype: JSObject = {
        let mark = context.makeLazyHostInterface("PerformanceMark", length: 1, inheriting: entryPrototype) {
            [weak self] object, arguments in
            try self?.initializeMark(object, arguments)
        }
        Self.installDetail(mark, kind: .mark, detail: detail)
        return mark.prototype
    }()

    private func installPerformance(inheriting target: JSObject) {
        performanceConstructorPrototype = context.makeLazyHostInterface("Performance", inheriting: target) {
            interface in
            let performance = context.makeHostObject(prototype: interface.prototype)
            performance.hostState = performanceTarget
            performanceObject = performance

            let checked = { [weak self, weak performance] (receiver: JSValue) throws -> PerformanceTimeline in
                guard let self, case .object(let object) = receiver, object === performance else {
                    throw JSError.type("Expected a Performance receiver")
                }
                return self
            }
            interface.getter("timeOrigin") { .number(try checked($0).clock.timeOrigin) }
            if isWindow {
                let timing = installLegacyTiming()
                interface.getter("timing") { receiver in
                    _ = try checked(receiver)
                    return .object(timing)
                }
                let navigation = installLegacyNavigation()
                interface.getter("navigation") { receiver in
                    _ = try checked(receiver)
                    return .object(navigation)
                }
                let counts = installEventCounts()
                interface.getter("eventCounts") { receiver in
                    _ = try checked(receiver)
                    return .object(counts)
                }
                interface.getter("interactionCount") {
                    .number(Double(try checked($0).interactionCount))
                }
            }
            interface.method("now", length: 0) { receiver, _ in
                .number(try checked(receiver).clock.currentTime)
            }
            interface.method("toJSON", length: 0) { receiver, _ in
                let timeline = try checked(receiver)
                let result = try timeline.context.makeObject()
                result["timeOrigin"] = .number(timeline.clock.timeOrigin)
                return .object(result)
            }
            interface.method("mark", length: 1) { receiver, arguments in
                let timeline = try checked(receiver)
                let object = timeline.context.makeHostObject(prototype: timeline.markPrototype)
                try timeline.initializeMark(object, arguments)
                return try timeline.record(object)
            }
            interface.method("measure", length: 1) { receiver, arguments in
                try checked(receiver).measure(arguments)
            }
            installQueries(on: interface) { try checked($0).entries }
            for (method, kind) in [("clearMarks", Kind.mark), ("clearMeasures", Kind.measure)] {
                interface.method(method, length: 0) { receiver, arguments in
                    let timeline = try checked(receiver)
                    let name = try timeline.optionalString(arguments, at: 0)
                    timeline.entries.removeAll { $0.value.kind == kind && $0.value.matches(name) }
                    return .undefined
                }
            }
            interface.method("clearResourceTimings", length: 0) { receiver, _ in
                let timeline = try checked(receiver)
                timeline.entries.removeAll { $0.value.kind == .resource }
                timeline.resourceTimingBufferCount = 0
                return .undefined
            }
            interface.method("setResourceTimingBufferSize", length: 1) { receiver, arguments in
                let timeline = try checked(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("Expected a buffer size")
                }
                timeline.maxResourceTimingBufferSize = UInt32(bitPattern: try timeline.context.int32(first))
                return .undefined
            }
            interface.accessor(
                "onresourcetimingbufferfull",
                get: { receiver in
                    let timeline = try checked(receiver)
                    return timeline.events.listeners.handler(
                        "resourcetimingbufferfull",
                        on: timeline.performanceTarget
                    )
                },
                set: { receiver, value in
                    let timeline = try checked(receiver)
                    timeline.events.listeners.setHandler(
                        "resourcetimingbufferfull",
                        on: timeline.performanceTarget,
                        to: value
                    )
                }
            )
        }
    }

    /// Navigation Timing §7, which it keeps for compatibility.
    private func installLegacyNavigation() -> JSObject {
        if let legacyNavigationObject { return legacyNavigationObject }
        let prototype = context.makeLazyHostInterface("PerformanceNavigation") { interface in
            func timeline(_ receiver: JSValue) throws -> PerformanceTimeline {
                guard case .object(let object) = receiver,
                    let state = object.hostState as? LegacyNavigation,
                    let timeline = state.timeline
                else { throw JSError.type("Expected a PerformanceNavigation") }
                return timeline
            }
            interface.defineConstants([
                ("TYPE_NAVIGATE", .number(0)), ("TYPE_RELOAD", .number(1)),
                ("TYPE_BACK_FORWARD", .number(2)), ("TYPE_RESERVED", .number(255)),
            ])
            let fields: [(String, (NavigationTiming?) -> Double)] = [
                ("type", { $0?.legacyType ?? 0 }), ("redirectCount", { $0?.redirectCount ?? 0 }),
            ]
            for (name, read) in fields {
                interface.getter(name) { .number(read(try timeline($0).navigation)) }
            }
            interface.method("toJSON", length: 0) { receiver, _ in
                let source = try timeline(receiver)
                let result = try source.context.makeObject()
                for (name, read) in fields { result[name] = .number(read(source.navigation)) }
                return .object(result)
            }
        }
        legacyNavigationPrototype = prototype
        let object = context.makeHostObject(prototype: prototype)
        let state = LegacyNavigation()
        state.timeline = self
        object.hostState = state
        legacyNavigationObject = object
        return object
    }

    private var navigation: NavigationTiming? {
        entries.first { $0.value.navigation != nil }?.value.navigation
    }

    private func installLegacyTiming() -> JSObject {
        if let legacyTimingObject { return legacyTimingObject }
        let prototype = context.makeLazyHostInterface("PerformanceTiming") { interface in
            func timeline(_ receiver: JSValue) throws -> PerformanceTimeline {
                guard case .object(let object) = receiver,
                    let state = object.hostState as? LegacyTiming,
                    let timeline = state.timeline
                else {
                    throw JSError.type("Expected a PerformanceTiming")
                }
                return timeline
            }
            for field in NavigationTiming.legacyFields {
                interface.getter(field) { receiver in
                    .number(try timeline(receiver).legacyTimingValue(for: field))
                }
            }
            interface.method("toJSON", length: 0) { receiver, _ in
                let source = try timeline(receiver)
                let result = try source.context.makeObject()
                for field in NavigationTiming.legacyFields {
                    result[field] = .number(source.legacyTimingValue(for: field))
                }
                return .object(result)
            }
        }
        legacyTimingPrototype = prototype
        let object = context.makeHostObject(prototype: prototype)
        let state = LegacyTiming()
        state.timeline = self
        object.hostState = state
        legacyTimingObject = object
        return object
    }

    private func legacyTimingValue(for field: String) -> Double {
        guard let navigation else {
            return field == "navigationStart" ? clock.timeOrigin : 0
        }
        return navigation.legacyValue(for: field, timeOrigin: clock.timeOrigin)
    }

    private func record(_ object: JSObject) throws -> JSValue {
        let entry = try Entry.read(.object(object))
        entries.append((entry, object))
        notifyObservers(of: entry, object: object)
        return .object(object)
    }

    private func installQueries(
        on interface: JSHostInterface,
        entries: @escaping (JSValue) throws -> [Record]
    ) {
        interface.method("getEntries", length: 0) { [weak self] receiver, _ in
            try self?.query(entries(receiver)) ?? .undefined
        }
        interface.method("getEntriesByType", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let type = try name(arguments)
            return try query(entries(receiver), type: type)
        }
        interface.method("getEntriesByName", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let entryName = try name(arguments)
            let type = try optionalString(arguments, at: 1)
            return try query(entries(receiver), name: entryName, type: type)
        }
    }

    private func query(_ records: [Record], name: String? = nil, type: String? = nil) throws -> JSValue {
        let matches = records.filter {
            (type == nil || type == $0.value.kind.rawValue) && $0.value.matches(name)
        }
        let ordered = matches.sorted { $0.value.start < $1.value.start }
        return try context.makeArray(ordered.map { .object($0.object) })
    }

    private func name(_ arguments: [JSValue]) throws -> String {
        guard let first = arguments.first else { throw JSError.type("A name is required") }
        return try context.string(first)
    }

    private func optionalString(_ arguments: [JSValue], at index: Int) throws -> String? {
        guard arguments.indices.contains(index) else { return nil }
        if case .undefined = arguments[index] { return nil }
        return try context.string(arguments[index])
    }

    private static let timingNames = Set(NavigationTiming.legacyFields)

    private func member(_ name: String, in options: JSValue) throws -> JSValue? {
        let value = try context.property(name, of: options)
        if case .undefined = value { return nil }
        return value
    }

    private func finite(_ value: JSValue) throws -> Double {
        let number = try context.number(value)
        guard number.isFinite else { throw JSError.type("Expected a finite timestamp") }
        return number
    }

    private func clone(_ value: JSValue?) throws -> JSValue {
        guard let value else { return .null }
        do {
            return try context.withStructuredClone(
                value,
                transfer: .sequence(.undefined),
                accept: context.reconstructStructuredClone
            )
        } catch is JSStructuredCloneError {
            throw JSHostException("DataCloneError", "Unable to clone timing detail")
        }
    }

    private func initializeMark(_ object: JSObject, _ arguments: [JSValue]) throws {
        let name = try name(arguments)
        let options = arguments.dropFirst().first ?? .undefined
        let metadata: JSValue?
        let start: Double
        switch options {
        case .undefined, .null:
            metadata = nil
            start = clock.currentTime
        case .object:
            metadata = try member("detail", in: options)
            start = try member("startTime", in: options).map(finite) ?? clock.currentTime
        default: throw JSError.type("Expected PerformanceMarkOptions")
        }
        if isWindow && Self.timingNames.contains(name) {
            throw JSHostException("SyntaxError", "Reserved timing name")
        }
        guard start >= 0 else { throw JSError.type("Negative startTime") }
        detail[object] = try clone(metadata)
        object.hostState = Entry(.mark, name: name, start: start)
    }

    private enum Boundary {
        case name(String)
        case time(Double)
    }

    private func boundary(_ value: JSValue) throws -> Boundary {
        if case .number = value { return .time(try finite(value)) }
        return .name(try context.string(value))
    }

    private func resolve(_ boundary: Boundary) throws -> Double {
        switch boundary {
        case .time(let time):
            guard time >= 0 else { throw JSError.type("Negative timestamp") }
            return time
        case .name(let name):
            if Self.timingNames.contains(name) {
                guard isWindow else { throw JSError.type("No navigation timing in workers") }
                if name == "navigationStart" { return 0 }
                if let timing = entries.first?.value.navigation,
                    case .number(let time) = timing.value(for: name),
                    time > 0
                {
                    return time
                }
                throw JSHostException("InvalidAccessError", "Unavailable navigation timing")
            }
            guard let mark = entries.last(where: { $0.value.kind == .mark && $0.value.matches(name) }) else {
                throw JSHostException("SyntaxError", "No matching performance mark")
            }
            return mark.value.start
        }
    }

    private func measure(_ arguments: [JSValue]) throws -> JSValue {
        let name = try name(arguments)
        let options = arguments.dropFirst().first ?? .undefined
        var metadata: JSValue?
        var duration: Double?
        var end: Boundary?
        var start: Boundary?
        var hasOptions = false
        switch options {
        case .undefined, .null: break
        case .object:
            // Dictionary members are read in Web IDL order before resolving names.
            metadata = try member("detail", in: options)
            duration = try member("duration", in: options).map(finite)
            end = try member("end", in: options).map(boundary)
            start = try member("start", in: options).map(boundary)
            hasOptions = metadata != nil || duration != nil || end != nil || start != nil
        default: start = .name(try context.string(options))
        }
        let endMark = try optionalString(arguments, at: 2)
        if hasOptions {
            guard endMark == nil, start != nil || end != nil,
                start == nil || duration == nil || end == nil
            else { throw JSError.type("Invalid performance measure options") }
        }

        // User Timing resolves the end first. A derived start or duration may be negative.
        let endTime: Double
        if let boundary = endMark.map(Boundary.name) ?? end {
            endTime = try resolve(boundary)
        } else if let start, let duration {
            endTime = try resolve(start) + resolve(.time(duration))
        } else {
            endTime = clock.currentTime
        }
        let startTime: Double
        if let start {
            startTime = try resolve(start)
        } else if let duration {
            startTime = try endTime - resolve(.time(duration))
        } else {
            startTime = 0
        }

        let object = context.makeHostObject(prototype: measurePrototype)
        detail[object] = try clone(metadata)
        object.hostState = Entry(.measure, name: name, start: startTime, duration: endTime - startTime)
        return try record(object)
    }
}
