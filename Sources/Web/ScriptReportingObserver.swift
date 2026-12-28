import DOM
import Foundation
import JavaScript

/// Per-realm W3C Reporting API v1 queue, buffer, and observer host bindings.
/// Exposed in both Window and DedicatedWorker realms.
final class ReportingQueue {
    enum FieldValue: Sendable, Equatable {
        case string(String)
        case number(Double)
        case null

        var jsValue: JSValue {
            switch self {
            case .string(let value): .string(value)
            case .number(let value): .number(value)
            case .null: .null
            }
        }
    }

    struct ReportData: Sendable {
        let type: String
        let url: String
        let body: [(String, FieldValue)]?
    }

    private final class ReportBodyState {
        let fields: [(String, FieldValue)]

        init(_ fields: [(String, FieldValue)]) {
            self.fields = fields
        }

        func toJSON(in context: JSContext) throws -> JSObject {
            let result = try context.makeObject()
            for (name, value) in fields {
                result[name] = value.jsValue
            }
            return result
        }

        func value(of name: String) -> JSValue? {
            fields.first { $0.0 == name }?.1.jsValue
        }

        static func read(_ receiver: JSValue) throws -> ReportBodyState {
            guard case .object(let object) = receiver, let state = object.hostState as? ReportBodyState
            else {
                throw JSError.type("Expected a ReportBody")
            }
            return state
        }
    }

    private final class ReportState {
        let type: String
        let url: String
        let body: ReportBodyState?

        init(type: String, url: String, body: ReportBodyState?) {
            self.type = type
            self.url = url
            self.body = body
        }

        static func read(_ receiver: JSValue) throws -> ReportState {
            guard case .object(let object) = receiver, let state = object.hostState as? ReportState else {
                throw JSError.type("Expected a Report")
            }
            return state
        }
    }

    private final class Observer {
        let types: Set<String>?
        var buffered: Bool
        var records: [JSObject] = []

        init(types: Set<String>?, buffered: Bool) {
            self.types = types
            self.buffered = buffered
        }

        func matches(_ type: String) -> Bool {
            guard let types else { return true }
            return types.contains(type)
        }

        func takeRecords() -> [JSObject] {
            defer { records = [] }
            return records
        }
    }

    // W3C Reporting API §2.3: keep at most 100 buffered reports per report type.
    private static let maxBufferedReportsPerType = 100

    private weak var context: JSContext?
    private weak var events: EventInterfaces?
    private weak var timers: ScriptTimers?
    private let reportBodySlot = JSHostSlot("body")
    private let observerCallbackSlot = JSHostSlot("callback")
    private var reportBodyPrototype: JSObject?
    private var violationBodyPrototype: JSObject?
    private var reportPrototype: JSObject?
    private var reportingObserverPrototype: JSObject?
    private var observers: [(object: JSObject, state: Observer)] = []
    private var bufferedReports: [String: [ReportData]] = [:]
    private var insertionOrder: [ReportData] = []
    private var deliveryScheduled = false
    private var documentRef: Node.DocumentRef?
    /// The document whose violations these are, or nil in a worker.
    var document: Node? {
        get { documentRef?.node }
        set { documentRef = newValue?.makeDocumentRef() }
    }
    /// The HTTP status of that document's response.
    var documentStatus = 0

    /// CSP §5.3, in the order of its interface definition.
    private static let violationFields = [
        "documentURL", "referrer", "blockedURL", "effectiveDirective", "originalPolicy", "sourceFile",
        "sample", "disposition", "statusCode", "lineNumber", "columnNumber",
    ]

    init(context: JSContext, events: EventInterfaces, timers: ScriptTimers) {
        self.context = context
        self.events = events
        self.timers = timers
        context.defineLazyGlobals(schema: LazyWebAPIs.reporting.schema) { [weak self, weak context] index in
            guard let self, let context else { return }
            self.ensureInterfaces(in: context)
            let name = LazyWebAPIs.reporting[index]
            let prototype: JSObject? =
                switch name {
                case "ReportBody": self.reportBodyPrototype
                case "CSPViolationReportBody": self.violationBodyPrototype
                case "Report": self.reportPrototype
                case "ReportingObserver": self.reportingObserverPrototype
                default: nil
                }
            if let prototype { context.exposeLazyGlobal(name, for: prototype) }
        }
    }

