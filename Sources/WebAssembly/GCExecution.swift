extension WebAssemblyValue {
    var isNull: Bool {
        switch self {
        case .function(nil), .external(nil), .gc(nil), .exception(nil): true
        default: false
        }
    }
    static func null(_ heap: WebAssemblyHeapType, types: [GCType]) -> Self {
        switch types.top(heap) {
        case .function: .function(nil)
        case .external: .external(nil)
        case .exception: .exception(nil)
        default: .gc(nil)
        }
    }
    func matches(_ expected: WebAssemblyValueType, in types: [GCType]) -> Bool {
        guard case .reference(let ref) = expected else { return type == expected }
        if isNull {
            guard ref.isNullable else { return false }
            switch self {
            case .function: return types.top(ref.heapType) == .function
            case .external: return types.top(ref.heapType) == .external
            case .exception: return types.top(ref.heapType) == .exception
            default: return types.top(ref.heapType) == .any
            }
        }
        switch self {
        case .gc(let object?): return types.subtype(.indexed(object.index), ref.heapType, from: object.types)
        case .function(let f?):
            if ref.heapType == .function { return true }
            if case .guest(let owner, let index) = f.body {
                let d = owner.module.declarations
                return types.subtype(
                    .indexed(d.definedFunctionTypeIndices[index]),
                    ref.heapType,
                    from: d.definitions
                )
            }
            return false
        case .i31: return types.subtype(.i31, ref.heapType)
        case .exception: return types.subtype(.exception, ref.heapType)
        case .external: return ref.heapType == .external
        case .any: return ref.heapType == .any
        default: return false
        }
    }
    func packed(_ field: GCField, signed: Bool = false) -> Self {
        guard let width = field.packed, case .i32(let n) = self else { return self }
        let shift = 32 - width * 8
        return .i32(signed ? (n << shift) >> shift : n & (Int32.max >> (shift - 1)))
    }
}

extension Array where Element == WebAssemblyValue {
    mutating func popObject() throws -> WebAssemblyGCObject {
        guard case .gc(let obj?) = popLast() else { throw WebAssemblyTrap.nullReference }
        return obj
    }

    mutating func gc(_ op: GCOperation, instance: WebAssemblyInstance, budget: WebAssemblyExecutionBudget)
        throws
    {
        let types = instance.module.declarations.definitions
        let index = Int(op.index)
        let aux = Int(op.auxiliary)
        switch op.opcode {
        case 0, 1:
            let fields = types[index].fields
            var values: [Element] = []
            try budget.transfer(fields.count, chunkSize: 256) { range in
                for i in range {
                    let field = fields[i]
                    values.append(
                        op.opcode == 0
                            ? self[count - fields.count + i].packed(field)
                            : try Element(zero: field.value, types: types)
                    )
                }
            }
            if op.opcode == 0 { removeLast(fields.count) }
            append(.gc(.init(types: types, index: op.index, values: values)))
        case 2...5:
            let field = types[index].fields[aux]
            if op.opcode == 5 {
                let value = removeLast()
                try popObject()[aux] = value.packed(field)
            } else {
                let obj = try popObject()
                append(obj[aux].packed(field, signed: op.opcode == 3))
            }
        case 6...10:
            let field = types[index].fields[0]
            let size = op.opcode == 8 ? aux : try popAddress()
            if op.opcode < 8 {
                let value =
                    op.opcode == 6 ? removeLast().packed(field) : try Element(zero: field.value, types: types)
                try budget.consume(1 + size / 256)
                append(.gc(.init(types: types, index: op.index, values: [value], count: size)))
            } else if op.opcode == 8 {
                try budget.consume(1 + size / 256)
                let values = suffix(size).map { $0.packed(field) }
                removeLast(size)
                append(.gc(.init(types: types, index: op.index, values: values)))
            } else {
                let source = try popAddress()
                let values = try instance.storage.arrayValues(
                    op,
                    field: field,
                    source: source,
                    count: size,
                    budget: budget
                )
                append(.gc(.init(types: types, index: op.index, values: values)))
            }
        case 11...14:
            let field = types[index].fields[0]
            let value = op.opcode == 14 ? removeLast() : nil
            let i = try popAddress()
            let object = try popObject()
            try object.check(i)
            if let value {
                object[i] = value.packed(field)
            } else {
                append(object[i].packed(field, signed: op.opcode == 12))
            }
        case 15:
            let object = try popObject()
            append(.i32(Int32(truncatingIfNeeded: object.count)))
        case 16...19:
            let field = types[index].fields[0]
            let n = try popAddress()
            let fill = op.opcode == 16 ? removeLast().packed(field) : nil
            let src = op.opcode == 16 ? 0 : try popAddress()
            let other = op.opcode == 17 ? try popObject() : nil
            let dest = try popAddress()
            let object = try popObject()
            try object.check(dest, n)
            try other?.check(src, n)
            let values =
                op.opcode >= 18
                ? try instance.storage.arrayValues(op, field: field, source: src, count: n, budget: budget)
                : []
            let backwards = other === object && dest > src
            try budget.transfer(n, chunkSize: 256) { range in
                for i in range {
                    let j = backwards ? n - 1 - i : i
                    object[dest + j] = fill ?? other?[src + j] ?? values[j]
                }
            }
        case 20...23:
            let value = removeLast()
            let matches = value.isNull ? op.target.defaultable : value.matches(op.target, in: types)
            if op.opcode < 22 {
                append(.i32(matches ? 1 : 0))
            } else {
                guard matches else { throw WebAssemblyTrap.castFailure }
                append(value)
            }
        case 26:
            guard case .external(let ref) = removeLast() else { throw WebAssemblyTrap.typeMismatch }
            if let object = ref?.payload as? WebAssemblyGCObject {
                append(.gc(object))
            } else if let number = ref?.payload as? BoxedI31 {
                append(.i31(number.value))
            } else if let ref {
                append(.any(ref))
            } else {
                append(.gc(nil))
            }
        case 27:
            switch removeLast() {
            case .gc(let object?): append(.external(.init(payload: object)))
            case .i31(let n): append(.external(.init(payload: BoxedI31(n))))
            case .any(let ref): append(.external(ref))
            default: append(.external(nil))
            }
        case 28:
            let value = try popI32()
            append(.i31((value << 1) >> 1))
        case 29, 30:
            guard case .i31(let value) = removeLast() else { throw WebAssemblyTrap.nullReference }
            append(.i32(op.opcode == 29 ? value : value & Int32.max))
        default: throw WebAssemblyTrap.typeMismatch
        }
    }
}

package final class BoxedI31 {
    package let value: Int32
    package init(_ n: Int32) { value = n }
}
