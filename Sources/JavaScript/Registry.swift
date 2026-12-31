/// One strong reference to each object or scope that a realm has to find again.
///
/// Strong references avoid the side tables of weak ones. Only the script thread changes a registry. A
/// host on another thread can release its own reference at any time, and the next look at the entry on
/// the script thread finds that it is the last one and drops it.
///
/// Most entries die young. The latest ones form a window, which is searched for dead entries now and
/// then. Those that survive a search of a full window are searched again when their number has doubled.
final class JSRegistry<Value: AnyObject> {
    /// Matches `JSRealm.searchInterval` so short-lived working sets stay in the recent window and
    /// are reclaimed in one linear sweep instead of settling into `compact()`.
    private static var windowSize: Int { 1024 }
    /// Keep compactions within per-realm / thread pool caps (4096 for scopes & objects) so dead
    /// entries recycle instead of overflowing into `deinit` / `malloc` / `madvise`.
    private static var minimumCompactionThreshold: Int {
        Value.self == JSScope.self ? 2048 : 4096
    }

    private var entries = UnsafeMutableBufferPointer<Unmanaged<Value>>(start: nil, count: 0)
    private(set) var count = 0
    /// Where the window starts.
    private var settledCount = 0
    private var compactionThreshold = JSRegistry.minimumCompactionThreshold
    /// The positions without an entry while a search drops one. That can run code of the embedding
    /// application, which can register others, start a cycle pass or close the realm.
    private var hole: Range<Int>?

    deinit {
        if let base = entries.baseAddress {
            for index in 0..<count { (base + index).pointee.release() }
        }
        entries.deallocate()
    }

    /// Whether it is time for `dropRecent`.
    @inline(__always)
    var isWindowFull: Bool { count - settledCount >= Self.windowSize }

    /// Whether there are un-settled entries in the recent window.
    @inline(__always)
    var hasRecentEntries: Bool { count > settledCount }

    /// Copies retained references to entries in the un-settled recent window so callers may safely
    /// trigger re-entrant releases while inspecting them.
    func snapshotRecent(into buffer: inout ContiguousArray<Unmanaged<Value>>) {
        buffer.removeAll(keepingCapacity: true)
        guard hole == nil, settledCount < count, let base = entries.baseAddress else { return }
        buffer.reserveCapacity(count - settledCount)
        for index in settledCount..<count {
            buffer.append((base + index).pointee.retain())
        }
    }

    /// Copies retained references to entries in the un-settled recent window that satisfy `include`
    /// so callers may safely trigger re-entrant releases while inspecting them.
    ///
    /// Skipped entries are inspected without retaining or releasing them. `include` must be a pure,
    /// non-reentrant predicate that does not mutate the registry or release entries.
    func snapshotRecent(
        where include: (Value) -> Bool,
        into buffer: inout ContiguousArray<Unmanaged<Value>>
    ) {
        buffer.removeAll(keepingCapacity: true)
        guard hole == nil, settledCount < count, let base = entries.baseAddress else { return }
        for index in settledCount..<count {
            let ref = (base + index).pointee
            if ref._withUnsafeGuaranteedRef(include) {
                buffer.append(ref.retain())
            }
        }
    }

    /// Adds a value and takes over the reference of the caller. Drops nothing.
    @inline(__always)
    func append(_ value: Unmanaged<Value>) {
        if count == entries.count { grow() }
        (entries.baseAddress.unsafelyUnwrapped + count).initialize(to: value)
        count += 1
    }

    @inline(never)
    private func grow() {
        let larger = UnsafeMutableBufferPointer<Unmanaged<Value>>.allocate(
            capacity: max(256, entries.count * 2)
        )
        if let start = entries.baseAddress {
            larger.baseAddress.unsafelyUnwrapped.initialize(from: start, count: count)
        }
        entries.deallocate()
        entries = larger
    }

    /// Drops the entries of the window that nothing else keeps alive.
    /// Returns the total number of entries reclaimed (including any triggered compaction).
    @discardableResult
    func dropRecent(
        allowSettle: Bool = true,
        realm: JSRealm? = nil,
        heap: JSThreadHeap? = nil
    ) -> Int {
        guard hole == nil else { return 0 }
        let wasFull = allowSettle && isWindowFull
        var dropped = search(from: settledCount, realm: realm, heap: heap)
        guard wasFull else { return dropped }
        // Only settle if at least half of the window survived; a small rolling live tail
        // (such as an in-progress loop's allocations) stays in the recent window so it is
        // reclaimed on the next sweep instead of aging into `compact()`.
        if count - settledCount >= Self.windowSize / 2 {
            settledCount = count
            if count >= compactionThreshold {
                dropped += compact(realm: realm, heap: heap)
            }
        }
        return dropped
    }

