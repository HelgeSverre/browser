import DOM
import Foundation
import JavaScript
import Layout

/// Registration order and threshold history are local to one observer.
private final class IntersectionObserver {
    struct Target {
        let node: Node
        var index = -1
        var intersecting = false
    }

    let callback: JSCallback
    let root: JSValue
    let margin: IntersectionMargin
    let scrollMargin: IntersectionMargin
    let thresholds: [Double]
    let frozenThresholds: JSValue
    let order: Int
    var targets: [Target] = []
    var records: [IntersectionSample] = []

    init(_ arguments: [JSValue], bridge: ScriptBridge, order: Int, freeze: JSCallback) throws {
        let context = bridge.context
        self.order = order
        callback = try context.callback(from: arguments.first ?? .undefined)
        let options = arguments.dropFirst().first ?? .undefined
        func option(_ name: String, default fallback: JSValue) throws -> JSValue {
            switch options {
            case .undefined, .null: return fallback
            case .object:
                let value = try context.property(name, of: options)
                if case .undefined = value { return fallback }
                return value
            default: throw JSError.type("Expected IntersectionObserverInit")
            }
        }

        root = try option("root", default: .null)
        switch root {
        case .null: break
        default:
            let node = try bridge.wrappedNode(from: root)
            guard node.isElement || node.tag == "#document" else {
                throw JSError.type("Expected an Element or Document root")
            }
            guard node === bridge.document else {
                throw JSHostException("NotSupportedError", "Only viewport roots are supported")
            }
        }
        margin = try IntersectionMargin(context.string(option("rootMargin", default: .string("0px"))))
        scrollMargin = try IntersectionMargin(
            context.string(option("scrollMargin", default: .string("0px")))
        )
        guard scrollMargin.isZero else {
            throw JSHostException("NotSupportedError", "Nonzero scroll margins are unsupported")
        }

        let threshold = try option("threshold", default: .number(0))
        let values: [JSValue]
        if case .object = threshold {
            values = try context.iterate(threshold)
        } else {
            values = [threshold]
        }
        var sorted = try values.map { value in
            let number = try context.number(value)
            guard number.isFinite else { throw JSError.type("Expected a finite threshold") }
            guard (0...1).contains(number) else { throw JSError.range("Threshold outside [0, 1]") }
            return number
        }
        if sorted.isEmpty { sorted.append(0) }
        sorted.sort()
        thresholds = sorted
        frozenThresholds = try context.invoke(
            freeze,
            arguments: [context.makeArray(sorted.map(JSValue.number))]
        )
    }

    static func from(_ receiver: JSValue) throws -> IntersectionObserver {
        guard case .object(let object) = receiver, let state = object.hostState as? IntersectionObserver
        else {
            throw JSError.type("Expected an IntersectionObserver")
        }
        return state
    }

    // Index of the first threshold strictly greater than the ratio.
    func thresholdIndex(_ ratio: Double) -> Int {
        var low = 0
        var high = thresholds.count
        while low < high {
            let mid = (low + high) / 2
            if thresholds[mid] > ratio { high = mid } else { low = mid + 1 }
        }
        return low
    }
}

/// A single document task delivers all observations collected by completed paints.
final class IntersectionObservers {
    private weak var bridge: ScriptBridge?
    private let entryPrototype: JSObject
    private let rectPrototype: JSObject
    private var nextOrder = 0
    private var active: [ObjectIdentifier: JSObject] = [:]
    private var targetCount = 0
    private var queuedCount = 0
    private var overflow = false
    private(set) var deadline: ContinuousClock.Instant?
    var wake: AsyncStream<Void>.Continuation?
    var hasTargets: Bool { targetCount > 0 }

    init(bridge: ScriptBridge) {
        self.bridge = bridge
        let context = bridge.context
        entryPrototype = context.installHostInterface("IntersectionObserverEntry")
        rectPrototype = context.installHostInterface("DOMRectReadOnly")
        let freeze = Result {
            let object = context.globalObject["Object"] ?? .undefined
            return try context.callback(from: context.property("freeze", of: object))
        }
        let interface = context.installHostInterface("IntersectionObserver", length: 1) {
            [weak self, weak bridge] object, arguments in
            guard let self, let bridge else { throw JSError.host("Observer realm is unavailable") }
            object.hostState = try IntersectionObserver(
                arguments,
                bridge: bridge,
                order: nextOrder,
                freeze: freeze.get()
            )
            nextOrder += 1
        }
        interface.getter("root") { try IntersectionObserver.from($0).root }
        interface.getter("rootMargin") { .string(try IntersectionObserver.from($0).margin.description) }
        interface.getter("scrollMargin") {
            .string(try IntersectionObserver.from($0).scrollMargin.description)
        }
        interface.getter("thresholds") { try IntersectionObserver.from($0).frozenThresholds }
        for method in ["observe", "unobserve", "disconnect", "takeRecords"] {
            let usesTarget = method == "observe" || method == "unobserve"
            interface.method(method, length: usesTarget ? 1 : 0) { [weak self] receiver, arguments in
                let observer = try IntersectionObserver.from(receiver)
                guard let self, let bridge = self.bridge, case .object(let object) = receiver else {
                    return .undefined
                }
                defer { self.releaseIfIdle(observer, object: object) }
                if method == "takeRecords" { return try takeRecords(observer, in: bridge) }
                if method == "disconnect" {
                    targetCount -= observer.targets.count
                    observer.targets.removeAll()
                } else {
                    let target = try bridge.wrappedElement(from: arguments.first ?? .undefined)
                    let index = observer.targets.firstIndex { $0.node === target }
                    if method == "observe", index == nil {
                        guard targetCount < 16_384 else {
                            throw JSError.budgetExceeded("Too many observed targets")
                        }
                        observer.targets.append(.init(node: target))
                        targetCount += 1
                        active[ObjectIdentifier(object)] = object
                        bridge.needsLayout = true
                    } else if method == "unobserve", let index {
                        observer.targets.remove(at: index)
                        targetCount -= 1
                    }
                }
                return .undefined
            }
        }
    }

