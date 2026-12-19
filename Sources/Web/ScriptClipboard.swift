import DOM
import Foundation
import JavaScript
import Synchronization

/// W3C Clipboard API: `ClipboardItem`, `Clipboard` (`navigator.clipboard`),
/// and `ClipboardChangeEvent`. All interfaces are `[SecureContext, Exposed=Window]`.
enum ScriptClipboard {
    private static let supportedStandardTypes: Set<String> = [
        "text/plain",
        "text/html",
        "image/png",
        "image/svg+xml",
    ]

    private static let presentationStyles: Set<String> = [
        "unspecified",
        "inline",
        "attachment",
    ]

    /// W3C Clipboard API §6.2 `ClipboardItem.supports(type)`.
    static func supports(_ type: String) -> Bool {
        if supportedStandardTypes.contains(type) { return true }
        guard type.hasPrefix("web ") else { return false }
        let rest = String(type.dropFirst(4))
        return isValidMIMEEssence(rest)
    }

    private static func isValidMIMEEssence(_ value: String) -> Bool {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        return parts[0].utf8.allSatisfy(isHTTPTokenByte) && parts[1].utf8.allSatisfy(isHTTPTokenByte)
    }

    private static func isHTTPTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A,
            0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, 0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:
            true
        default:
            false
        }
    }

    /// Holds one ClipboardItem's representation map and metadata while exposing
    /// stored JS values (Blobs, strings or Promises) to the cycle collector.
    final class ItemState: JSReferenceHolder {
        let entries: [(type: String, value: JSValue)]
        let presentationStyle: String

        init(entries: [(type: String, value: JSValue)], presentationStyle: String) {
            self.entries = entries
            self.presentationStyle = presentationStyle
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            for entry in entries { graph.visit(entry.value) }
        }
    }

    private final class PromiseHolder: JSReferenceHolder {
        let promise: JSHostPromise
        init(_ promise: JSHostPromise) { self.promise = promise }
        func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(promise.value) }
    }

    /// EventTarget backing `navigator.clipboard` and owning its backend observer lifetime.
    private final class ClipboardState: ScriptEventTarget {
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners
        let backend: ClipboardBackend
        private var delivery: ChangeDelivery?

        init(events: EventInterfaces, backend: ClipboardBackend) {
            self.listeners = events.listeners.forSingleTarget()
            self.backend = backend
        }

        deinit { stopObserving() }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            listeners.visitReferences(&graph)
        }

        func installObserver(delivery: ChangeDelivery) {
            self.delivery = delivery
            let id = backend.addChangeObserver { [weak delivery] notice in
                delivery?.receive(notice)
            }
            delivery.setObserverID(id)
        }

        func stopObserving() {
            guard let id = delivery?.takeObserverID() else { return }
            backend.removeChangeObserver(id)
        }
    }

    /// Bridges `ClipboardBackend`'s `@Sendable` observer callbacks onto the document task queue.
    private final class ChangeDelivery: @unchecked Sendable {
        private struct PendingState {
            var notices: [ClipboardChangeNotice] = []
            var scheduled = false
            var observerID: UUID?
        }

        private let pending = Mutex(PendingState())
        private weak var bridge: ScriptBridge?
        private weak var clipboardObject: JSObject?
        private weak var changeEventPrototype: JSObject?
        private let typesSlot: JSHostSlot
        private let changeIdSlot: JSHostSlot
        private let freeze: () throws -> JSCallback

        init(
            bridge: ScriptBridge,
            clipboardObject: JSObject,
            changeEventPrototype: JSObject,
            typesSlot: JSHostSlot,
            changeIdSlot: JSHostSlot,
            freeze: @escaping () throws -> JSCallback
        ) {
            self.bridge = bridge
            self.clipboardObject = clipboardObject
            self.changeEventPrototype = changeEventPrototype
            self.typesSlot = typesSlot
            self.changeIdSlot = changeIdSlot
            self.freeze = freeze
        }

        func setObserverID(_ id: UUID) {
            pending.withLock { $0.observerID = id }
        }

        func takeObserverID() -> UUID? {
            pending.withLock { state in
                let old = state.observerID
                state.observerID = nil
                state.notices.removeAll()
                state.scheduled = false
                return old
            }
        }

        func receive(_ notice: ClipboardChangeNotice) {
            let shouldSchedule = pending.withLock { state -> Bool in
                guard state.observerID != nil else { return false }
                state.notices.append(notice)
                if state.scheduled { return false }
                state.scheduled = true
                return true
            }
            if shouldSchedule {
                schedule()
            }
        }

        private func schedule() {
            guard let bridge, !bridge.isClosed, let clipboardObject else { return }
            bridge.timers.queueTask(for: clipboardObject) { [weak self] _ in
                self?.deliver()
            }
        }

        private func deliver() {
            let notices = pending.withLock { state -> [ClipboardChangeNotice] in
                let batch = state.notices
                state.notices.removeAll(keepingCapacity: true)
                state.scheduled = false
                return batch
            }
            guard let bridge, !bridge.isClosed,
                let clipboardObject,
                let changeEventPrototype
            else { return }
            for notice in notices {
                guard !bridge.isClosed,
                    bridge.windowDocument.window.active === bridge.windowDocument,
                    !bridge.documentHidden
                else { continue }
                let event = DOMEvent(type: "clipboardchange", bubbles: false, cancelable: false)
                do {
                    try bridge.events.dispatch(
                        event,
                        on: clipboardObject,
                        prototype: changeEventPrototype
                    ) { object in
                        let freezeFunction = try self.freeze()
                        let typesArray = try bridge.context.makeArray(notice.types.map(JSValue.string))
                        self.typesSlot[object] = try bridge.context.invoke(
                            freezeFunction,
                            arguments: [typesArray]
                        )
                        self.changeIdSlot[object] = .string(notice.changeId)
                    }
                } catch {
                    bridge.reportException(error)
                }
            }
        }
    }

    /// Coordinates async resolution of all representations in `clipboard.write(items)`.
    private final class WriteOperation: JSReferenceHolder {
        private weak var bridge: ScriptBridge?
        private let promise: JSHostPromise
        private let itemCount: Int
        private var records: [ClipboardRecord]
        private var representations: [[ClipboardRepresentation?]]
        private var remaining: Int
        private var settled = false

        init(bridge: ScriptBridge, promise: JSHostPromise, items: [ItemState]) {
            self.bridge = bridge
            self.promise = promise
            self.itemCount = items.count
            self.records = items.map {
                ClipboardRecord(representations: [], presentationStyle: $0.presentationStyle)
            }
            self.representations = items.map { Array(repeating: nil, count: $0.entries.count) }
            self.remaining = items.reduce(0) { $0 + $1.entries.count }
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(promise.value)
        }

        func start(items: [ItemState]) throws {
            guard let bridge else { return }
            let context = bridge.context
            guard remaining > 0 else {
                bridge.clipboard.write([])
                try context.resolve(promise, with: .undefined)
                return
            }
            for (itemIndex, item) in items.enumerated() {
                for (entryIndex, entry) in item.entries.enumerated() {
                    let expectedType = entry.type
                    try context.observePromise(entry.value, retaining: self) { [weak self] outcome in
                        guard let self, !self.settled, let bridge = self.bridge else { return }
                        switch outcome {
                        case .failure(let error):
                            self.settled = true
                            try bridge.context.reject(self.promise, because: error)
                        case .success(let resolved):
                            do {
                                var data: Data
                                if case .object(let obj) = resolved,
                                    let blob = obj.hostState as? ScriptBlob
                                {
                                    let blobEssence =
                                        blob.type.split(separator: ";", maxSplits: 1)
                                        .first.map { String($0).trimmingCharacters(in: .whitespaces) }
                                        ?? ""
                                    let expectedEssence =
                                        expectedType.hasPrefix("web ")
                                        ? String(expectedType.dropFirst(4))
                                        : expectedType
                                    if !blobEssence.isEmpty
                                        && blobEssence.lowercased() != expectedEssence.lowercased()
                                        && blob.type.lowercased() != expectedType.lowercased()
                                    {
                                        throw JSHostException(
                                            "DataError",
                                            "Blob type '\(blob.type)' does not match ClipboardItem type '\(expectedType)'"
                                        )
                                    }
                                    data = blob.bytes
                                } else {
                                    let text = try bridge.context.string(resolved)
                                    data = Data(text.utf8)
                                }
                                if expectedType == "image/png" {
                                    guard let clean = ClipboardSanitizer.reencodePNG(data) else {
                                        throw JSHostException("DataError", "Invalid PNG image data")
                                    }
                                    data = clean
                                } else if expectedType == "image/svg+xml" {
                                    let clean = ClipboardSanitizer.sanitizeSVG(data)
                                    guard !clean.isEmpty else {
                                        throw JSHostException("DataError", "Invalid SVG image data")
                                    }
                                    data = clean
                                }
                                self.representations[itemIndex][entryIndex] = ClipboardRepresentation(
                                    type: expectedType,
                                    data: data
                                )
                                self.remaining -= 1
                                if self.remaining == 0 {
                                    self.settled = true
                                    for i in 0..<self.itemCount {
                                        self.records[i].representations =
                                            self.representations[i].compactMap { $0 }
                                    }
                                    bridge.clipboard.write(self.records)
                                    try bridge.context.resolve(self.promise, with: .undefined)
                                }
                            } catch {
                                self.settled = true
                                try bridge.context.reject(self.promise, because: error)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func checkAccess(in bridge: ScriptBridge, feature: String) throws {
        guard bridge.windowDocument.window.active === bridge.windowDocument,
            !bridge.documentHidden
        else {
            throw JSHostException("NotAllowedError", "Document is not focused")
        }
        let policyAllows =
            bridge.policy.network?.clientHints.policy?.allowsFeature(feature) ?? true
        guard policyAllows else {
            throw JSHostException(
                "NotAllowedError",
                "Clipboard access blocked by Permissions Policy"
            )
        }
        guard bridge.windowDocument.activation.isActive(at: bridge.timers.now()) else {
            throw JSHostException(
                "NotAllowedError",
                "Clipboard access requires transient user activation"
            )
        }
    }

    static func install(in bridge: ScriptBridge) -> JSObject {
        let context = bridge.context
        let freeze = context.objectFreeze()

        // MARK: - ClipboardItem

        let typesCache = JSHostSlot("types")
        let itemInterface = context.installHostInterface("ClipboardItem", length: 1) {
            [weak context] object, arguments in
            guard let context else { throw JSError.host("Realm closed") }
            guard let first = arguments.first, case .object(let record) = first else {
                throw JSError.type("ClipboardItem requires an items dictionary")
            }
            var entries: [(type: String, value: JSValue)] = []
            try context.forEachRecordEntry(record, validatingKey: { _ in }) { key, value in
                entries.append((key, value))
            }
            guard !entries.isEmpty else {
                throw JSError.type("ClipboardItem requires at least one representation")
            }
            var style = "unspecified"
            if let options = arguments.dropFirst().first {
                switch options {
                case .undefined, .null: break
                case .object:
                    let value = try context.property("presentationStyle", of: options)
                    if case .undefined = value {
                        break
                    }
                    let parsed = try context.string(value)
                    guard presentationStyles.contains(parsed) else {
                        throw JSError.type("Invalid ClipboardItem presentationStyle '\(parsed)'")
                    }
                    style = parsed
                default:
                    throw JSError.type("Invalid ClipboardItemOptions")
                }
            }
            object.hostState = ItemState(entries: entries, presentationStyle: style)
        }
        let itemPrototype = itemInterface.prototype

        func requireItem(_ receiver: JSValue) throws -> (JSObject, ItemState) {
            guard case .object(let object) = receiver, let state = object.hostState as? ItemState else {
                throw JSError.type("Expected a ClipboardItem")
            }
            return (object, state)
        }

        itemInterface.getter("presentationStyle") { .string(try requireItem($0).1.presentationStyle) }

        itemInterface.getter("types") { [weak context] receiver in
            let (object, state) = try requireItem(receiver)
            if let cached = typesCache[object] { return cached }
            guard let context else { throw JSError.host("Realm closed") }
            let array = try context.makeArray(state.entries.map { .string($0.type) })
            let frozen = try context.invoke(freeze.get(), arguments: [array])
            typesCache[object] = frozen
            return frozen
        }

        itemInterface.method("getType", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let context = bridge.context
            let promise = try context.makePromise()
            do {
                let (_, state) = try requireItem(receiver)
                guard let arg = arguments.first else {
                    throw JSError.type("getType requires a MIME type")
                }
                let requested = try context.string(arg)
                guard let entry = state.entries.first(where: { $0.type == requested }) else {
                    throw JSHostException(
                        "NotFoundError",
                        "The type '\(requested)' was not found in ClipboardItem"
                    )
                }
                let holder = PromiseHolder(promise)
                let blobPrototype = bridge.fetches.bodyPrototypes?.blob
                try context.observePromise(entry.value, retaining: holder) {
                    [weak context, weak blobPrototype, weak holder] outcome in
                    guard let context, let holder else { return }
                    switch outcome {
                    case .failure(let error):
                        try context.reject(holder.promise, because: error)
                    case .success(let resolved):
                        if case .object(let obj) = resolved, obj.hostState is ScriptBlob {
                            try context.resolve(holder.promise, with: resolved)
                        } else {
                            do {
                                let text = try context.string(resolved)
                                guard let blobPrototype else {
                                    throw JSError.host("Blob prototype unavailable")
                                }
                                let blob = ScriptBlob.value(
                                    bytes: Data(text.utf8),
                                    type: requested,
                                    prototype: blobPrototype,
                                    in: context
                                )
                                try context.resolve(holder.promise, with: blob)
                            } catch {
                                try context.reject(holder.promise, because: error)
                            }
                        }
                    }
                }
            } catch {
                try context.reject(promise, because: error)
            }
            return promise.value
        }

        if case .object(let constructor) = itemPrototype["constructor"] {
            constructor["supports"] = .object(
                context.makeHostFunction("supports", length: 1) { [weak context] arguments in
                    guard let context, let arg = arguments.first else {
                        throw JSError.type("ClipboardItem.supports requires a type")
                    }
                    return .boolean(Self.supports(try context.string(arg)))
                }
            )
        }

        // MARK: - ClipboardChangeEvent

        let changeTypesSlot = JSHostSlot("types")
        let changeIdSlot = JSHostSlot("changeId")
        let changeEventInterface = context.installHostInterface(
            "ClipboardChangeEvent",
            length: 0,
            inheriting: bridge.events.eventPrototype
        ) { [weak bridge] object, arguments in
            guard let bridge else { throw JSError.host("Realm closed") }
            let context = bridge.context
            let options = arguments.first ?? .undefined
            _ = try bridge.events.initializeConstructedEvent(
                object,
                arguments: [.string("clipboardchange"), options]
            )
            var typeValues: [JSValue] = []
            var changeId = ""
            if case .object = options {
                let rawTypes = try context.property("types", of: options)
                if case .undefined = rawTypes {
                    // default []
                } else {
                    let iterable = try context.forEachIterable(rawTypes) { value in
                        typeValues.append(.string(try context.string(value)))
                    }
                    guard iterable else {
                        throw JSError.type("ClipboardChangeEventInit.types must be iterable")
                    }
                }
                let rawChangeId = try context.property("changeId", of: options)
                if case .undefined = rawChangeId {
                    // default ""
                } else {
                    changeId = try context.string(rawChangeId)
                }
            }
            let freezeFunction = try freeze.get()
            let typesArray = try context.makeArray(typeValues)
            changeTypesSlot[object] = try context.invoke(freezeFunction, arguments: [typesArray])
            changeIdSlot[object] = .string(changeId)
        }
        let changeEventPrototype = changeEventInterface.prototype

        changeEventInterface.getter("types") { [changeTypesSlot] receiver in
            guard case .object(let object) = receiver, let value = changeTypesSlot[object] else {
                throw JSError.type("Expected a ClipboardChangeEvent")
            }
            return value
        }

        changeEventInterface.getter("changeId") { [changeIdSlot] receiver in
            guard case .object(let object) = receiver, let value = changeIdSlot[object] else {
                throw JSError.type("Expected a ClipboardChangeEvent")
            }
            return value
        }

        // MARK: - Clipboard

        var instance: JSObject!
        _ = context.installHostInterface(
            "Clipboard",
            inheriting: bridge.events.targetPrototype
        ) { interface in
            let clipboardObject = context.makeHostObject(prototype: interface.prototype)
            let state = ClipboardState(events: bridge.events, backend: bridge.clipboard)
            clipboardObject.hostState = state
            instance = clipboardObject

            let delivery = ChangeDelivery(
                bridge: bridge,
                clipboardObject: clipboardObject,
                changeEventPrototype: changeEventPrototype,
                typesSlot: changeTypesSlot,
                changeIdSlot: changeIdSlot,
                freeze: { try freeze.get() }
            )
            state.installObserver(delivery: delivery)
            bridge.timers.onCancelAll { [weak state] in state?.stopObserving() }

            func requireClipboard(_ receiver: JSValue) throws {
                guard case .object(let object) = receiver, object === clipboardObject else {
                    throw JSError.type("Expected a Clipboard receiver")
                }
            }

            interface.accessor(
                "onclipboardchange",
                get: { [weak state] receiver in
                    try requireClipboard(receiver)
                    guard let state else { return .null }
                    return state.listeners.handler("clipboardchange", on: state.target)
                },
                set: { [weak state] receiver, value in
                    try requireClipboard(receiver)
                    guard let state else { return }
                    state.listeners.setHandler("clipboardchange", on: state.target, to: value)
                }
            )

            interface.method("writeText", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let context = bridge.context
                let promise = try context.makePromise()
                do {
                    try requireClipboard(receiver)
                    guard let arg = arguments.first else {
                        throw JSError.type("writeText requires a string argument")
                    }
                    let text = try context.string(arg)
                    try Self.checkAccess(in: bridge, feature: "clipboard-write")
                    bridge.clipboard.writeText(text)
                    try context.resolve(promise, with: .undefined)
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            interface.method("readText", length: 0) { [weak bridge] receiver, _ in
                guard let bridge else { return .undefined }
                let context = bridge.context
                let promise = try context.makePromise()
                do {
                    try requireClipboard(receiver)
                    try Self.checkAccess(in: bridge, feature: "clipboard-read")
                    let text = bridge.clipboard.readText()
                    try context.resolve(promise, with: .string(text))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            interface.method("write", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let context = bridge.context
                let promise = try context.makePromise()
                do {
                    try requireClipboard(receiver)
                    guard let arg = arguments.first else {
                        throw JSError.type("write requires a sequence of ClipboardItem")
                    }
                    var items: [ItemState] = []
                    let iterable = try context.forEachIterable(arg) { element in
                        guard case .object(let obj) = element, let state = obj.hostState as? ItemState
                        else {
                            throw JSError.type("Expected ClipboardItem in clipboard.write sequence")
                        }
                        items.append(state)
                    }
                    guard iterable else {
                        throw JSError.type("Expected an iterable of ClipboardItem")
                    }
                    try Self.checkAccess(in: bridge, feature: "clipboard-write")
                    for item in items {
                        for entry in item.entries {
                            guard Self.supports(entry.type) else {
                                throw JSHostException(
                                    "NotAllowedError",
                                    "Type '\(entry.type)' is not supported on clipboard write"
                                )
                            }
                        }
                    }
                    let operation = WriteOperation(bridge: bridge, promise: promise, items: items)
                    try operation.start(items: items)
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            interface.method("read", length: 0) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let context = bridge.context
                let promise = try context.makePromise()
                do {
                    try requireClipboard(receiver)
                    var unsanitizedFormats = Set<String>()
                    if let options = arguments.first {
                        switch options {
                        case .undefined, .null: break
                        case .object:
                            let unsanitized = try context.property("unsanitized", of: options)
                            if case .undefined = unsanitized {
                                break
                            }
                            let iterable = try context.forEachIterable(unsanitized) { value in
                                unsanitizedFormats.insert(try context.string(value))
                            }
                            guard iterable else {
                                throw JSError.type("ClipboardUnsanitizedFormats.unsanitized must be iterable")
                            }
                        default:
                            throw JSError.type("Invalid ClipboardUnsanitizedFormats")
                        }
                    }
                    try Self.checkAccess(in: bridge, feature: "clipboard-read")
                    let records = bridge.clipboard.read()
                    guard let blobPrototype = bridge.fetches.bodyPrototypes?.blob else {
                        throw JSError.host("Blob prototype unavailable")
                    }
                    var resultItems: [JSValue] = []
                    for record in records {
                        let entries: [(type: String, value: JSValue)] = record.representations.compactMap {
                            guard Self.supports($0.type) else { return nil }
                            let data: Data
                            switch $0.type {
                            case "text/html":
                                data =
                                    unsanitizedFormats.contains("text/html")
                                    ? $0.data
                                    : ClipboardSanitizer.sanitizeHTML($0.data)
                            case "image/svg+xml":
                                data =
                                    unsanitizedFormats.contains("image/svg+xml")
                                    ? $0.data
                                    : ClipboardSanitizer.sanitizeSVG($0.data)
                            default:
                                data = $0.data
                            }
                            let blob = ScriptBlob.value(
                                bytes: data,
                                type: $0.type,
                                prototype: blobPrototype,
                                in: context
                            )
                            return ($0.type, blob)
                        }
                        guard !entries.isEmpty else { continue }
                        let itemObject = context.makeHostObject(prototype: itemPrototype)
                        itemObject.hostState = ItemState(
                            entries: entries,
                            presentationStyle: record.presentationStyle
                        )
                        resultItems.append(.object(itemObject))
                    }
                    let array = try context.makeArray(resultItems)
                    try context.resolve(promise, with: array)
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }
        }

        return instance
    }
}