    private func ensureInterfaces(in context: JSContext) {
        if reportPrototype != nil { return }
        let reportBody = context.makeLazyHostInterface("ReportBody") { [weak context] interface in
            interface.method("toJSON", length: 0) { receiver, _ in
                let state = try ReportBodyState.read(receiver)
                guard let context else { return .undefined }
                return .object(try state.toJSON(in: context))
            }
        }
        reportBodyPrototype = reportBody
        violationBodyPrototype = context.makeLazyHostInterface(
            "CSPViolationReportBody",
            inheriting: reportBody
        ) { interface in
            for name in Self.violationFields {
                interface.getter(name) { receiver in
                    guard let value = try ReportBodyState.read(receiver).value(of: name) else {
                        throw JSError.type("Expected a CSPViolationReportBody")
                    }
                    return value
                }
            }
        }
        reportPrototype = context.makeLazyHostInterface("Report") {
            [weak context, reportBodySlot] interface in
            interface.getter("type") { .string(try ReportState.read($0).type) }
            interface.getter("url") { .string(try ReportState.read($0).url) }
            interface.getter("body") { receiver in
                _ = try ReportState.read(receiver)
                guard case .object(let object) = receiver else { return .null }
                return reportBodySlot[object] ?? .null
            }
            interface.method("toJSON", length: 0) { receiver, _ in
                let state = try ReportState.read(receiver)
                guard let context else { return .undefined }
                let result = try context.makeObject()
                result["type"] = .string(state.type)
                result["url"] = .string(state.url)
                if let body = state.body {
                    result["body"] = .object(try body.toJSON(in: context))
                } else {
                    result["body"] = .null
                }
                return .object(result)
            }
        }
        installReportingObserver(in: context)
    }

    private func installReportingObserver(in context: JSContext) {
        let interface = context.makeLazyHostInterface("ReportingObserver", length: 1) {
            [weak context, observerCallbackSlot] object, arguments in
            guard let context else { throw JSError.host("Context closed") }
            guard let callback = arguments.first, callback.isCallable else {
                throw JSError.type("Expected a ReportingObserver callback")
            }
            let options = arguments.dropFirst().first ?? .undefined
            let (types, buffered) = try Self.parseOptions(options, in: context)
            observerCallbackSlot[object] = callback
            object.hostState = Observer(types: types, buffered: buffered)
        }
        reportingObserverPrototype = interface.prototype
        func requireObserver(_ receiver: JSValue) throws -> (JSObject, Observer) {
            guard case .object(let object) = receiver, let state = object.hostState as? Observer else {
                throw JSError.type("Expected a ReportingObserver")
            }
            return (object, state)
        }
        interface.method("observe", length: 0) { [weak self] receiver, _ in
            let (object, state) = try requireObserver(receiver)
            self?.observe(object: object, state: state)
            return .undefined
        }
        interface.method("disconnect", length: 0) { [weak self] receiver, _ in
            let (_, state) = try requireObserver(receiver)
            self?.observers.removeAll { $0.state === state }
            return .undefined
        }
        interface.method("takeRecords", length: 0) { [weak context] receiver, _ in
            let (_, state) = try requireObserver(receiver)
            return try context?.makeArray(state.takeRecords().map { .object($0) }) ?? .undefined
        }
    }

    private static func parseOptions(_ options: JSValue, in context: JSContext) throws -> (Set<String>?, Bool)
    {
        switch options {
        case .undefined, .null:
            return (nil, false)
        case .object:
            // WebIDL dictionary members are read in lexicographical order.
            let rawBuffered = try context.property("buffered", of: options)
            let buffered = rawBuffered.isTruthy
            let rawTypes = try context.property("types", of: options)
            let types: Set<String>?
            switch rawTypes {
            case .undefined:
                types = nil
            case .object:
                let list = try context.iterate(rawTypes).map { try context.string($0) }
                // W3C Reporting API v1 §4.2: an empty types list observes all report types.
                types = list.isEmpty ? nil : Set(list)
            default:
                throw JSError.type("Expected a sequence of report types")
            }
            return (types, buffered)
        default:
            throw JSError.type("Expected ReportingObserverOptions")
        }
    }

    private func observe(object: JSObject, state: Observer) {
        if !observers.contains(where: { $0.state === state }) {
            observers.append((object, state))
        }
        guard state.buffered else { return }
        state.buffered = false
        guard let context else { return }
        var added = false
        for data in insertionOrder where state.matches(data.type) {
            state.records.append(makeReportObject(for: data, in: context))
            added = true
        }
        if added { scheduleDelivery() }
    }

    func close() {
        timers?.cancelTasks(for: self)
        for (_, state) in observers { state.records.removeAll() }
        observers.removeAll()
        bufferedReports.removeAll()
        insertionOrder.removeAll()
        deliveryScheduled = false
    }

