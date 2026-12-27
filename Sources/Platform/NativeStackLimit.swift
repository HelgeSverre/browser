import Darwin

/// Capture once per synchronous entry on the executing thread. Recursive
/// operations need room to build an error and unwind, including in debug builds.
package struct NativeStackLimit {
    @usableFromInline package let lowerBound: UInt

    package init() {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let stackSize = UInt(pthread_get_stacksize_np(thread))
        let reserve = min(stackSize / 2, 96 * 1024)
        lowerBound = top &- stackSize &+ reserve
    }

    @inlinable @inline(__always) package var hasSpace: Bool {
        var marker: UInt8 = 0
        // Nothing writes through the pointer. The protected form costs every caller a check of its frame.
        return _withUnprotectedUnsafePointer(to: &marker) { UInt(bitPattern: $0) > lowerBound }
    }
}

/// Runs `body` on a thread of its own with a stack of `size` bytes, while the calling thread waits. Returns
/// nil if the system has no such thread.
///
/// The body can use what belongs to the caller, because only one of the two threads runs at a time.
package func withNativeStack<Value>(of size: Int, _ body: () -> Value) -> Value? {
    var attributes = pthread_attr_t()
    guard pthread_attr_init(&attributes) == 0 else { return nil }
    defer { pthread_attr_destroy(&attributes) }
    guard pthread_attr_setstacksize(&attributes, size) == 0 else { return nil }
    pthread_attr_set_qos_class_np(&attributes, qos_class_self(), 0)
    var value: Value?
    let run = { value = body() }
    withoutActuallyEscaping(run) { run in
        let call = Unmanaged.passRetained(NativeCall(run))
        var thread: pthread_t?
        let status = pthread_create(
            &thread,
            &attributes,
            { raw in
                Unmanaged<NativeCall>.fromOpaque(raw).takeUnretainedValue().run()
                return nil
            },
            call.toOpaque()
        )
        if status == 0, let thread { pthread_join(thread, nil) }
        call.release()
    }
    return value
}

private final class NativeCall {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}
