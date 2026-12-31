/// The `[[WeakRefTarget]]` internal slot of a `WeakRef`.
final class JSWeakRef {
    private enum TargetKind {
        case object
        case symbol
    }

    private weak var target: AnyObject?
    private let kind: TargetKind

    init(_ value: JSValue) {
        switch value {
        case .object(let object):
            self.target = object
            self.kind = .object
        case .symbol(let symbol):
            self.target = symbol
            self.kind = .symbol
        default:
            preconditionFailure("WeakRef target must be an object or symbol")
        }
    }

    var value: JSValue? {
        guard let target else { return nil }
        switch kind {
        case .object:
            return (target as? JSObject).map(JSValue.object)
        case .symbol:
            return (target as? JSSymbol).map(JSValue.symbol)
        }
    }

    func clear() {
        target = nil
    }
}

/// The `[[CleanupCallback]]` and `[[Cells]]` internal slots of a `FinalizationRegistry`.
final class JSFinalizationRegistry {
    private struct Cell {
        weak var target: AnyObject?
        var heldValue: JSValue
        weak var unregisterToken: AnyObject?
    }

    var cleanupCallback: JSObject?
    private var cells: [Cell?] = []
    private var headIndex = 0
    private var activeCellCount = 0
    var hasRegistrations: Bool { activeCellCount > 0 }

    init(cleanupCallback: JSObject) {
        self.cleanupCallback = cleanupCallback
    }

    func register(target: AnyObject, heldValue: JSValue, unregisterToken: AnyObject?) {
        cells.append(Cell(target: target, heldValue: heldValue, unregisterToken: unregisterToken))
        activeCellCount += 1
    }

    func unregister(_ token: AnyObject) -> Bool {
        var removed = false
        for index in headIndex..<cells.count {
            guard let cell = cells[index], cell.unregisterToken === token else { continue }
            cells[index] = nil
            activeCellCount -= 1
            removed = true
        }
        if removed {
            advanceHead()
            compactIfNeeded()
        }
        return removed
    }

    /// Removes and returns the held value of the first registered cell whose target has been collected.
    func takeDeadCellHeldValue() -> JSValue? {
        advanceHead()
        for index in headIndex..<cells.count {
            guard let cell = cells[index], cell.target == nil else { continue }
            cells[index] = nil
            activeCellCount -= 1
            if index == headIndex { advanceHead() }
            compactIfNeeded()
            return cell.heldValue
        }
        return nil
    }

    var deadCellCount: Int {
        var count = 0
        for index in headIndex..<cells.count {
            if let cell = cells[index], cell.target == nil {
                count += 1
            }
        }
        return count
    }

    private func advanceHead() {
        while headIndex < cells.count, cells[headIndex] == nil {
            headIndex += 1
        }
        if headIndex == cells.count {
            cells.removeAll(keepingCapacity: false)
            headIndex = 0
        }
    }

    private func compactIfNeeded() {
        guard cells.count >= 64, activeCellCount * 2 <= cells.count else { return }
        cells = cells.compactMap { $0 }
        headIndex = 0
    }
}

extension JSFinalizationRegistry: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {
        if activeCellCount < cells.count {
            cells = cells.compactMap { $0 }
            headIndex = 0
        } else {
            cells.claimStorage()
        }
        graph.visit(cleanupCallback)
        for case let cell? in cells {
            graph.visit(cell.heldValue)
        }
    }

    func releaseReferences() {
        cleanupCallback = nil
        cells = []
        headIndex = 0
        activeCellCount = 0
    }
}

extension JSInterpreter {
    private static func weakTargetReference(_ value: JSValue) -> AnyObject? {
        switch value {
        case .object(let object): object
        case .symbol(let symbol): symbol
        default: nil
        }
    }

    private func requireWeakRef(_ this: JSValue, _ method: String) throws -> JSWeakRef {
        guard case .object(let object) = this, let weakRef = object.weakRef else {
            throw JSError.type("\(method) requires a WeakRef")
        }
        return weakRef
    }

