import DOM
import Foundation
import JavaScript
import Layout

private enum ObservedBox: String {
    case content = "content-box"
    case border = "border-box"
    case devicePixels = "device-pixel-content-box"

    init(options: JSValue, in context: JSContext) throws {
        switch options {
        case .null, .undefined: self = .content
        case .object:
            let box = try context.property("box", of: options)
            if case .undefined = box {
                self = .content
                return
            }
            guard let value = Self(rawValue: try context.string(box)) else {
                throw JSError.type("Unknown ResizeObserver box")
            }
            self = value
        default: throw JSError.type("Expected ResizeObserverOptions")
        }
    }

    func size(of measurement: ResizeBox) -> CGSize {
        switch self {
        case .content: measurement.content
        case .border: measurement.border
        case .devicePixels: measurement.devicePixels
        }
    }
}

private final class ResizeObserver {
    struct Target {
        let node: Node
        let box: ObservedBox
        var reported: CGSize?
        var pending: (measurement: ResizeBox, depth: Int)?

        var depth: Int {
            var depth = 0
            var current: Node? = node
            while let element = current {
                if element.isElement { depth += 1 }
                current =
                    element.parent ?? (element.shadowOptions == nil ? nil : element.documentFragmentHost)
            }
            return depth
        }
    }

    let callback: JSCallback
    let order: Int
    var targets: [Target] = []

    init(callback: JSCallback, order: Int) {
        self.callback = callback
        self.order = order
    }
}

/// Sample immutable box sizes at presentation. Only the document task can enter script.
final class ResizeObservers {
    private weak var bridge: ScriptBridge?
    private let entryPrototype: JSObject
    private let sizePrototype: JSObject
    private let freeze: Result<JSCallback, Error>
    private var nextOrder = 0
    private var active: [Int: JSObject] = [:]
    private var targetCount = 0
    private var deferredUntil: ContinuousClock.Instant?
    private(set) var deadline: ContinuousClock.Instant?
    var wake: AsyncStream<Void>.Continuation?
    var invalidated = false
    var hasTargets: Bool { targetCount > 0 }

    init(bridge: ScriptBridge) {
        self.bridge = bridge
        let context = bridge.context
        entryPrototype = context.installHostInterface("ResizeObserverEntry")
        sizePrototype = context.installHostInterface("ResizeObserverSize")
        freeze = Result {
            let object = context.globalObject["Object"] ?? .undefined
            return try context.callback(from: context.property("freeze", of: object))
        }
        let interface = context.installHostInterface("ResizeObserver", length: 1) {
            [weak self, weak context] object, arguments in
            guard let self, let context else { throw JSError.host("Observer realm is unavailable") }
            let callback = try context.callback(from: arguments.first ?? .undefined)
            object.hostState = ResizeObserver(callback: callback, order: nextOrder)
            nextOrder += 1
        }
        for method in ["observe", "unobserve", "disconnect"] {
            interface.method(method, length: method == "disconnect" ? 0 : 1) {
                [weak self] receiver, arguments in
                guard case .object(let object) = receiver,
                    let observer = object.hostState as? ResizeObserver
                else { throw JSError.type("Expected a ResizeObserver") }
                guard let self, let bridge = self.bridge else { return .undefined }
                if method == "disconnect" {
                    targetCount -= observer.targets.count
                    observer.targets.removeAll()
                } else {
                    let target = try bridge.wrappedElement(from: arguments.first ?? .undefined)
                    // Options getters may themselves change registrations.
                    let box =
                        method == "observe"
                        ? try ObservedBox(
                            options: arguments.dropFirst().first ?? .undefined,
                            in: bridge.context
                        )
                        : nil
                    if let index = observer.targets.firstIndex(where: { $0.node === target }) {
                        if observer.targets[index].box == box { return .undefined }
                        observer.targets.remove(at: index)
                        targetCount -= 1
                    }
                    if let box {
                        guard targetCount < 16_384 else {
                            throw JSError.budgetExceeded("Too many observed targets")
                        }
                        observer.targets.append(.init(node: target, box: box))
                        targetCount += 1
                        active[observer.order] = object
                        bridge.clientGeometry?.resizeObservers = self
                        bridge.needsLayout = true
                    }
                }
                if observer.targets.isEmpty { active[observer.order] = nil }
                if !hasTargets {
                    deferredUntil = nil
                    deadline = nil
                    bridge.clientGeometry?.resizeObservers = nil
                }
                return .undefined
            }
        }
    }

    func close() {
        bridge?.clientGeometry?.resizeObservers = nil
        active.removeAll()
        targetCount = 0
        deferredUntil = nil
        deadline = nil
        wake = nil
    }

