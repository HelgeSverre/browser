import Darwin

/// Capture once per synchronous entry on the executing thread. Recursive
/// operations need room to build an error and unwind, including in debug builds.
package struct NativeStackLimit {
    @usableFromInline package let lowerBound: UInt

    package init() {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        lowerBound = top - UInt(pthread_get_stacksize_np(thread)) + 96 * 1024
    }

    @inlinable @inline(__always) package var hasSpace: Bool {
        var marker: UInt8 = 0
        // Nothing writes through the pointer. The protected form costs every caller a check of its frame.
        return _withUnprotectedUnsafePointer(to: &marker) { UInt(bitPattern: $0) > lowerBound }
    }
}
