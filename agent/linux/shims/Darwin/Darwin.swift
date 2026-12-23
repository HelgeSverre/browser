import CDarwin
@_exported import Glibc

/// Darwin reports the top of the stack; glibc reports its lowest address. Callers pass pthread_self().
public func pthread_get_stackaddr_np(_: pthread_t) -> UnsafeMutableRawPointer {
    UnsafeMutableRawPointer(bitPattern: UInt(shim_stack_top()))!
}
public func pthread_get_stacksize_np(_: pthread_t) -> Int { Int(shim_stack_size()) }
