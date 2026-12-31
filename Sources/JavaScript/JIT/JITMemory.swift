#if arch(arm64) && os(macOS)

    import Darwin
    import libkern.OSCacheControl

    /// Executable memory pool for JIT-compiled ARM64 code on Apple Silicon macOS.
    ///
    /// Allocates `MAP_JIT` slabs on demand with per-thread W^X protection via
    /// `pthread_jit_write_protect_np`, invalidating the instruction cache before restoring execute-only
    /// permissions. Not thread-safe; intended to be owned by a single interpreter thread.
    final class JSJITCodePool {
        /// Default slab size (256 KiB). Larger single emissions allocate a slab sized to fit.
        static let defaultSlabSize = 256 * 1024

        private struct Slab {
            let base: UnsafeMutableRawPointer
            let capacity: Int
            var used: Int
        }

        private let defaultSlabBytes: Int
        private var slabs: [Slab] = []

        /// Whether the current process and hardware support `MAP_JIT` with per-thread write protection.
        /// Probed once and cached.
        static var isSupported: Bool { supported }

        private static let supported: Bool = {
            guard pthread_jit_write_protect_supported_np() != 0 else { return false }
            let pageSize = max(Int(getpagesize()), 4096)
            let ptr = mmap(
                nil,
                pageSize,
                PROT_READ | PROT_WRITE | PROT_EXEC,
                MAP_PRIVATE | MAP_ANON | MAP_JIT,
                -1,
                0
            )
            guard let ptr, ptr != MAP_FAILED else { return false }
            munmap(ptr, pageSize)
            return true
        }()

        /// Number of `MAP_JIT` slabs currently mapped by this pool.
        var slabCount: Int { slabs.count }

        /// Total bytes emitted into slabs (including alignment padding).
        var allocatedBytes: Int { slabs.reduce(0) { $0 + $1.used } }

        /// Total bytes mapped across all slabs.
        var reservedBytes: Int { slabs.reduce(0) { $0 + $1.capacity } }

        init(slabSize: Int = defaultSlabSize) {
            precondition(slabSize > 0, "JIT slab size must be positive")
            self.defaultSlabBytes = Self.roundUpToPageSize(slabSize)
        }

        deinit {
            for slab in slabs {
                munmap(slab.base, slab.capacity)
            }
        }

        /// Copies assembled AArch64 instruction words into 16-byte-aligned executable memory and
        /// returns the entry-point pointer, or `nil` if JIT memory is unavailable or `words` is empty.
        func emit(_ words: [UInt32]) -> UnsafeRawPointer? {
            guard Self.isSupported, !words.isEmpty else { return nil }
            let (byteCount, overflow) = words.count.multipliedReportingOverflow(
                by: MemoryLayout<UInt32>.stride
            )
            guard !overflow, byteCount > 0 else { return nil }
            guard let destination = allocate(byteCount: byteCount) else { return nil }

            pthread_jit_write_protect_np(0)
            defer { pthread_jit_write_protect_np(1) }

            words.withUnsafeBytes { source in
                if let base = source.baseAddress {
                    destination.copyMemory(from: base, byteCount: byteCount)
                }
            }
            sys_icache_invalidate(destination, byteCount)
            return UnsafeRawPointer(destination)
        }

        private func allocate(byteCount: Int) -> UnsafeMutableRawPointer? {
            if let lastIndex = slabs.indices.last {
                let aligned = Self.align16(slabs[lastIndex].used)
                if aligned <= slabs[lastIndex].capacity && byteCount <= slabs[lastIndex].capacity - aligned {
                    slabs[lastIndex].used = aligned + byteCount
                    return slabs[lastIndex].base + aligned
                }
            }

            let slabCapacity = max(defaultSlabBytes, Self.roundUpToPageSize(byteCount))
            let mapped = mmap(
                nil,
                slabCapacity,
                PROT_READ | PROT_WRITE | PROT_EXEC,
                MAP_PRIVATE | MAP_ANON | MAP_JIT,
                -1,
                0
            )
            guard let mapped, mapped != MAP_FAILED else { return nil }
            slabs.append(Slab(base: mapped, capacity: slabCapacity, used: byteCount))
            return mapped
        }

        @inline(__always)
        private static func align16(_ value: Int) -> Int {
            (value + 15) & ~15
        }

        private static func roundUpToPageSize(_ size: Int) -> Int {
            let pageSize = max(Int(getpagesize()), 4096)
            let remainder = size % pageSize
            return remainder == 0 ? size : size + (pageSize - remainder)
        }
    }

#else

    /// Stub executable memory pool for platforms without Apple Silicon `MAP_JIT` support.
    final class JSJITCodePool {
        static let defaultSlabSize = 256 * 1024
        static var isSupported: Bool { false }

        var slabCount: Int { 0 }
        var allocatedBytes: Int { 0 }
        var reservedBytes: Int { 0 }

        init(slabSize: Int = defaultSlabSize) {}

        func emit(_ words: [UInt32]) -> UnsafeRawPointer? { nil }
    }

#endif

extension JSContext {
    /// Each WebAssembly instance owns its code and releases the pool with its loop cache.
    package func makeWasmCodeAllocator() -> (([UInt32]) -> UnsafeRawPointer?)? {
        guard limits.jitMode != .off, JSJITCodePool.isSupported else { return nil }
        return JSJITCodePool().emit
    }
}
