import DOM
import Foundation
import JavaScript

/// The buffer is in insertion order. Named measures resolve the last mark
/// recorded, even when explicit start times would put a different mark last.
final class PerformanceTimeline {
    private enum Kind: String { case mark, measure, navigation }

    private static let supportedEntryTypes = ["mark", "measure", "navigation", "resource"]

    private final class EntryList {
        let entries: [(value: Entry, object: JSObject)]

        init(_ entries: [(value: Entry, object: JSObject)]) {
            self.entries = entries
        }
    }

    private final class ObserverState {
        weak var object: JSObject?
        let callback: JSCallback
        let order: Int
        var entryTypes: Set<String> = []
        var records: [(value: Entry, object: JSObject)] = []

        init(object: JSObject, callback: JSCallback, order: Int) {
            self.object = object
            self.callback = callback
            self.order = order
        }
    }

    private final class Entry {
        let kind: Kind
        let name: String
        let start: Double
        private let measuredDuration: Double
        let navigation: NavigationTiming?
        var duration: Double { navigation?.duration ?? measuredDuration }

        init(_ kind: Kind, name: String, start: Double, duration: Double = 0) {
            self.kind = kind
            self.name = name
            self.start = start
            measuredDuration = duration
            navigation = nil
        }

        init(_ navigation: NavigationTiming) {
            kind = .navigation
            name = navigation.name
            start = 0
            measuredDuration = 0
            self.navigation = navigation
        }

        func json(in context: JSContext) throws -> JSObject {
            let result = try context.makeObject()
            result["name"] = .string(name)
            result["entryType"] = .string(kind.rawValue)
            result["startTime"] = .number(start)
            result["duration"] = .number(duration)
            return result
        }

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

    private let context: JSContext
    private let events: EventInterfaces
    private let clock: PerformanceClock
    private let isWindow: Bool
    private let detail = JSHostSlot("detail")
    private var entries: [(value: Entry, object: JSObject)] = []
    private let entryPrototype: JSObject
    private let measurePrototype: JSObject
    private var navigationPrototype: JSObject?
    private let entryListPrototype: JSObject
    private let observers = NSMapTable<JSObject, ObserverState>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )
    private var nextObserverOrder = 0
    private var deliveryScheduled = false

    init(context: JSContext, events: EventInterfaces, clock: PerformanceClock, isWindow: Bool) {
        self.context = context
        self.events = events
        self.clock = clock
        self.isWindow = isWindow
        entryListPrototype = Self.makeEntryListInterface(context: context)
        entryPrototype = context.installHostInterface("PerformanceEntry") { [detail] interface in
            interface.getter("name") { .string(try Entry.read($0).name) }
            interface.getter("entryType") { .string(try Entry.read($0).kind.rawValue) }
            interface.getter("startTime") { .number(try Entry.read($0).start) }
            interface.getter("duration") { .number(try Entry.read($0).duration) }
            interface.method("toJSON", length: 0) { [weak context] receiver, _ in
                let entry = try Entry.read(receiver)
                guard let context, case .object(let object) = receiver else { return .undefined }
                let result = try entry.json(in: context)
                if entry.navigation == nil { result["detail"] = detail[object] }
                return .object(result)
            }
        }
        measurePrototype = context.installHostInterface("PerformanceMeasure", inheriting: entryPrototype) {
            [detail] in
            Self.installDetail($0, kind: .measure, detail: detail)
        }
        _ = markPrototype
        if isWindow {
            let resource = installTimingInterface(
                "PerformanceResourceTiming",
                inheriting: entryPrototype,
                fields: NavigationTiming.resourceFields
            )
            navigationPrototype = installTimingInterface(
                "PerformanceNavigationTiming",
                inheriting: resource,
                fields: NavigationTiming.navigationFields
            )
        }
        installPerformance(inheriting: events.targetPrototype)
        installPerformanceObserver()
    }

    private static func makeEntryListInterface(context: JSContext) -> JSObject {
        context.installHostInterface("PerformanceObserverEntryList") { interface in
            func list(_ receiver: JSValue) throws -> EntryList {
                guard case .object(let object) = receiver, let list = object.hostState as? EntryList else {
                    throw JSError.type("Expected a PerformanceObserverEntryList")
                }
                return list
            }
            func values(_ entries: [(value: Entry, object: JSObject)]) throws -> JSValue {
                try context.makeArray(entries.map { .object($0.object) })
            }
            interface.method("getEntries", length: 0) { receiver, _ in
                try values(try list(receiver).entries)
            }
            interface.method("getEntriesByType", length: 1) { receiver, arguments in
                guard let first = arguments.first else { throw JSError.type("Missing entry type") }
                let type = try context.string(first)
                return try values(try list(receiver).entries.filter { $0.value.kind.rawValue == type })
            }
            interface.method("getEntriesByName", length: 1) { receiver, arguments in
                guard let first = arguments.first else { throw JSError.type("Missing entry name") }
                let name = try context.string(first)
                var type: String?
                if arguments.indices.contains(1) {
                    if case .undefined = arguments[1] {} else { type = try context.string(arguments[1]) }
                }
                return try values(
                    try list(receiver).entries.filter {
                        $0.value.name.utf16.elementsEqual(name.utf16)
                            && (type == nil || $0.value.kind.rawValue == type)
                    }
                )
            }
        }
    }