    private var targets: Set<ObjectIdentifier> {
        var ids = Set<ObjectIdentifier>()
        for object in active.values {
            guard let observer = object.hostState as? ResizeObserver else { continue }
            for target in observer.targets { ids.insert(ObjectIdentifier(target.node)) }
        }
        return ids
    }

    func presented(_ layout: LayoutEngine) {
        guard hasTargets, let bridge else { return }
        if !gather(layout.resizeBoxes(for: targets), after: 0).active {
            deferredUntil = nil
            deadline = nil
        } else if deadline == nil {
            let now = bridge.timers.now()
            deadline = max(deferredUntil ?? now, now)
            wake?.yield()
        }
    }

    private func gather(_ boxes: [ObjectIdentifier: ResizeBox], after depth: Int)
        -> (active: Bool, skipped: Bool)
    {
        var found = false
        var skipped = false
        for object in active.values {
            guard let observer = object.hostState as? ResizeObserver else { continue }
            for index in observer.targets.indices {
                observer.targets[index].pending = nil
                let target = observer.targets[index]
                let measurement = boxes[ObjectIdentifier(target.node)] ?? .empty
                guard target.box.size(of: measurement) != target.reported else { continue }
                let targetDepth = target.depth
                if targetDepth > depth {
                    observer.targets[index].pending = (measurement, targetDepth)
                    found = true
                } else {
                    skipped = true
                }
            }
        }
        return (found, skipped)
    }

    func deliver() throws {
        guard let bridge, let geometry = bridge.clientGeometry else { return }
        deadline = nil
        deferredUntil = nil
        var skipped = false
        // Every successive broadcast must start deeper in the tree. Shallower
        // changes remain unreported until the next rendering opportunity.
        while hasTargets {
            invalidated = false
            var shallowest = Int.max
            for order in active.keys.sorted() {
                guard let object = active[order], let observer = object.hostState as? ResizeObserver else {
                    continue
                }
                if bridge.context.interruptionRequested {
                    deadline = bridge.timers.now()
                    return
                }
                var entries: [JSValue] = []
                for index in observer.targets.indices {
                    guard let pending = observer.targets[index].pending else { continue }
                    if bridge.context.interruptionRequested {
                        throw JSError.budgetExceeded("Resize delivery interrupted")
                    }
                    let target = observer.targets[index]
                    entries.append(try entry(target.node, pending.measurement, in: bridge))
                    observer.targets[index].reported = target.box.size(of: pending.measurement)
                    observer.targets[index].pending = nil
                    shallowest = min(shallowest, pending.depth)
                }
                guard !entries.isEmpty else { continue }
                do {
                    try bridge.context.invoke(
                        observer.callback,
                        this: .object(object),
                        arguments: [bridge.context.makeArray(entries), .object(object)]
                    )
                } catch {
                    bridge.reportException(error)
                }
                bridge.checkpoint()
            }
            guard invalidated, hasTargets else { break }
            let next = gather(geometry.resizeBoxes(for: targets), after: shallowest)
            skipped = next.skipped
            if !next.active { break }
        }
        if skipped {
            let message = "ResizeObserver loop completed with undelivered notifications."
            let info = ScriptErrorInfo(message: message, filename: "", line: 0, column: 0)
            if try bridge.events.dispatchError(info, on: bridge.window) {
                bridge.reportException(JSError.host(message))
            }
            // Repainting after this task can happen before a pending animation
            // frame. Its callbacks precede the next round of resize delivery.
            deferredUntil = bridge.animationFrames.nextDeadline
        }
    }

    private func entry(_ node: Node, _ box: ResizeBox, in bridge: ScriptBridge) throws -> JSValue {
        let context = bridge.context
        func sizes(_ value: CGSize) throws -> JSValue {
            let size = context.makeHostObject(prototype: sizePrototype)
            size.defineConstant("inlineSize", value: .number(value.width))
            size.defineConstant("blockSize", value: .number(value.height))
            return try context.invoke(freeze.get(), arguments: [context.makeArray([.object(size)])])
        }
        let entry = context.makeHostObject(prototype: entryPrototype)
        entry.defineConstant("target", value: bridge.wrap(node))
        entry.defineConstant(
            "contentRect",
            value: bridge.rectangles.rectangle(box.contentRect, readOnly: true)
        )
        entry.defineConstant("contentBoxSize", value: try sizes(box.content))
        entry.defineConstant("borderBoxSize", value: try sizes(box.border))
        entry.defineConstant("devicePixelContentBoxSize", value: try sizes(box.devicePixels))
        return .object(entry)
    }
}
