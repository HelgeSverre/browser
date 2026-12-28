import Foundation

@testable import JavaScript

/// Records the single terminal signal required by an asynchronous Test262 scenario.
final class Test262Completion {
    enum Result {
        case pending
        case success
        case failure(JSValue)
        case duplicate
    }

    private(set) var result: Result = .pending

    func complete(with value: JSValue) {
        guard case .pending = result else {
            result = .duplicate
            return
        }
        if case .undefined = value {
            result = .success
        } else {
            result = .failure(value)
        }
    }
}

final class Test262RealmHold: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {}
}

/// Identifies a foreign object wrapped by a Test262 realm proxy so crossing back to its
/// owning realm restores the original object identity.
private final class Test262RealmView {
    weak var owner: Test262Realm?
    let reference: JSForeignReference

    init(object: JSObject, owner: Test262Realm) {
        self.owner = owner
        self.reference = JSForeignReference(object: object, hold: owner.hold)
    }
}

/// Owns all realms created during one Test262 scenario so every child object graph is
/// released deterministically when the scenario finishes.
final class Test262RealmGroup {
    private var realms: [Test262Realm] = []

    func register(_ context: JSContext) -> Test262Realm {
        let realm = Test262Realm(context: context, group: self)
        realms.append(realm)
        return realm
    }

    func releaseAll() {
        let toRelease = realms
        realms.removeAll()
        for realm in toRelease {
            realm.views.removeAllObjects()
            realm.context.interpreter.releaseObjectGraph()
        }
    }
}

final class Test262Realm {
    let context: JSContext
    unowned let group: Test262RealmGroup
    let hold = Test262RealmHold()
    let views = NSMapTable<JSObject, JSObject>.weakToWeakObjects()

    init(context: JSContext, group: Test262RealmGroup) {
        self.context = context
        self.group = group
    }

    func importValue(_ value: JSValue, from source: Test262Realm) throws -> JSValue {
        guard case .object(let object) = value, source !== self else { return value }
        if let wrapped = object.hostState as? Test262RealmView,
            let owner = wrapped.owner,
            let original = wrapped.reference.object
        {
            return try importValue(.object(original), from: owner)
        }
        if let cached = views.object(forKey: object) {
            return .object(cached)
        }
        let view = Test262RealmView(object: object, owner: source)
        let proxy = try context.makeRealmProxy(
            for: view.reference,
            access: { [weak source] in
                guard let source else { throw JSError.type("Realm is no longer active") }
                return source.context
            },
            toLocal: { [weak self, weak source] foreignValue in
                guard let self, let source else { return .undefined }
                return try self.importValue(foreignValue, from: source)
            },
            toOwner: { [weak self, weak source] localValue in
                guard let self, let source else { return .undefined }
                return try source.importValue(localValue, from: self)
            }
        )
        proxy.hostState = view
        views.setObject(proxy, forKey: object)
        return .object(proxy)
    }

    func createChildHost() throws -> JSObject {
        let childContext = JSContext(limits: Test262Runner.limits)
        let childRealm = group.register(childContext)
        let childHost = childContext.interpreter.installTest262Host(realm: childRealm)
        guard case .object(let wrapped) = try importValue(.object(childHost), from: childRealm) else {
            throw JSError.type("failed to wrap child realm")
        }
        return wrapped
    }
}

extension JSInterpreter {
    /// Defines the `$262` host object that INTERPRETING.md requires: `global`, `evalScript`,
    /// `createRealm`, `detachArrayBuffer` and `gc`, and the global `print`.
    @discardableResult
    func installTest262Host(
        completion: Test262Completion? = nil,
        realm: Test262Realm? = nil
    ) -> JSObject {
        let host = makeObject()
        host.defineOwn("global", .hidden(.object(globalObject)))
        method(host, "evalScript", 1) { interpreter, _, arguments, _ in
            guard case .string(let source) = arguments.first ?? .undefined else {
                throw JSError.type("$262.evalScript requires source text")
            }
            let program: JSProgramNode
            do {
                program = try interpreter.parse(source.text)
            } catch let failure as JSSyntaxFailure {
                throw JSThrow(value: .object(interpreter.makeError("SyntaxError", failure.message)))
            }
            return try interpreter.run(program)
        }
        method(host, "gc", 0) { _, _, _, _ in .undefined }
        method(host, "detachArrayBuffer", 1) { interpreter, _, arguments, _ in
            let argument = arguments.at(0)
            if case .object(let object) = argument,
                let wrapped = object.hostState as? Test262RealmView,
                let owner = wrapped.owner,
                let original = wrapped.reference.object
            {
                try owner.context.interpreter.detachArrayBuffer(.object(original))
                return .undefined
            }
            try interpreter.detachArrayBuffer(argument)
            return .undefined
        }
        if let realm {
            method(host, "createRealm", 0) { _, _, _, _ in
                .object(try realm.createChildHost())
            }
        }
        globalObject.defineOwn("$262", .hidden(.object(host)))
        // INTERPRETING.md also requires a global `print`; its output is not inspected.
        method(globalObject, "print", 1) { _, _, _, _ in .undefined }
        if let completion {
            method(globalObject, "$DONE", 1) { _, _, arguments, _ in
                completion.complete(with: arguments.first ?? .undefined)
                return .undefined
            }
        }
        return host
    }
}