    private func releaseIfIdle(_ observer: IntersectionObserver, object: JSObject) {
        if observer.targets.isEmpty && observer.records.isEmpty {
            active[ObjectIdentifier(object)] = nil
        }
    }

    func close() {
        active.removeAll()
        targetCount = 0
        deadline = nil
        wake = nil
    }

    // Never enter the JavaScript realm from layout.
    func update(viewport: CGSize, layout: LayoutResult) {
        guard hasTargets, let bridge else { return }
        let now = bridge.timers.now()
        let time = bridge.animationFrames.timestamp(at: now)
        for object in active.values {
            guard let observer = object.hostState as? IntersectionObserver else { continue }
            let root = observer.margin.bounds(in: viewport)
            for index in observer.targets.indices {
                let target = observer.targets[index]
                let sample = IntersectionSample(target: target.node, time: time, root: root, layout: layout)
                let bucket = observer.thresholdIndex(sample.ratio)
                guard target.index != bucket || target.intersecting != sample.intersects else { continue }
                guard queuedCount < 16_384 else {
                    overflow = true
                    return
                }
                observer.targets[index].index = bucket
                observer.targets[index].intersecting = sample.intersects
                observer.records.append(sample)
                queuedCount += 1
                if deadline == nil {
                    deadline = now
                    wake?.yield()
                }
            }
        }
    }

    func deliver() {
        guard let bridge else { return }
        deadline = nil
        if overflow {
            overflow = false
            bridge.reportException(JSError.budgetExceeded("Too many intersection records"))
        }
        let batch = active.values.compactMap { object -> (JSObject, IntersectionObserver)? in
            guard let observer = object.hostState as? IntersectionObserver, !observer.records.isEmpty else {
                return nil
            }
            return (object, observer)
        }.sorted { $0.1.order < $1.1.order }
        for (object, observer) in batch where !observer.records.isEmpty {
            if bridge.context.interruptionRequested {
                deadline = bridge.timers.now()
                return
            }
            do {
                let entries = try takeRecords(observer, in: bridge)
                try bridge.context.invoke(
                    observer.callback,
                    this: .object(object),
                    arguments: [entries, .object(object)]
                )
            } catch {
                bridge.reportException(error)
            }
            releaseIfIdle(observer, object: object)
            bridge.checkpoint()
        }
    }

    private func takeRecords(_ observer: IntersectionObserver, in bridge: ScriptBridge) throws -> JSValue {
        let samples = observer.records
        observer.records.removeAll()
        queuedCount -= samples.count
        return try bridge.context.makeArray(samples.map { entry($0, in: bridge) })
    }

    private func entry(_ sample: IntersectionSample, in bridge: ScriptBridge) -> JSValue {
        func rectangle(_ frame: CGRect) -> JSValue {
            let rect = bridge.context.makeHostObject(prototype: rectPrototype)
            for (key, value) in [
                ("x", frame.origin.x), ("y", frame.origin.y), ("width", frame.width),
                ("height", frame.height),
                ("top", frame.minY), ("right", frame.maxX), ("bottom", frame.maxY), ("left", frame.minX),
            ] {
                rect.defineConstant(key, value: .number(value))
            }
            return .object(rect)
        }
        let record = bridge.context.makeHostObject(prototype: entryPrototype)
        record.defineConstant("time", value: .number(sample.time))
        record.defineConstant("target", value: bridge.wrap(sample.target))
        record.defineConstant("rootBounds", value: rectangle(sample.root))
        record.defineConstant("boundingClientRect", value: rectangle(sample.bounds))
        record.defineConstant("intersectionRect", value: rectangle(sample.intersection))
        record.defineConstant("isIntersecting", value: .boolean(sample.intersects))
        record.defineConstant("intersectionRatio", value: .number(sample.ratio))
        return .object(record)
    }
}
