import Foundation

/// Releases a graph of script objects without one native stack frame per link.
///
/// Swift destroys a stored property by releasing its contents, so dropping the head of a chain
/// such as `{next: {next: …}}` nests one `deinit` inside another for every link and exhausts the
/// stack of the thread that drops it. A destroyed holder instead moves its references into a
/// per-thread queue. The first holder destroyed on a thread drains that queue, and every holder
/// destroyed while it drains only adds its own references, so the depth stays constant.
enum JSRelease {
    private struct Properties {
        var storage = FastStringMap<JSString, JSProperty>()
        var callable: JSCallable?

        init(taking object: JSObject) {
            swap(&storage, &object.storage)
            swap(&callable, &object.callable)
        }
    }

    private final class Queue {
        var properties: [Properties] = []
        var draining = false
        var objects: [JSObject.Remains] = []
        var scopes: [JSScope.Remains] = []
    }

    /// Each thread owns one queue. A holder can be destroyed on whichever thread drops its last
    /// reference, and a queue is never shared.
    private static let key: pthread_key_t? = {
        var key = pthread_key_t()
        let status = pthread_key_create(&key) { Unmanaged<Queue>.fromOpaque($0).release() }
        return status == 0 ? key : nil
    }()

    private static var queue: Queue {
        guard let key else { return fallbackQueue }
        if let raw = pthread_getspecific(key) {
            return Unmanaged<Queue>.fromOpaque(raw).takeUnretainedValue()
        }
        let queue = Queue()
        let retained = Unmanaged.passRetained(queue)
        guard pthread_setspecific(key, retained.toOpaque()) == 0 else {
            retained.release()
            return fallbackQueue
        }
        return queue
    }

    // A process can exhaust its pthread keys. Do not read an uninitialized
    // key or fall back to recursive destruction when that happens.
    private static var fallbackQueue: Queue {
        let dictionary = Thread.current.threadDictionary
        let name = "JavaScript.JSRelease.Queue"
        if let existing = dictionary[name] as? Queue { return existing }
        let queue = Queue()
        dictionary[name] = queue
        return queue
    }

    /// Takes ownership: a copy left with the caller would release the references inside its own
    /// `deinit`, which is the recursion this type exists to avoid.
    static func discardProperties(of object: JSObject) {
        let queue = queue
        queue.properties.append(Properties(taking: object))
        drain(queue)
    }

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
        // Reuse ordinary single-entry storage, but don't pin the expanded
        // buffers from a wide graph for the lifetime of the thread.
        let propertyCapacity = queue.properties.capacity
        let objectCapacity = queue.objects.capacity
        let scopeCapacity = queue.scopes.capacity
        defer {
            if queue.properties.capacity > propertyCapacity { queue.properties = [] }
            if queue.objects.capacity > objectCapacity { queue.objects = [] }
            if queue.scopes.capacity > scopeCapacity { queue.scopes = [] }
            queue.draining = false
        }
        // Releasing an entry can destroy holders that add entries of either kind.
        while true {
            if queue.properties.popLast() != nil { continue }
            if queue.objects.popLast() != nil { continue }
            if queue.scopes.popLast() != nil { continue }
            return
        }
    }
}