    /// Settles an already-swept recent window without re-scanning `settledCount..<count`.
    func settleRecent(realm: JSRealm? = nil, heap: JSThreadHeap? = nil) {
        guard hole == nil, isWindowFull else { return }
        if count - settledCount >= Self.windowSize / 2 {
            settledCount = count
            if count >= compactionThreshold { _ = compact(realm: realm, heap: heap) }
        }
    }

    /// Drops all entries that nothing else keeps alive.
    @discardableResult
    func compact(realm: JSRealm? = nil, heap: JSThreadHeap? = nil) -> Int {
        guard hole == nil else { return 0 }
        var totalDropped = 0
        // An entry can hold a newer one, which is then found dead only by another search.
        for _ in 0..<3 {
            let before = count
            totalDropped += search(from: 0, realm: realm, heap: heap)
            if count == before || count == 0 || before - count < before / 8 { break }
        }
        settle()
        return totalDropped
    }

    /// Takes the entries as they are for survivors.
    func settle() {
        settledCount = count
        compactionThreshold = max(Self.minimumCompactionThreshold, count * 2)
    }

    /// Goes from new to old, so that a container is dropped before what it holds. The survivors collect
    /// at the end of the range and then move down together.
    /// Returns the number of entries dropped from `start..<end` (or 0 if re-entrant code cleared the registry).
    @discardableResult
    private func search(from start: Int, realm: JSRealm?, heap: JSThreadHeap?) -> Int {
        guard start < count else { return 0 }
        let resolvedHeap = heap ?? JSThreadHeap.unretained.takeUnretainedValue()
        let end = count
        var first = end
        var index = end
        while index > start {
            index -= 1
            // Dropping an entry can add others, and so replace the storage.
            let entry = entries.baseAddress.unsafelyUnwrapped + index
            if entry.pointee.isOnlyReference {
                hole = index..<first
                let dead = entry.pointee
                Self.releaseDead(dead, realm: realm, heap: resolvedHeap)
                // Whoever has taken all entries has left nothing to search.
                guard hole != nil else {
                    resolvedHeap.drainIfNeeded()
                    return 0
                }
            } else {
                first -= 1
                if first != index {
                    (entries.baseAddress.unsafelyUnwrapped + first).pointee = entry.pointee
                }
            }
        }
        let dropped = first - start
        if dropped != 0 {
            let base = entries.baseAddress.unsafelyUnwrapped
            let survivors = count - first
            if survivors > 0 {
                (base + start).moveInitialize(from: base + first, count: survivors)
            }
            count -= dropped
        }
        hole = nil
        resolvedHeap.drainIfNeeded()
        return dropped
    }

    /// Releases or recycles a dead entry before `search(from:)` checks whether `hole` was cleared by
    /// re-entrant host code.
    @inline(__always)
    private static func releaseDead(
        _ dead: Unmanaged<Value>,
        realm: JSRealm?,
        heap: JSThreadHeap
    ) {
        if Value.self == JSScope.self {
            let scope = Unmanaged<JSScope>.fromOpaque(dead.toOpaque())
            if scope._withUnsafeGuaranteedRef({ !$0.hasResources }) {
                heap.keepScopeUnmanagedNoDrain(scope)
                return
            }
        } else if Value.self == JSObject.self {
            let object = Unmanaged<JSObject>.fromOpaque(dead.toOpaque())
            if let realm, realm.allowsObjectPooling {
                realm.recycleFromRegistry(object, in: heap)
                return
            }
        }
        dead.release()
    }

    /// Passes on every reference. A search that is running ends with this.
    func removeAll(_ body: (Unmanaged<Value>) -> Void) {
        let taken = entries
        let takenCount = count
        let hole = hole ?? count..<count
        self.hole = nil
        entries = UnsafeMutableBufferPointer(start: nil, count: 0)
        count = 0
        settledCount = 0
        for range in [0..<hole.lowerBound, hole.upperBound..<takenCount] {
            for index in range { body((taken.baseAddress.unsafelyUnwrapped + index).pointee) }
        }
        taken.deallocate()
    }
}
