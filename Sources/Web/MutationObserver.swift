import DOM
import Foundation
import JavaScript

/// Realm-local implementation of the DOM MutationObserver delivery model.
/// DOM nodes collect mutations without knowing about JavaScript; this adapter
/// batches them into the document realm's regular microtask queue.
final class MutationObserverInstaller {
    // The receiver can be reused after disconnect. Only live registrations
    // and queued notifications retain its active state and JavaScript object.
    private final class Observer {
        let callback: JSCallback
        let creationOrder: Int
        weak var state: State?

        init(callback: JSCallback, creationOrder: Int) {
            self.callback = callback
            self.creationOrder = creationOrder
        }
    }

    private final class State: DOMMutationObserver {
        weak var installer: MutationObserverInstaller?
        let object: JSObject
        let observer: Observer
        var records: [DOMMutation] = []
        let registrations = NSHashTable<DOMMutationRegistration>(options: [
            .weakMemory, .objectPointerPersonality,
        ])
        let transientNodes = NSHashTable<Node>(options: [.weakMemory, .objectPointerPersonality])

        init(installer: MutationObserverInstaller, object: JSObject, observer: Observer) {
            self.installer = installer
            self.object = object
            self.observer = observer
        }

        func enqueueMutation(_ mutation: DOMMutation) {
            records.append(mutation)
            installer?.schedule(self)
        }

        func registerTransientMutationNode(_ node: Node) {
            transientNodes.add(node)
            installer?.schedule(self)
        }

        func observe(_ node: Node, options: DOMMutationObserverOptions) {
            let result = node.observeMutations(self, options: options)
            if result.created {
                registrations.add(result.registration)
            } else {
                for node in transientNodes.allObjects {
                    node.removeTransientMutationRegistrations(for: self, source: result.registration)
                }
            }
        }

        func disconnect() {
            for registration in registrations.allObjects {
                registration.target?.removeMutationRegistration(registration)
            }
            registrations.removeAllObjects()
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
            guard !pending.isEmpty else { return }
            guard let installer else { return }
            let records = try pending.map(installer.makeRecord)
            let values = try installer.context.makeArray(records)
            _ = try installer.context.invoke(
                observer.callback,
                this: .object(object),
                arguments: [values, .object(object)]
            )
        }

        private func removeTransientRegistrations() {
            for node in transientNodes.allObjects {
                node.removeTransientMutationRegistrations(for: self)
            }
            transientNodes.removeAllObjects()
        }
    }

    let context: JSContext
    private weak var bridge: ScriptBridge?
    private let observers = NSMapTable<JSObject, Observer>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )
    private var pending: [ObjectIdentifier: State] = [:]
    private var signaledSlots: [Node] = []
    private var signaledIDs: Set<ObjectIdentifier> = []
    private var microtaskQueued = false
    private var nextCreationOrder = 0
    private let recordPrototype: JSObject

    init(bridge: ScriptBridge) {
        self.bridge = bridge
        context = bridge.context
        recordPrototype = context.installHostInterface("MutationRecord")
        bridge.document.signalSlotChange = { [weak self] slot in
            guard let self, signaledIDs.insert(ObjectIdentifier(slot)).inserted else { return }
            signaledSlots.append(slot)
            queueDelivery()
        }

        let interface = context.installHostInterface("MutationObserver", length: 1) {
            [weak self] object, arguments in
            guard let self else { throw JSError.host("MutationObserver realm is unavailable") }
            let callback = try self.context.callback(from: Self.argument(at: 0, in: arguments))
            defer { self.nextCreationOrder += 1 }
            self.observers.setObject(
                Observer(callback: callback, creationOrder: self.nextCreationOrder),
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
        bridge?.document.signalSlotChange = nil
        let live = observers.objectEnumerator()?.allObjects ?? []
        for case let observer as Observer in live {
            observer.state?.disconnect()
        }
        pending.removeAll()
        signaledSlots.removeAll()
        signaledIDs.removeAll()
        microtaskQueued = false
        observers.removeAllObjects()
    }

    private func state(for receiver: JSValue, member: String) throws -> State {
        guard case .object(let object) = receiver, let observer = observers.object(forKey: object) else {
            throw JSError.type("MutationObserver.prototype.\(member) requires a MutationObserver receiver")
        }
        if let state = observer.state { return state }
        let state = State(installer: self, object: object, observer: observer)
        observer.state = state
        return state
    }

    private func schedule(_ observer: State) {
        pending[ObjectIdentifier(observer)] = observer
        queueDelivery()
    }

    private func queueDelivery() {
        guard !microtaskQueued else { return }
        microtaskQueued = true
        do {
            try context.enqueueMicrotask { [weak self] in self?.deliverPending() }
        } catch {
            microtaskQueued = false
            pending.removeAll()
            signaledSlots.removeAll()
            signaledIDs.removeAll()
        }
    }

    private func deliverPending() {
        microtaskQueued = false
        let observers = pending.values.sorted { $0.observer.creationOrder < $1.observer.creationOrder }
        let slots = signaledSlots
        signaledSlots.removeAll()
        signaledIDs.removeAll()
        pending.removeAll()
        for observer in observers {
            do {
                try observer.deliver()
            } catch {
                bridge?.reportException(error)
            }
        }
        for slot in slots {
            do {
                try slot.dispatchEvent(DOMEvent(type: "slotchange", bubbles: true))
            } catch {
                bridge?.reportException(error)
            }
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
                try context.string(context.property(String(index), of: list))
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
        record.defineAccessor(
            "attributeNamespace",
            getter: { mutation.attributeNamespace.map(JSValue.string) ?? .null }
        )
        record.defineAccessor("oldValue", getter: { oldValue })
        return .object(record)
    }

    private static func argument(at index: Int, in arguments: [JSValue]) -> JSValue {
        arguments.indices.contains(index) ? arguments[index] : .undefined
    }
}
