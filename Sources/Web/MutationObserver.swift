import DOM
import Foundation
import JavaScript

/// Realm-local implementation of the DOM MutationObserver delivery model.
/// DOM nodes collect mutations without knowing about JavaScript; this adapter
/// batches them into the document realm's regular microtask queue.
final class MutationObserverInstaller {
    private final class State: DOMMutationObserver {
        weak var installer: MutationObserverInstaller?
        weak var object: JSObject?
        let callback: JSCallback
        let creationOrder: Int
        var records: [DOMMutation] = []
        var registrations: [DOMMutationRegistration] = []
        var transientNodes: [ObjectIdentifier: Node] = [:]

        init(
            installer: MutationObserverInstaller,
            object: JSObject,
            callback: JSCallback,
            creationOrder: Int
        ) {
            self.installer = installer
            self.object = object
            self.callback = callback
            self.creationOrder = creationOrder
        }

        deinit { disconnect() }

        func enqueueMutation(_ mutation: DOMMutation) {
            records.append(mutation)
            installer?.schedule(self)
        }

        func retainTransientMutationNode(_ node: Node) {
            transientNodes[ObjectIdentifier(node)] = node
        }

        func observe(_ node: Node, options: DOMMutationObserverOptions) {
            let result = node.observeMutations(self, options: options)
            if result.created { registrations.append(result.registration) }
        }

        func disconnect() {
            for registration in registrations {
                registration.target?.removeMutationRegistration(registration)
            }
            registrations.removeAll()
            removeTransientRegistrations()
            records.removeAll()
        }

        func takeRecords() -> [DOMMutation] {
            defer { records.removeAll(keepingCapacity: true) }
            return records
        }

        func deliver() throws {
            let pending = takeRecords()
            removeTransientRegistrations()
            guard !pending.isEmpty, let object else { return }
            guard let installer else { return }
            let records = try pending.map(installer.makeRecord)
            let values = try installer.context.makeArray(records)
            _ = try installer.context.invoke(
                callback,
                this: .object(object),
                arguments: [values, .object(object)]
            )
        }

        private func removeTransientRegistrations() {
            for node in transientNodes.values {
                node.removeTransientMutationRegistrations(for: self)
            }
            transientNodes.removeAll()
        }
    }