    private func installPerformanceObserver() {
        let interface = context.installHostInterface("PerformanceObserver", length: 1) {
            [weak self] object, arguments in
            guard let self else { throw JSError.host("PerformanceObserver realm is unavailable") }
            let callback = try self.context.callback(from: arguments.first ?? .undefined)
            let state = ObserverState(
                object: object,
                callback: callback,
                order: self.nextObserverOrder
            )
            self.nextObserverOrder += 1
            object.hostState = state
        }
        func state(_ receiver: JSValue, _ method: String) throws -> (JSObject, ObserverState) {
            guard case .object(let object) = receiver, let state = object.hostState as? ObserverState else {
                throw JSError.type("PerformanceObserver.prototype.\(method) requires a PerformanceObserver")
            }
            return (object, state)
        }
        interface.method("observe", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let (object, state) = try state(receiver, "observe")
            try self.observe(state, object: object, options: arguments.first ?? .undefined)
            return .undefined
        }
        interface.method("disconnect", length: 0) { [weak self] receiver, _ in
            let (object, state) = try state(receiver, "disconnect")
            state.entryTypes.removeAll()
            state.records.removeAll()
            self?.observers.removeObject(forKey: object)
            return .undefined
        }
        interface.method("takeRecords", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let (_, state) = try state(receiver, "takeRecords")
            let records = state.records
            state.records.removeAll()
            return try self.context.makeArray(records.map { .object($0.object) })
        }
        if case .object(let constructor) = interface.prototype["constructor"] {
            let values = Self.supportedEntryTypes.map(JSValue.string)
            let supported: JSValue
            if let array = try? context.makeArray(values),
                let freeze = try? context.objectFreeze().get()
            {
                supported = (try? context.invoke(freeze, arguments: [array])) ?? array
            } else {
                supported = .null
            }
            constructor.defineThrowingAccessor("supportedEntryTypes", getter: { supported })
        }
    }

    private func observe(_ state: ObserverState, object: JSObject, options: JSValue) throws {
        var buffered = false
        var entryTypesValue: JSValue = .undefined
        var typeValue: JSValue = .undefined
        switch options {
        case .undefined, .null:
            break
        case .object:
            buffered = try context.property("buffered", of: options).isTruthy
            entryTypesValue = try context.property("entryTypes", of: options)
            typeValue = try context.property("type", of: options)
        default:
            throw JSError.type("Expected PerformanceObserverInit")
        }

        var requested = Set<String>()
        var hasEntryTypes = false
        var hasType = false
        if case .undefined = entryTypesValue {} else {
            hasEntryTypes = true
            for value in try context.iterate(entryTypesValue) {
                let type = try context.string(value)
                guard Self.supportedEntryTypes.contains(type) else {
                    throw JSError.type("Unsupported entry type: \(type)")
                }
                requested.insert(type)
            }
            guard !requested.isEmpty else { throw JSError.type("entryTypes must not be empty") }
        }
        if case .undefined = typeValue {} else {
            hasType = true
            let type = try context.string(typeValue)
            guard Self.supportedEntryTypes.contains(type) else {
                throw JSError.type("Unsupported entry type: \(type)")
            }
            requested.insert(type)
        }
        guard !requested.isEmpty else { throw JSError.type("An entry type is required") }
        guard !(hasEntryTypes && hasType) else {
            throw JSError.type("Specify either type or entryTypes, not both")
        }

        let added = requested.subtracting(state.entryTypes)
        state.entryTypes.formUnion(requested)
        observers.setObject(state, forKey: object)
        if buffered {
            for (entry, entryObject) in entries where added.contains(entry.kind.rawValue) {
                state.records.append((entry, entryObject))
            }
            if !state.records.isEmpty { scheduleDelivery() }
        }
    }

    private func notifyObservers(of entry: Entry, object: JSObject) {
        let states = observers.objectEnumerator()?.allObjects.compactMap { $0 as? ObserverState } ?? []
        for state in states where state.entryTypes.contains(entry.kind.rawValue) {
            state.records.append((entry, object))
            scheduleDelivery()
        }
    }

