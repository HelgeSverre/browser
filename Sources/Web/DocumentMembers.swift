import DOM
import Foundation
import JavaScript

/// A document timeline as Web Animations §4.4 defines it. A document without a window has no time.
class TimelineState: JSReferenceHolder {
    weak var bridge: ScriptBridge?
    let origin: Double

    init(bridge: ScriptBridge?, origin: Double) {
        self.bridge = bridge
        self.origin = origin
    }

    static func from(_ receiver: JSValue) throws -> TimelineState {
        guard case .object(let object) = receiver, let state = object.hostState as? TimelineState else {
            throw JSError.type("Expected an AnimationTimeline")
        }
        return state
    }

    /// The document timeline is measured in milliseconds. Progress-based
    /// timelines override this with a CSS percentage value.
    func currentTime(in bridge: ScriptBridge) -> JSValue? {
        .number(bridge.animations.timelineNowMs() - origin)
    }

    /// The numeric form is used internally by standalone Web Animations.
    /// Progress timelines use the 0...100 percentage scale here.
    func numericTime(in bridge: ScriptBridge) -> Double? {
        bridge.animations.timelineNowMs() - origin
    }

    func duration(in bridge: ScriptBridge) -> JSValue { .null }

    var isProgressBased: Bool { false }

    func visitReferences(_ graph: inout JSReferenceGraph) {}
}

/// The state behind `document.all`. Its nodes are every element in tree order.
private final class AllCollection {
    weak var document: Node?

    init(_ document: Node) {
        self.document = document
    }

    var elements: [Node] { document?.descendants.filter(\.isElement) ?? [] }

    static func from(_ receiver: JSValue) throws -> AllCollection {
        guard case .object(let object) = receiver, let state = object.hostState as? AllCollection else {
            throw JSError.type("Expected an HTMLAllCollection")
        }
        return state
    }

    /// The elements whose `name` counts, besides any `id`.
    private static let namedTags: Set<String> = [
        "a", "button", "embed", "form", "frame", "frameset", "iframe", "img", "input", "map", "meta",
        "object", "select", "textarea",
    ]

    static func names(of node: Node) -> [String] {
        let name = node.namespace == .html && namedTags.contains(node.tag) ? node["name"] : nil
        return [node["id"], name].compactMap { $0 }.filter { !$0.isEmpty }
    }

    func matches(_ key: String) -> [Node] {
        elements.filter { Self.names(of: $0).contains { $0.utf8.elementsEqual(key.utf8) } }
    }
}