    private func requireFinalizationRegistry(_ this: JSValue, _ method: String) throws
        -> JSFinalizationRegistry
    {
        guard case .object(let object) = this, let registry = object.finalizationRegistry else {
            throw JSError.type("\(method) requires a FinalizationRegistry")
        }
        return registry
    }

    func installWeakRefs() {
        let weakRefPrototype = makeObject()
        constructor("WeakRef", 1, prototype: weakRefPrototype) { interpreter, _, arguments, newTarget in
            guard let newTarget else { throw JSError.type("WeakRef requires 'new'") }
            let target = arguments.at(0)
            guard interpreter.canBeHeldWeakly(target) else {
                throw JSError.type("WeakRef target must be an object or non-registered symbol")
            }
            let object = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: newTarget, default: weakRefPrototype)
            )
            interpreter.addToKeptObjects(target)
            object.weakRef = JSWeakRef(target)
            return .object(object)
        }
        defineTag(weakRefPrototype, "WeakRef")
        method(weakRefPrototype, "deref", 0) { interpreter, this, _, _ in
            let weakRef = try interpreter.requireWeakRef(this, "WeakRef.prototype.deref")
            guard let target = weakRef.value else { return .undefined }
            interpreter.addToKeptObjects(target)
            return target
        }

        let registryPrototype = makeObject()
        constructor("FinalizationRegistry", 1, prototype: registryPrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else { throw JSError.type("FinalizationRegistry requires 'new'") }
            let callbackArg = arguments.at(0)
            guard case .object(let callback) = callbackArg, callback.isCallable else {
                throw JSError.type("FinalizationRegistry cleanupCallback must be a function")
            }
            let object = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: newTarget, default: registryPrototype)
            )
            let registry = JSFinalizationRegistry(cleanupCallback: callback)
            object.finalizationRegistry = registry
            interpreter.realm.registerFinalizationRegistry(registry)
            return .object(object)
        }
        defineTag(registryPrototype, "FinalizationRegistry")
        method(registryPrototype, "register", 2) { interpreter, this, arguments, _ in
            let registry = try interpreter.requireFinalizationRegistry(
                this,
                "FinalizationRegistry.prototype.register"
            )
            let target = arguments.at(0)
            guard interpreter.canBeHeldWeakly(target),
                let targetRef = JSInterpreter.weakTargetReference(target)
            else {
                throw JSError.type(
                    "FinalizationRegistry target must be an object or non-registered symbol"
                )
            }
            let heldValue = arguments.at(1)
            if JSInterpreter.sameValue(target, heldValue) {
                throw JSError.type("FinalizationRegistry target and heldValue must not be the same")
            }
            let tokenArg = arguments.at(2)
            let tokenRef: AnyObject?
            if interpreter.canBeHeldWeakly(tokenArg) {
                tokenRef = JSInterpreter.weakTargetReference(tokenArg)
            } else if case .undefined = tokenArg {
                tokenRef = nil
            } else {
                throw JSError.type(
                    "FinalizationRegistry unregisterToken must be an object, non-registered symbol, or undefined"
                )
            }
            registry.register(target: targetRef, heldValue: heldValue, unregisterToken: tokenRef)
            return .undefined
        }
        method(registryPrototype, "unregister", 1) { interpreter, this, arguments, _ in
            let registry = try interpreter.requireFinalizationRegistry(
                this,
                "FinalizationRegistry.prototype.unregister"
            )
            let tokenArg = arguments.at(0)
            guard interpreter.canBeHeldWeakly(tokenArg),
                let tokenRef = JSInterpreter.weakTargetReference(tokenArg)
            else {
                throw JSError.type(
                    "FinalizationRegistry unregisterToken must be an object or non-registered symbol"
                )
            }
            return .boolean(registry.unregister(tokenRef))
        }
    }
}