    private func scheduleDelivery() {
        guard !deliveryScheduled else { return }
        deliveryScheduled = true
        do {
            try context.enqueueMicrotask { [weak self] in self?.deliverObservers() }
        } catch {
            deliveryScheduled = false
        }
    }

    private func deliverObservers() {
        deliveryScheduled = false
        let states = (observers.objectEnumerator()?.allObjects.compactMap { $0 as? ObserverState } ?? [])
            .sorted { $0.order < $1.order }
        for state in states {
            guard let object = state.object, !state.records.isEmpty else { continue }
            let records = state.records
            state.records.removeAll()
            let list = context.makeHostObject(prototype: entryListPrototype)
            list.hostState = EntryList(records)
            do {
                try events.invoke(
                    state.callback,
                    this: .object(object),
                    arguments: [.object(list), .object(object)]
                )
            } catch {
                continue
            }
        }
    }

    private func installTimingInterface(_ name: String, inheriting parent: JSObject, fields: [String])
        -> JSObject
    {
        context.installHostInterface(name, inheriting: parent) { [weak context] interface in
            func timing(_ receiver: JSValue) throws -> NavigationTiming {
                guard let timing = try Entry.read(receiver).navigation else {
                    throw JSError.type("Expected a " + name)
                }
                return timing
            }
            for field in fields {
                interface.getter(field) { try timing($0).value(for: field) }
            }
            interface.method("toJSON", length: 0) { receiver, _ in
                let navigation = try timing(receiver)
                guard let context else { return .undefined }
                let result = try Entry.read(receiver).json(in: context)
                for field in NavigationTiming.resourceFields + NavigationTiming.navigationFields {
                    result[field] = navigation.value(for: field)
                }
                return .object(result)
            }
        }
    }

    func recordNavigation(_ timing: NavigationTiming) {
        guard let navigationPrototype, entries.first?.value.navigation == nil else { return }
        let entry = Entry(timing)
        let object = context.makeHostObject(prototype: navigationPrototype)
        object.hostState = entry
        entries.insert((entry, object), at: 0)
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
        let mark = context.installHostInterface("PerformanceMark", length: 1, inheriting: entryPrototype) {
            [weak self] object, arguments in
            try self?.initializeMark(object, arguments)
        }
        Self.installDetail(mark, kind: .mark, detail: detail)
        return mark.prototype
    }()

    private func installPerformance(inheriting target: JSObject) {
        _ = context.installHostInterface("Performance", inheriting: target) { interface in
            let performance = context.makeHostObject(prototype: interface.prototype)
            performance.hostState = DOMEventTarget()
            context.globalObject.defineThrowingAccessor(
                "performance",
                getter: { .object(performance) },
                setter: { [weak context] in context?.setGlobal("performance", value: $0) }
            )

            let checked = { [weak self, weak performance] (receiver: JSValue) throws -> PerformanceTimeline in
                guard let self, case .object(let object) = receiver, object === performance else {
                    throw JSError.type("Expected a Performance receiver")
                }
                return self
            }
            interface.getter("timeOrigin") { .number(try checked($0).clock.timeOrigin) }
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
            interface.method("getEntries", length: 0) { receiver, _ in try checked(receiver).query() }
            interface.method("getEntriesByType", length: 1) { receiver, arguments in
                let timeline = try checked(receiver)
                return try timeline.query(type: timeline.name(arguments))
            }
            interface.method("getEntriesByName", length: 1) { receiver, arguments in
                let timeline = try checked(receiver)
                return try timeline.query(
                    name: timeline.name(arguments),
                    type: timeline.optionalString(arguments, at: 1)
                )
            }
            for (method, kind) in [("clearMarks", Kind.mark), ("clearMeasures", Kind.measure)] {
                interface.method(method, length: 0) { receiver, arguments in
                    let timeline = try checked(receiver)
                    let name = try timeline.optionalString(arguments, at: 0)
                    timeline.entries.removeAll { $0.value.kind == kind && $0.value.matches(name) }
                    return .undefined
                }
            }
        }
    }

    private func record(_ object: JSObject) throws -> JSValue {
        let entry = try Entry.read(.object(object))
        entries.append((entry, object))
        notifyObservers(of: entry, object: object)
        return .object(object)
    }

    private func query(name: String? = nil, type: String? = nil) throws -> JSValue {
        let matches = entries.filter {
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

    private static let timingNames: Set<String> = [
        "navigationStart", "unloadEventStart", "unloadEventEnd", "redirectStart", "redirectEnd",
        "fetchStart", "domainLookupStart", "domainLookupEnd", "connectStart", "connectEnd",
        "secureConnectionStart", "requestStart", "responseStart", "responseEnd", "domLoading",
        "domInteractive", "domContentLoadedEventStart", "domContentLoadedEventEnd", "domComplete",
        "loadEventStart", "loadEventEnd",
    ]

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