extension ScriptBridge {
    func installDocumentMembers(on prototype: JSHostInterface) {
        prototype.getter("rootElement") { [weak self] receiver in
            guard let self else { return .null }
            let root = try wrappedParent(receiver, as: .document).firstElementChild
            guard root?.namespace == .svg, root?.tag == "svg" else { return .null }
            return wrap(root)
        }
        prototype.getter("customElementRegistry") { [weak self] receiver in
            guard let self else { return .null }
            let state = try documentState(receiver)
            if state.document === document { return customElements.object }
            guard case .object(let view) = try view(of: state.framePage) else { return .null }
            return try context.property("customElements", of: .object(view))
        }
        prototype.accessor(
            "designMode",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let doc = try wrappedParent(receiver, as: .document)
                return .string(doc.designMode ? "on" : "off")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let doc = try wrappedParent(receiver, as: .document)
                let keyword = try context.string(value).asciiLowercased
                guard keyword == "on" || keyword == "off" else { return }
                let enabled = keyword == "on"
                guard doc.designMode != enabled else { return }
                doc.designMode = enabled
                if doc === document { needsLayout = true }
            }
        )
        installTimeline(on: prototype)
        installAll(on: prototype)
    }

    private func installTimeline(on prototype: JSHostInterface) {
        let base = context.installHostInterface("AnimationTimeline") { interface in
            interface.getter("currentTime") { receiver in
                let state = try TimelineState.from(receiver)
                guard let bridge = state.bridge, !bridge.isClosed else { return .null }
                return state.currentTime(in: bridge) ?? .null
            }
            interface.getter("duration") { receiver in
                let state = try TimelineState.from(receiver)
                guard let bridge = state.bridge, !bridge.isClosed else { return .null }
                return state.duration(in: bridge)
            }
        }
        let interface = context.installHostInterface("DocumentTimeline", length: 0, inheriting: base) {
            [weak self] object, arguments in
            guard let self else { throw JSError.host("Context closed") }
            var origin = 0.0
            switch arguments.first ?? .undefined {
            case .undefined, .null: break
            case .object(let options):
                let value = try context.property("originTime", of: .object(options))
                if case .undefined = value { break }
                origin = try context.number(value)
                guard origin.isFinite else { throw JSError.type("originTime must be finite") }
            default: throw JSError.type("Expected DocumentTimelineOptions")
            }
            object.hostState = TimelineState(bridge: self, origin: origin)
        }
        let slot = JSHostSlot("timeline")
        prototype.getter("timeline") { [weak self, timelines = interface.prototype] receiver in
            guard let self else { return .null }
            let state = try documentState(receiver)
            guard case .object(let owner) = receiver else { return .null }
            if let timeline = slot[owner] { return timeline }
            let timeline = context.makeHostObject(prototype: timelines)
            timeline.hostState = TimelineState(bridge: realm(of: state), origin: 0)
            slot[owner] = .object(timeline)
            return .object(timeline)
        }
        installScrollTimelineInterfaces(inheriting: base)
    }

    func defaultDocumentTimeline() -> JSObject? {
        guard case .object(let doc) = window["document"],
            case .object(let timeline) = try? context.property("timeline", of: .object(doc))
        else { return nil }
        return timeline
    }

    /// HTML §2.6.2.1. The collection behaves like `undefined` in conditions, so that scripts
    /// that test for it take the path for other browsers.
    private func installAll(on prototype: JSHostInterface) {
        let collections = context.installHostInterface("HTMLAllCollection") { interface in
            interface.getter("length") { .number(Double(try AllCollection.from($0).elements.count)) }
            interface.method("item", length: 0) { [weak self] receiver, arguments in
                let state = try AllCollection.from(receiver)
                return try self?.lookUp(arguments.first, in: state) ?? .null
            }
            interface.method("namedItem", length: 1) { [weak self] receiver, arguments in
                let state = try AllCollection.from(receiver)
                guard let self, let name = arguments.first else { throw JSError.type("Missing name") }
                return namedElements(try context.string(name), in: state) ?? .null
            }
        }
        context.installArrayLikeIterator(on: collections)
        let slot = JSHostSlot("all")
        prototype.getter("all") { [weak self] receiver in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            guard case .object(let object) = receiver else { return .undefined }
            if let existing = slot[object] { return existing }
            let all = makeAllCollection(of: owner, prototype: collections)
            slot[object] = .object(all)
            return .object(all)
        }
    }

    private func makeAllCollection(of document: Node, prototype: JSObject) -> JSObject {
        let state = AllCollection(document)
        let all = context.makeUndetectableFunction(prototype: prototype) {
            [weak self, weak state] arguments in
            guard let self, let state else { return .null }
            return try lookUp(arguments.first, in: state)
        }
        all.hostState = state
        all.defineLiveProperties(
            indexed: true,
            keys: { [weak state, weak all] in
                let elements = state?.elements ?? []
                var keys = elements.indices.map(String.init)
                var seen = Set(keys)
                for name in elements.flatMap(AllCollection.names)
                where JSObject.arrayIndex(name) == nil && seen.insert(name).inserted
                    && all?.inheritsStoredProperty(name) == false
                {
                    keys.append(name)
                }
                return keys
            },
            value: { [weak self, weak state, weak all] key in
                guard let self, let state else { return nil }
                if let index = JSObject.arrayIndex(key) {
                    let elements = state.elements
                    return elements.indices.contains(index) ? wrap(elements[index]) : nil
                }
                guard all?.inheritsStoredProperty(key) == false else { return nil }
                return namedElements(key, in: state)
            }
        )
        return all
    }

    /// Get the "all"-indexed or named elements for the argument of `item()` and of a call.
    private func lookUp(_ argument: JSValue?, in state: AllCollection) throws -> JSValue {
        guard let argument else { return .null }
        if case .undefined = argument { return .null }
        let key = try context.string(argument)
        if let index = JSObject.arrayIndex(key) {
            let elements = state.elements
            return elements.indices.contains(index) ? wrap(elements[index]) : .null
        }
        return namedElements(key, in: state) ?? .null
    }

    private func namedElements(_ key: String, in state: AllCollection) -> JSValue? {
        guard !key.isEmpty else { return nil }
        let matches = state.matches(key)
        guard let first = matches.first else { return nil }
        guard matches.count > 1 else { return wrap(first) }
        return makeCollection { [weak state] in state?.matches(key) ?? [] }
    }
}
