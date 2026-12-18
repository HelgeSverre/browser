import Foundation

/// Releases a graph of script objects without one native stack frame per link.
///
/// Swift destroys a stored property by releasing its contents, so dropping the head of a chain
/// such as `{next: {next: …}}` nests one `deinit` inside another for every link and exhausts the
/// stack of the thread that drops it. A destroyed holder instead moves its references into a
/// per-thread queue. The first holder destroyed on a thread drains that queue, and every holder
/// destroyed while it drains only adds its own references, so the depth stays constant.
enum JSRelease {
    final class Queue {
        var draining = false
        var objects: [JSObject.Remains] = []
        var scopes: [JSScope.Remains] = []
    }

    /// Each thread owns one queue. A holder can be destroyed on whichever thread drops its last
    /// reference, and a queue is never shared.
    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { Unmanaged<Queue>.fromOpaque($0).release() }
        return key
    }()

    private static var queue: Queue {
        if let raw = pthread_getspecific(key) {
            return Unmanaged<Queue>.fromOpaque(raw).takeUnretainedValue()
        }
        let queue = Queue()
        pthread_setspecific(key, Unmanaged.passRetained(queue).toOpaque())
        return queue
    }

    /// Takes ownership: a copy left with the caller would release the references inside its own
    /// `deinit`, which is the recursion this type exists to avoid.
    static func discard(_ remains: consuming JSObject.Remains) {
        let queue = queue
        queue.objects.append(remains)
        drain(queue)
    }

    static func discard(_ remains: consuming JSScope.Remains) {
        let queue = queue
        queue.scopes.append(remains)
        drain(queue)
    }

    private static func drain(_ queue: Queue) {
        guard !queue.draining else { return }
        queue.draining = true
        defer { queue.draining = false }
        // Releasing an entry can destroy holders that add entries of either kind.
        while true {
            if queue.objects.popLast() != nil { continue }
            if queue.scopes.popLast() != nil { continue }
            return
        }
    }
}

extension JSObject {
    /// The references an object holds to other script values, and to the records that hold more.
    /// A record moves whole: destroying it inside the drain loop releases its contents at the
    /// same constant depth.
    struct Remains {
        var storage: [JSString: JSProperty] = [:]
        var symbolStorage: [JSSymbol: JSProperty] = [:]
        var privateElements: [JSPrivateName: JSProperty] = [:]
        var elements: [JSValue] = []
        var prototype: JSObject?
        var homeObject: JSObject?
        var primitive: JSValue?
        var callable: JSCallable?
        var parameterScope: JSScope?
        var hostState: AnyObject?
        var captures: (any JSReferenceHolder)?
        var classElements: JSClassElements?
        var iteration: JSIterationState?
        var generator: JSGeneratorExecution?
        var regExpIteration: JSRegExpIteration?
        var collection: JSCollection?
        var weakCollection: JSWeakCollection?
        var promise: JSPromise?
        var proxy: JSProxy?

        /// Takes the references out of `object`. Returns nil for an object that holds none.
        init?(taking object: JSObject) {
            guard
                !object.storage.isEmpty || !object.symbolStorage.isEmpty
                    || !object.privateElements.isEmpty || !object.elements.isEmpty
                    || object.prototype != nil || object.homeObject != nil || object.primitive != nil
                    || object.callable != nil || object.parameterScope != nil
                    || object.hostState != nil || object.captures != nil
                    || object.classElements != nil || object.iteration != nil
                    || object.generator != nil || object.regExpIteration != nil
                    || object.collection != nil || object.weakCollection != nil
                    || object.promise != nil || object.proxy != nil
            else { return nil }
            swap(&storage, &object.storage)
            swap(&symbolStorage, &object.symbolStorage)
            swap(&privateElements, &object.privateElements)
            swap(&elements, &object.elements)
            swap(&prototype, &object.prototype)
            swap(&homeObject, &object.homeObject)
            swap(&primitive, &object.primitive)
            swap(&callable, &object.callable)
            swap(&parameterScope, &object.parameterScope)
            swap(&hostState, &object.hostState)
            swap(&captures, &object.captures)
            swap(&classElements, &object.classElements)
            swap(&iteration, &object.iteration)
            swap(&generator, &object.generator)
            swap(&regExpIteration, &object.regExpIteration)
            swap(&collection, &object.collection)
            swap(&weakCollection, &object.weakCollection)
            swap(&promise, &object.promise)
            swap(&proxy, &object.proxy)
        }
    }
}

extension JSScope {
    /// The references a scope holds to other script values.
    struct Remains {
        var parent: JSScope?
        var bindings: [JSString: Binding] = [:]
        var resources: [JSDisposableResource] = []
        var object: JSObject?
        var thisValue: JSValue?
        var importMeta: JSObject?
        var function: JSObject?
        var newTarget: JSObject?

        /// Takes the references out of `scope`. Returns nil for a scope that holds none.
        init?(taking scope: JSScope) {
            guard
                scope.parent != nil || !scope.bindings.isEmpty || !scope.resources.isEmpty
                    || scope.object != nil || scope.thisValue != nil || scope.importMeta != nil
                    || scope.function != nil || scope.newTarget != nil
            else { return nil }
            swap(&parent, &scope.parent)
            swap(&bindings, &scope.bindings)
            swap(&resources, &scope.resources)
            swap(&object, &scope.object)
            swap(&thisValue, &scope.thisValue)
            swap(&importMeta, &scope.importMeta)
            swap(&function, &scope.function)
            swap(&newTarget, &scope.newTarget)
        }
    }
}
