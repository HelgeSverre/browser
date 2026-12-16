import Darwin

/// Script nesting limits alone cannot account for differences in native frame
/// sizes or the smaller stacks on worker threads. Capture the bound at each
/// entry from the host. Keep room to report an exception and unwind safely.
struct JSStackLimit {
    private let lowerBound: UInt

    init() {
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        lowerBound = top - UInt(pthread_get_stacksize_np(thread)) + 96 * 1024
    }

    var hasSpace: Bool {
        var marker: UInt8 = 0
        return withUnsafePointer(to: &marker) { UInt(bitPattern: $0) > lowerBound }
    }
}
