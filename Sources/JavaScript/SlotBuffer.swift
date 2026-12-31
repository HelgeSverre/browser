import Darwin

/// Raw storage for the property values of one object.
///
/// An object keeps a buffer pointer, a size class and the count of its slots. Every counted slot of a
/// buffer is initialized. An object whose slots all belong to values that have not been created needs
/// no buffer.
enum JSSlotBuffer {
    /// The class of the smallest buffer that holds `count` values. Class 0 has no buffer.
    @inline(__always)
    static func sizeClass(for count: Int) -> UInt8 {
        // The classes for up to 12 values, 4 bits each.
        if count <= 12 { return UInt8(truncatingIfNeeded: 0x6_6665_5443_2110 >> UInt64(count &* 4)) & 15 }
        return largeSizeClass(for: count)
    }

    private static func largeSizeClass(for count: Int) -> UInt8 {
        var sizeClass = largestKeptClass
        while capacity(of: sizeClass) < count { sizeClass += 1 }
        return sizeClass
    }

    /// The first classes match common object sizes. Later ones grow by half, so adding slots one at
    /// a time moves each value a constant number of times on average.
    static func capacity(of sizeClass: UInt8) -> Int {
        switch sizeClass {
        case 0: return 0
        case 1: return 2
        case 2: return 3
        case 3: return 4
        case 4: return 6
        case 5: return 8
        case 6: return 12
        default:
            var capacity = 16
            var remaining = sizeClass - 7
            while remaining > 0 {
                capacity += capacity / 2
                remaining -= 1
            }
            return capacity
        }
    }

    /// Buffers up to this class go to a free list of the thread that frees them.
    static let largestKeptClass: UInt8 = 6

    /// Returns uninitialized memory.
    @inline(__always)
    static func allocate(_ sizeClass: UInt8) -> UnsafeMutablePointer<JSValue> {
        assert(sizeClass != 0, "class 0 has no buffer")
        if sizeClass <= largestKeptClass, let buffer = JSThreadHeap.takeSlots(sizeClass) {
            return buffer
        }
        return allocateBytes(capacity(of: sizeClass) * MemoryLayout<JSValue>.stride)
            .assumingMemoryBound(to: JSValue.self)
    }

    /// Memory from the system, which gives it back to `free`. Swift asks for the alignment of the values
    /// with a slower function, although any memory has it.
    @inline(never)
    static func allocateBytes(_ count: Int) -> UnsafeMutableRawPointer {
        guard let memory = malloc(count) else { fatalError("no memory for values") }
        return memory
    }

    /// Frees a buffer whose values have been moved out or released.
    @inline(__always)
    static func free(_ slots: UnsafeMutablePointer<JSValue>, _ sizeClass: UInt8) {
        assert(sizeClass != 0, "class 0 has no buffer")
        if sizeClass <= largestKeptClass, JSThreadHeap.keepSlots(slots, sizeClass) { return }
        Darwin.free(slots)
    }

    @inline(__always)
    static func free(_ slots: UnsafeMutablePointer<JSValue>, _ sizeClass: UInt8, in heap: JSThreadHeap) {
        assert(sizeClass != 0, "class 0 has no buffer")
        if sizeClass <= largestKeptClass, heap.keepSlots(slots, sizeClass) { return }
        Darwin.free(slots)
    }

    /// Moves the first `count` values to a buffer with room for `needed`, unless they fit already.
    /// Without a buffer there are no values to move, and those slots start as undefined.
    static func grow(
        _ slots: inout UnsafeMutablePointer<JSValue>?,
        _ sizeClass: inout UInt8,
        slotCount count: Int,
        toHold needed: Int
    ) {
        guard needed > capacity(of: sizeClass) else { return }
        let larger = Self.sizeClass(for: needed)
        let buffer = allocate(larger)
        if let slots {
            buffer.moveInitialize(from: slots, count: count)
            free(slots, sizeClass)
        } else {
            buffer.initialize(repeating: .undefined, count: count)
        }
        slots = buffer
        sizeClass = larger
    }

    /// Moves the first `count` values to the smallest buffer that holds them if less than half of a
    /// larger one is in use.
    static func trim(
        _ slots: inout UnsafeMutablePointer<JSValue>?,
        _ sizeClass: inout UInt8,
        slotCount count: Int
    ) {
        guard let old = slots, capacity(of: sizeClass) > max(2 * count, 4) else { return }
        let smaller = Self.sizeClass(for: count)
        slots = nil
        if smaller != 0 {
            let buffer = allocate(smaller)
            buffer.moveInitialize(from: old, count: count)
            slots = buffer
        }
        free(old, sizeClass)
        sizeClass = smaller
    }

    /// Releases the first `count` values and frees the buffer.
    static func destroy(_ slots: UnsafeMutablePointer<JSValue>, _ sizeClass: UInt8, initialized count: Int) {
        slots.deinitializeRegisters(count: count)
        free(slots, sizeClass)
    }
}
