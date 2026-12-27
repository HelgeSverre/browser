import Synchronization

/// The characters of a string that does not fit into a value: one byte for each if all are ASCII, and
/// UTF-16 code units otherwise.
///
/// The storage can have room behind the text of a string. A string that is made by adding to the text that
/// ends where the used part ends goes into that room, so a loop that adds to a string does not copy it
/// each time. Strings that share the storage see only their own part, which never changes.
final class JSTextStorage: ManagedBuffer<JSTextStorage.Header, UInt8> {
    struct Header {
        /// In bytes.
        let capacity: Int
        /// The storage holds the result of a concatenation, so another one can follow.
        let grows: Bool
        /// The bytes that belong to some string. Strings of several threads can share the storage, and
        /// only the one that moves this mark may write behind it. It is only read and written as an
        /// `Atomic`, which the header of a `ManagedBuffer` cannot hold.
        fileprivate var used: Int
    }

    @inline(__always)
    private var used: UnsafeMutablePointer<Atomic<Int>> {
        withUnsafeMutablePointerToHeader { header in
            UnsafeMutableRawPointer(header.pointer(to: \.used).unsafelyUnwrapped)
                .assumingMemoryBound(to: Atomic<Int>.self)
        }
    }

    /// Storage with `count` bytes that the caller writes before it hands out the first string.
    @inline(__always)
    static func make(count: Int, capacity: Int, grows: Bool = false) -> JSTextStorage {
        // The object and its header take 48 bytes, and memory comes in steps of 16.
        let room = (capacity + 15) & ~15
        let storage = create(minimumCapacity: room) { _ in
            Header(capacity: room, grows: grows, used: count)
        }
        return unsafeDowncast(storage, to: JSTextStorage.self)
    }

    /// The bytes stay where they are for as long as the storage lives.
    @inline(__always)
    var bytes: UnsafeMutablePointer<UInt8> { withUnsafeMutablePointerToElements { $0 } }

    @inline(__always)
    var units: UnsafeMutablePointer<UInt16> {
        UnsafeMutableRawPointer(bytes).assumingMemoryBound(to: UInt16.self)
    }

    /// Lets strings add to the storage behind the first `count` bytes.
    func endWriting(at count: Int) {
        used.pointee.store(count, ordering: .relaxed)
    }

    /// A storage for `added` more bytes behind the first `count`, which are the same as here. It is this one
    /// if it has the room and no other string uses it.
    @inline(__always)
    func extended(from count: Int, by added: Int) -> JSTextStorage {
        let total = count + added
        let hasRoom =
            total <= header.capacity
            && used.pointee.compareExchange(expected: count, desired: total, ordering: .relaxed).exchanged
        return hasRoom ? self : larger(count, total)
    }

    @inline(never)
    private func larger(_ count: Int, _ total: Int) -> JSTextStorage {
        // Most strings are complete after one concatenation or a few, so only the second one makes room.
        let storage = Self.make(count: total, capacity: header.grows ? total * 2 : total, grows: true)
        UnsafeMutableRawPointer(storage.bytes).copyMemory(from: bytes, byteCount: count)
        return storage
    }
}