    func record(type: String, url: String, body: [(String, FieldValue)]?) {
        let data = ReportData(type: type, url: url, body: body)
        var typeBuffer = bufferedReports[type, default: []]
        typeBuffer.append(data)
        if typeBuffer.count > Self.maxBufferedReportsPerType {
            let overflow = typeBuffer.count - Self.maxBufferedReportsPerType
            typeBuffer.removeFirst(overflow)
            var removed = 0
            insertionOrder.removeAll { item in
                guard removed < overflow, item.type == type else { return false }
                removed += 1
                return true
            }
        }
        bufferedReports[type] = typeBuffer
        insertionOrder.append(data)

        guard let context else { return }
        var delivered = false
        for (_, state) in observers where state.matches(type) {
            state.records.append(makeReportObject(for: data, in: context))
            delivered = true
        }
        if delivered { scheduleDelivery() }
    }

    func recordCSPViolation(
        documentURL: String,
        referrer: String?,
        blockedURL: String?,
        effectiveDirective: String,
        originalPolicy: String,
        sourceFile: String? = nil,
        sample: String? = nil,
        disposition: String = "enforce",
        statusCode: Int = 0,
        lineNumber: Int? = nil,
        columnNumber: Int? = nil,
        element: Node? = nil
    ) {
        let documentURL = CSPViolation.stripped(documentURL)
        let blockedURL = blockedURL.map(CSPViolation.stripped)
        let sourceFile = sourceFile.map(CSPViolation.stripped)
        let statusCode = statusCode == 0 ? documentStatus : statusCode
        let violation = CSPViolation(
            documentURL: documentURL,
            referrer: referrer ?? "",
            blockedURL: blockedURL ?? "",
            effectiveDirective: effectiveDirective,
            originalPolicy: originalPolicy,
            sourceFile: sourceFile ?? "",
            sample: sample ?? "",
            disposition: disposition,
            statusCode: statusCode,
            lineNumber: lineNumber ?? 0,
            columnNumber: columnNumber ?? 0
        )
        // CSP §5.5. An element outside the document leaves the event to the document itself.
        timers?.queueTask(for: self) { [weak self, weak element] _ in
            guard let self, let events else { return }
            let connected = element.flatMap { $0.root(composed: true) === self.document ? $0 : nil }
            try events.dispatchViolation(violation, on: connected ?? document)
        }
        let fields: [(String, FieldValue)] = [
            ("documentURL", .string(documentURL)),
            ("referrer", referrer.map(FieldValue.string) ?? .null),
            ("blockedURL", blockedURL.map(FieldValue.string) ?? .null),
            ("effectiveDirective", .string(effectiveDirective)),
            ("originalPolicy", .string(originalPolicy)),
            ("sourceFile", sourceFile.map(FieldValue.string) ?? .null),
            ("sample", sample.map(FieldValue.string) ?? .null),
            ("disposition", .string(disposition)),
            ("statusCode", .number(Double(statusCode))),
            ("lineNumber", lineNumber.map { .number(Double($0)) } ?? .null),
            ("columnNumber", columnNumber.map { .number(Double($0)) } ?? .null),
        ]
        record(type: "csp-violation", url: documentURL, body: fields)
    }

    private func makeReportObject(for data: ReportData, in context: JSContext) -> JSObject {
        ensureInterfaces(in: context)
        guard let reportPrototype, let violationBodyPrototype, let reportBodyPrototype else {
            preconditionFailure("ReportingQueue interfaces missing")
        }
        let bodyState: ReportBodyState?
        let bodyObject: JSObject?
        if let fields = data.body {
            let state = ReportBodyState(fields)
            let object = context.makeHostObject(
                prototype: data.type == "csp-violation" ? violationBodyPrototype : reportBodyPrototype
            )
            object.hostState = state
            bodyState = state
            bodyObject = object
        } else {
            bodyState = nil
            bodyObject = nil
        }
        let reportObject = context.makeHostObject(prototype: reportPrototype)
        reportObject.hostState = ReportState(type: data.type, url: data.url, body: bodyState)
        if let bodyObject {
            reportBodySlot[reportObject] = .object(bodyObject)
        } else {
            reportBodySlot[reportObject] = .null
        }
        return reportObject
    }

    private func scheduleDelivery() {
        guard !deliveryScheduled, let timers else { return }
        deliveryScheduled = true
        timers.queueTask(for: self) { [weak self] _ in self?.deliverObservers() }
    }

    private func deliverObservers() {
        deliveryScheduled = false
        guard let context, let events else { return }
        // Snapshot registrations so an earlier callback can disconnect a later observer.
        for (object, state) in observers {
            guard observers.contains(where: { $0.state === state }),
                !state.records.isEmpty,
                let callback = observerCallbackSlot[object]
            else { continue }
            let batch = state.takeRecords()
            do {
                let list = try context.makeArray(batch.map { .object($0) })
                try events.invoke(
                    context.callback(from: callback),
                    this: .object(object),
                    arguments: [list, .object(object)]
                )
            } catch {
                events.reportException(error)
            }
            events.afterCallback()
        }
    }
}
