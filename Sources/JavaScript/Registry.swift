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

    private var entries = UnsafeMutableBufferPointer<Value>(start: nil, count: 0)
    private(set) var count = 0
    /// Where the window starts.
    private var settledCount = 0
    private var compactionThreshold = JSRegistry.minimumCompactionThreshold
    /// The positions without an entry while a search drops one. That can run code of the embedding
    /// application, which can register others, start a cycle pass or close the realm.
    private var hole: Range<Int>?

    deinit {
        entries.baseAddress?.deinitialize(count: count)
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
            let ref = UnsafeRawPointer(base + index).load(as: Unmanaged<Value>.self)
            buffer.append(ref.retain())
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
            let ref = UnsafeRawPointer(base + index).load(as: Unmanaged<Value>.self)
            if ref._withUnsafeGuaranteedRef(include) {
                buffer.append(ref.retain())
            }
        }
    }

    /// Adds a value and takes over the reference of the caller. Drops nothing.
    @inline(__always)
    func append(_ value: Unmanaged<Value>) {
        if count == entries.count { grow() }
        (entries.baseAddress.unsafelyUnwrapped + count).initialize(to: value.takeRetainedValue())
        count += 1
    }

    @inline(never)
    private func grow() {
        let larger = UnsafeMutableBufferPointer<Value>.allocate(capacity: max(256, entries.count * 2))
        if let start = entries.baseAddress {
            larger.baseAddress.unsafelyUnwrapped.moveInitialize(from: start, count: count)
        }
        entries.deallocate()
        entries = larger
    }

    /// Drops the entries of the window that nothing else keeps alive.
    /// Returns the number of entries reclaimed from the recent window (excluding any triggered compaction).
    @discardableResult
    func dropRecent(allowSettle: Bool = true) -> Int {
        guard hole == nil else { return 0 }
        let wasFull = allowSettle && isWindowFull
        let dropped = search(from: settledCount)
        guard wasFull else { return dropped }
        settledCount = count
        if count >= compactionThreshold { compact() }
        return dropped
    }

    /// Settles an already-swept recent window without re-scanning `settledCount..<count`.
    func settleRecent() {
        guard hole == nil, isWindowFull else { return }
        settledCount = count
        if count >= compactionThreshold { compact() }
    }

    /// Drops all entries that nothing else keeps alive.
    func compact() {
        guard hole == nil else { return }
        // An entry can hold a newer one, which is then found dead only by another search.
        for _ in 0..<3 {
            let before = count
            search(from: 0)
            if count == before || count == 0 || before - count < before / 8 { break }
        }
        settle()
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
    private func search(from start: Int) -> Int {
        guard start < count else { return 0 }
        let end = count
        var first = end
        var index = end
        var cachedHeap: JSThreadHeap?
        while index > start {
            index -= 1
            // Dropping an entry can add others, and so replace the storage.
            let entry = entries.baseAddress.unsafelyUnwrapped + index
            if isKnownUniquelyReferenced(&entry.pointee) {
                hole = index..<first
                let dead = UnsafeRawPointer(entry).load(as: Unmanaged<Value>.self)
                Self.releaseDead(dead, heap: &cachedHeap)
                // Whoever has taken all entries has left nothing to search.
                guard hole != nil else { return 0 }
            } else {
                first -= 1
                if first != index {
                    (entries.baseAddress.unsafelyUnwrapped + first).moveInitialize(from: entry, count: 1)
                }
            }
        }
        let dropped = first - start
        if dropped != 0 {
            let base = entries.baseAddress.unsafelyUnwrapped
            (base + start).moveInitialize(from: base + first, count: count - first)
            count -= dropped
        }
        hole = nil
        return dropped
    }

    /// Releases or recycles a dead entry before `search(from:)` checks whether `hole` was cleared by
    /// re-entrant host code.
    @inline(__always)
    private static func releaseDead(_ dead: Unmanaged<Value>, heap: inout JSThreadHeap?) {
        if Value.self == JSScope.self {
            let scope = Unmanaged<JSScope>.fromOpaque(dead.toOpaque())
            if scope._withUnsafeGuaranteedRef({ !$0.hasResources }) {
                JSThreadHeap.keepScopeUnmanaged(scope)
                return
            }
        } else if Value.self == JSObject.self {
            let object = Unmanaged<JSObject>.fromOpaque(dead.toOpaque())
            if let realm = object._withUnsafeGuaranteedRef({ $0.isPoolable ? $0.realm : nil }),
                realm.allowsObjectPooling
            {
                let resolved =
                    heap
                    ?? {
                        let fetched = JSThreadHeap.unretained.takeUnretainedValue()
                        heap = fetched
                        return fetched
                    }()
                realm.recycleUnmanaged(object, in: resolved)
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
            for index in range { body(.passRetained((taken.baseAddress.unsafelyUnwrapped + index).move())) }
        }
        taken.deallocate()
    }
}
