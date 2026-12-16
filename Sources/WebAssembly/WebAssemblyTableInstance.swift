/// A table of nullable function or external references. A public handle keeps
/// the defining instance alive while its own slots hold weak local functions.
public final class WebAssemblyTableInstance {
    private final class Slots {
        weak var owner: AnyObject?
        weak var exported: WebAssemblyTableInstance?
        var values: [WebAssemblyValue] = []
    }

    public let element: WebAssemblyHeapType
    public let maximum: Int?
    public var count: Int { slots.values.count }
    package var identity: ObjectIdentifier { ObjectIdentifier(slots) }
    private let capacity: Int
    private let fuel: Int
    private let slots: Slots
    private let retainedOwner: AnyObject?

    public convenience init(
        element: WebAssemblyHeapType,
        minimum: Int,
        maximum: Int? = nil,
        limits: WebAssemblyExecutionLimits = .init()
    ) throws {
        var budget = WebAssemblyExecutionBudget(fuel: limits.fuel) { false }
        try self.init(
            element: element,
            minimum: minimum,
            maximum: maximum,
            limits: limits,
            owner: nil,
            budget: &budget
        )
    }

    init(
        element: WebAssemblyHeapType,
        minimum: Int,
        maximum: Int?,
        limits: WebAssemblyExecutionLimits,
        owner: AnyObject?,
        budget: inout WebAssemblyExecutionBudget
    ) throws {
        try WebAssemblyValueType.nullable(element).checkSupported()
        self.element = element
        self.maximum = maximum
        fuel = limits.fuel
        capacity = min(limits.maximumTableElements, maximum ?? Int(UInt32.max))
        guard minimum >= 0, minimum <= capacity, (maximum ?? 0) <= UInt32.max else {
            throw WebAssemblyLinkError.resourceLimit
        }
        slots = Slots()
        slots.owner = owner
        retainedOwner = nil
        let value: WebAssemblyValue = element == .function ? .function(nil) : .external(nil)
        _ = try grow(minimum, value: value, budget: &budget)
    }

    private init(exporting table: WebAssemblyTableInstance) {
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
        guard value.type == .nullable(element) else { throw WebAssemblyTrap.typeMismatch }
        return value.forStorage(in: slots.owner)
    }

    public func get(_ index: Int) throws -> WebAssemblyValue {
        try check(index, 1)
        return slots.values[index].resolved
    }

    public func set(_ index: Int, to value: WebAssemblyValue) throws {
        try check(index, 1)
        slots.values[index] = try stored(value)
    }

    @discardableResult
    public func grow(_ delta: Int, value: WebAssemblyValue) throws -> Int32 {
        var budget = WebAssemblyExecutionBudget(fuel: fuel) { Task.isCancelled }
        return try grow(delta, value: value, budget: &budget)
    }

    func grow(
        _ delta: Int,
        value: WebAssemblyValue,
        budget: inout WebAssemblyExecutionBudget
    ) throws -> Int32 {
        let oldSize = count
        guard delta >= 0, delta <= capacity - oldSize else { return -1 }
        let value = try stored(value)
        do {
            try budget.transfer(delta, chunkSize: 256) { range in
                slots.values.append(contentsOf: repeatElement(value, count: range.count))
            }
        } catch {
            slots.values.removeLast(count - oldSize)
            throw error
        }
        return Int32(truncatingIfNeeded: oldSize)
    }

    func fill(
        at destination: Int,
        value: WebAssemblyValue,
        count: Int,
        budget: inout WebAssemblyExecutionBudget
    ) throws {
        try check(destination, count)
        let value = try stored(value)
        try budget.transfer(count, chunkSize: 256) { range in
            for index in range { slots.values[destination + index] = value }
        }
    }

    func copy(
        to destination: Int,
        from source: Int,
        size: Int,
        count: Int,
        budget: inout WebAssemblyExecutionBudget,
        read: (Int) -> WebAssemblyValue
    ) throws {
        try check(destination, count)
        try checkRange(source, count: count, size: size, trap: .tableOutOfBounds)
        let backwards = destination > source
        try budget.transfer(count, chunkSize: 256) { range in
            for i in range {
                let offset = backwards ? count - 1 - i : i
                let value = read(source + offset)
                slots.values[destination + offset] = value.resolved.forStorage(in: slots.owner)
            }
        }
    }

    func copy(
        to destination: Int,
        from table: WebAssemblyTableInstance,
        at source: Int,
        count: Int,
        budget: inout WebAssemblyExecutionBudget
    ) throws {
        try copy(to: destination, from: source, size: table.count, count: count, budget: &budget) {
            table.slots.values[$0]
        }
    }
}