    let context: JSContext
    private weak var bridge: ScriptBridge?
    private let states = NSMapTable<JSObject, State>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )
    private var pending: [ObjectIdentifier: State] = [:]
    private var microtaskQueued = false
    private var nextCreationOrder = 0
    private let recordPrototype: JSObject

    init(bridge: ScriptBridge) {
        self.bridge = bridge
        context = bridge.context
        recordPrototype = context.installHostInterface("MutationRecord")

        let interface = context.installHostInterface("MutationObserver", length: 1) {
            [weak self] object, arguments in
            guard let self else { throw JSError.host("MutationObserver realm is unavailable") }
            let callback = try self.context.callback(from: Self.argument(at: 0, in: arguments))
            defer { self.nextCreationOrder += 1 }
            self.states.setObject(
                State(
                    installer: self,
                    object: object,
                    callback: callback,
                    creationOrder: self.nextCreationOrder
                ),
                forKey: object
            )
        }
        interface.method("observe", length: 2) { [weak self] receiver, arguments in
            guard let self else { throw JSError.host("MutationObserver realm is unavailable") }
            let state = try self.state(for: receiver, member: "observe")
            guard let bridge = self.bridge else {
                throw JSError.type("MutationObserver target is not a Node")
            }
            let target = try bridge.wrappedNode(from: Self.argument(at: 0, in: arguments))
            state.observe(target, options: try self.options(from: Self.argument(at: 1, in: arguments)))
            return .undefined
        }
        interface.method("disconnect", length: 0) { [weak self] receiver, _ in
            guard let self else { throw JSError.host("MutationObserver realm is unavailable") }
            try self.state(for: receiver, member: "disconnect").disconnect()
            return .undefined
        }
        interface.method("takeRecords", length: 0) { [weak self] receiver, _ in
            guard let self else { throw JSError.host("MutationObserver realm is unavailable") }
            let records = try self.state(for: receiver, member: "takeRecords").takeRecords()
            return try self.context.makeArray(records.map(self.makeRecord))
        }
    }

    func close() {
        pending.removeAll()
        microtaskQueued = false
        states.removeAllObjects()
    }

    private func state(for receiver: JSValue, member: String) throws -> State {
        guard case .object(let object) = receiver, let state = states.object(forKey: object) else {
            throw JSError.type("MutationObserver.prototype.\(member) requires a MutationObserver receiver")
        }
        return state
    }

    private func schedule(_ observer: State) {
        pending[ObjectIdentifier(observer)] = observer
        guard !microtaskQueued else { return }
        microtaskQueued = true
        do {
            try context.enqueueMicrotask { [weak self] in try self?.deliverPending() }
        } catch {
            microtaskQueued = false
            pending.removeAll()
        }
    }

    private func deliverPending() throws {
        microtaskQueued = false
        let observers = pending.values.sorted { $0.creationOrder < $1.creationOrder }
        pending.removeAll()
        for observer in observers {
            try observer.deliver()
        }
    }

    private func options(from value: JSValue) throws -> DOMMutationObserverOptions {
        let childList = try bool("childList", in: value)
        let suppliedAttributes = try bool("attributes", in: value)
        let suppliedCharacterData = try bool("characterData", in: value)
        let subtree = try bool("subtree", in: value).value
        let attributeOldValue = try bool("attributeOldValue", in: value)
        let characterDataOldValue = try bool("characterDataOldValue", in: value)
        let attributeFilterPresent = try context.hasProperty("attributeFilter", of: value)

        var attributes = suppliedAttributes.value
        var characterData = suppliedCharacterData.value
        if (attributeOldValue.present || attributeFilterPresent) && !suppliedAttributes.present {
            attributes = true
        }
        if characterDataOldValue.present && !suppliedCharacterData.present {
            characterData = true
        }
        if (attributeOldValue.value || attributeFilterPresent) && !attributes {
            throw JSError.type("MutationObserver attributes option conflicts with its dependent options")
        }
        if characterDataOldValue.value && !characterData {
            throw JSError.type("MutationObserver characterData option conflicts with characterDataOldValue")
        }

        let attributeFilter = try attributeFilterPresent ? attributeNames(from: value) : nil
        guard childList.value || attributes || characterData else {
            throw JSError.type("MutationObserver options must observe at least one mutation type")
        }
        return DOMMutationObserverOptions(
            childList: childList.value,
            attributes: attributes,
            characterData: characterData,
            subtree: subtree,
            attributeOldValue: attributeOldValue.value,
            characterDataOldValue: characterDataOldValue.value,
            attributeFilter: attributeFilter
        )
    }

    private func bool(_ name: String, in value: JSValue) throws -> (present: Bool, value: Bool) {
        let present = try context.hasProperty(name, of: value)
        guard present else { return (false, false) }
        return (true, try context.property(name, of: value).isTruthy)
    }

    private func attributeNames(from value: JSValue) throws -> Set<String> {
        let list = try context.property("attributeFilter", of: value)
        guard try context.hasProperty("length", of: list) else {
            throw JSError.type("MutationObserver attributeFilter must be a sequence")
        }
        let length = Int(try context.int32(try context.property("length", of: list)))
        guard length >= 0, length <= 16_384 else {
            throw JSError.range("MutationObserver attributeFilter is too large")
        }
        return try Set(
            (0..<length).map { index in
                Self.asciiLowercased(try context.string(context.property(String(index), of: list)))
            }
        )
    }

    private func makeRecord(_ mutation: DOMMutation) throws -> JSValue {
        let record = context.makeHostObject(prototype: recordPrototype)
        guard let bridge else { throw JSError.host("MutationObserver realm is unavailable") }
        let target = bridge.wrap(mutation.target)
        let addedNodes = bridge.makeStaticNodeList(mutation.addedNodes)
        let removedNodes = bridge.makeStaticNodeList(mutation.removedNodes)
        let previousSibling = bridge.wrap(mutation.previousSibling)
        let nextSibling = bridge.wrap(mutation.nextSibling)
        let attributeName = mutation.attributeName.map(JSValue.string) ?? .null
        let oldValue = mutation.oldValue.map(JSValue.string) ?? .null
        record.defineAccessor("type", getter: { .string(mutation.type.rawValue) })
        record.defineAccessor("target", getter: { target })
        record.defineAccessor("addedNodes", getter: { addedNodes })
        record.defineAccessor("removedNodes", getter: { removedNodes })
        record.defineAccessor("previousSibling", getter: { previousSibling })
        record.defineAccessor("nextSibling", getter: { nextSibling })
        record.defineAccessor("attributeName", getter: { attributeName })
        record.defineAccessor("attributeNamespace", getter: { .null })
        record.defineAccessor("oldValue", getter: { oldValue })
        return .object(record)
    }

    private static func argument(at index: Int, in arguments: [JSValue]) -> JSValue {
        arguments.indices.contains(index) ? arguments[index] : .undefined
    }

    private static func asciiLowercased(_ value: String) -> String {
        String(
            bytes: value.utf8.map { byte in (65...90).contains(byte) ? byte + 32 : byte },
            encoding: .utf8
        )!
    }
}
