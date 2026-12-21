/// A table of nullable function or external references. A public handle keeps
/// the defining instance alive while its own slots hold weak local functions.
public final class WebAssemblyTableInstance {
    private final class Slots {
        weak var owner: AnyObject?
        weak var exported: WebAssemblyTableInstance?
        static let pageSize = 256
        var pages: [[WebAssemblyValue]] = []
        var count = 0

        subscript(index: Int) -> WebAssemblyValue {
            get { pages[index / Self.pageSize][index % Self.pageSize] }
            set { pages[index / Self.pageSize][index % Self.pageSize] = newValue }
        }

        func append(_ value: WebAssemblyValue, count delta: Int, budget: WebAssemblyExecutionBudget) throws {
            let size = Self.pageSize
            let oldPages = pages.count
            let tail = min(oldPages * size - count, delta)
            let remaining = delta - tail
            // All full pages share the same initial values until the first write to each page.
            let page = Array(repeating: value, count: min(size, remaining))
            do {
                try budget.transfer(delta, chunkSize: size) { range in
                    let length = remaining - range.lowerBound
                    if length >= size {
                        pages.append(page)
                    } else if length > 0 {
                        pages.append(Array(page.prefix(length)))
                    }
                }
            } catch {
                pages.removeLast(pages.count - oldPages)
                throw error
            }
            // Preserve the old partial page until cancellation can no longer roll back growth.
            if tail > 0 { pages[oldPages - 1].append(contentsOf: repeatElement(value, count: tail)) }
            count += delta
        }
    }

    let definitions: [GCType]
    let nullable: Bool
    public let element: WebAssemblyHeapType
    public let maximum: UInt64?
    package let uses64BitAddresses: Bool
    public var count: Int { slots.count }
    package var identity: ObjectIdentifier { ObjectIdentifier(slots) }
    private let capacity: Int
    private let fuel: Int?
    private let slots: Slots
    private let retainedOwner: AnyObject?

    public convenience init(
        element: WebAssemblyHeapType,
        minimum: Int,
        maximum: Int? = nil,
        limits: WebAssemblyExecutionLimits = .init(),
        uses64BitAddresses: Bool = false
    ) throws {
        guard maximum.map({ $0 >= 0 }) ?? true else { throw WebAssemblyLinkError.resourceLimit }
        let budget = WebAssemblyExecutionBudget(fuel: limits.fuel) { false }
        try self.init(
            element: element,
            minimum: minimum,
            maximum: maximum.map(UInt64.init),
            limits: limits,
            uses64BitAddresses: uses64BitAddresses,
            owner: nil,
            budget: budget
        )
    }

    init(
        element: WebAssemblyHeapType,
        minimum: Int,
        maximum: UInt64?,
        limits: WebAssemblyExecutionLimits,
        uses64BitAddresses: Bool = false,
        owner: AnyObject?,
        definitions: [GCType] = [],
        nullable: Bool = true,
        initial: WebAssemblyValue? = nil,
        budget: WebAssemblyExecutionBudget
    ) throws {
        try WebAssemblyValueType.nullable(element).checkTypeIndex(count: definitions.count)
        self.definitions = definitions
        self.nullable = nullable
        self.uses64BitAddresses = uses64BitAddresses
        self.element = element
        self.maximum = maximum
        fuel = limits.fuel
        // The paged backing store exposes at most UInt32.max slots. Keep the
        // declared maximum intact for linking even when it exceeds host capacity.
        capacity = min(
            limits.maximumTableElements,
            Int(UInt32.max),
            maximum.map(Int.init(clamping:)) ?? Int.max
        )
        guard minimum >= 0, minimum <= capacity, uses64BitAddresses || (maximum ?? 0) <= UInt32.max else {
            throw WebAssemblyLinkError.resourceLimit
        }
        slots = Slots()
        slots.owner = owner
        retainedOwner = nil
        let value: WebAssemblyValue = initial ?? .null(element, types: definitions)
        _ = try grow(minimum, value: value, budget: budget)
    }

    private init(exporting table: WebAssemblyTableInstance) {
        uses64BitAddresses = table.uses64BitAddresses
        definitions = table.definitions
        nullable = table.nullable
        element = table.element
        maximum = table.maximum
        capacity = table.capacity
        fuel = table.fuel
        slots = table.slots
        retainedOwner = slots.owner
    }

    var exported: WebAssemblyTableInstance {
        guard slots.owner != nil, retainedOwner == nil else { return self }
        if let handle = slots.exported { return handle }
        let handle = WebAssemblyTableInstance(exporting: self)
        slots.exported = handle
        return handle
    }

    private func check(_ index: Int, _ length: Int) throws {
        try checkRange(index, count: length, size: count, trap: .tableOutOfBounds)
    }

    private func stored(_ value: WebAssemblyValue) throws -> WebAssemblyValue {
        guard value.matches(.ref(element, nullable: nullable), in: definitions) else {
            throw WebAssemblyTrap.typeMismatch
        }
        return value.forStorage(in: slots.owner)
    }

    public func get(_ index: Int) throws -> WebAssemblyValue {
        try check(index, 1)
        return slots[index].resolved
    }

    public func set(_ index: Int, to value: WebAssemblyValue) throws {
        try check(index, 1)
        slots[index] = try stored(value)
    }

    @discardableResult
    public func grow(_ delta: Int, value: WebAssemblyValue) throws -> Int32 {
        let budget = WebAssemblyExecutionBudget(fuel: fuel) { Task.isCancelled }
        return try grow(delta, value: value, budget: budget)
    }

    func grow(
        _ delta: Int,
        value: WebAssemblyValue,
        budget: WebAssemblyExecutionBudget
    ) throws -> Int32 {
        let oldSize = count
        guard delta >= 0, delta <= capacity - oldSize else { return -1 }
        try slots.append(stored(value), count: delta, budget: budget)
        return Int32(truncatingIfNeeded: oldSize)
    }

    func fill(
        at destination: Int,
        value: WebAssemblyValue,
        count: Int,
        budget: WebAssemblyExecutionBudget
    ) throws {
        try check(destination, count)
        let value = try stored(value)
        try budget.transfer(count, chunkSize: 256) { range in
            for index in range { slots[destination + index] = value }
        }
    }

    func copy(
        to destination: Int,
        from source: Int,
        size: Int,
        count: Int,
        budget: WebAssemblyExecutionBudget,
        read: (Int) -> WebAssemblyValue
    ) throws {
        try check(destination, count)
        try checkRange(source, count: count, size: size, trap: .tableOutOfBounds)
        let backwards = destination > source
        try budget.transfer(count, chunkSize: 256) { range in
            for i in range {
                let offset = backwards ? count - 1 - i : i
                let value = read(source + offset)
                slots[destination + offset] = value.resolved.forStorage(in: slots.owner)
            }
        }
    }

    func copy(
        to destination: Int,
        from table: WebAssemblyTableInstance,
        at source: Int,
        count: Int,
        budget: WebAssemblyExecutionBudget
    ) throws {
        try copy(to: destination, from: source, size: table.count, count: count, budget: budget) {
            table.slots[$0]
        }
    }
}
