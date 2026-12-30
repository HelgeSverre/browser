struct GCField: Sendable, Equatable {
    let value: WebAssemblyValueType
    let packed: Int?
    let mutable: Bool
    var width: Int? {
        if let packed { return packed }
        switch value {
        case .i32, .f32: return 4
        case .i64, .f64: return 8
        case .v128: return 16
        default: return nil
        }
    }
}

struct GCType: Sendable, Equatable {
    let kind: WebAssemblyHeapType
    let fields: [GCField]
    let signature: WebAssemblyFunctionType
    let final: Bool
    let parent: UInt32?
    var describes: UInt32?
    var descriptor: UInt32?
    var group: Range<Int> = 0..<0
}

extension WebAssemblyValueType {
    static func ref(_ heap: WebAssemblyHeapType, nullable: Bool = false) -> Self {
        .reference(.init(isNullable: nullable, heapType: heap))
    }
    var defaultable: Bool {
        if case .reference(let ref) = self { return ref.isNullable }
        return true
    }
}

extension BinaryReader {
    mutating func readTypes(limits: WebAssemblyDecodingLimits) throws -> [GCType] {
        let groups: [[GCType]] = try readVector(limits: limits) { reader in
            let form = try reader.readByte(or: .truncatedSectionContents)
            if form == 0x4e { return try reader.readVector(limits: limits) { try $0.subtype(nil, limits) } }
            return [try reader.subtype(form, limits)]
        }
        var types: [GCType] = []
        for group in groups {
            let range = types.count..<(types.count + group.count)
            guard range.upperBound <= limits.maximumVectorLength else {
                throw WebAssemblyBinaryError.vectorLengthExceedsLimit(
                    actual: range.upperBound,
                    limit: limits.maximumVectorLength
                )
            }
            for var type in group {
                type.group = range
                for value in type.signature.parameters + type.signature.results + type.fields.map(\.value) {
                    try value.checkTypeIndex(count: range.upperBound)
                }
                types.append(type)
            }
        }
        for (i, t) in types.enumerated() {
            if let p = t.parent {
                guard p < i, !types[Int(p)].final, types.validSubtype(t, of: types[Int(p)]) else {
                    throw WebAssemblyBinaryError.invalidTypeIndex(p)
                }
            }
            // The two ends of a descriptor edge must be in this group, with
            // the described struct first. A middle struct can have both links.
            if let earlier = t.describes {
                guard t.kind == .structure, earlier < i, earlier >= t.group.lowerBound,
                    types[Int(earlier)].descriptor.map(Int.init) == i
                else { throw WebAssemblyBinaryError.invalidTypeIndex(earlier) }
            }
            if let later = t.descriptor {
                guard t.kind == .structure, later > i, later < t.group.upperBound else {
                    throw WebAssemblyBinaryError.invalidTypeIndex(later)
                }
                let other = types[Int(later)]
                guard other.describes.map(Int.init) == i, other.final == t.final,
                    (other.parent == nil) == (t.parent == nil)
                else { throw WebAssemblyBinaryError.invalidTypeIndex(later) }
                // The direct parents must form the same pair, possibly via
                // structurally equivalent declarations in different groups.
                if let parent = t.parent, let peer = other.parent {
                    guard let expected = types[Int(parent)].descriptor,
                        peer == expected || types.equivalent(peer, to: expected, in: types)
                    else { throw WebAssemblyBinaryError.invalidTypeIndex(peer) }
                }
            }
        }
        return types
    }

    private mutating func subtype(_ first: UInt8?, _ limits: WebAssemblyDecodingLimits) throws -> GCType {
        var form = try first ?? readByte(or: .truncatedSectionContents)
        let final = form != 0x50
        var parent: UInt32?
        if form == 0x50 || form == 0x4f {
            let count = try readUnsignedLEB32()
            guard count <= 1 else { throw WebAssemblyBinaryError.invalidTypeIndex(count) }
            if count != 0 { parent = try readUnsignedLEB32() }
            form = try readByte(or: .truncatedSectionContents)
        }
        var describes: UInt32?
        var descriptor: UInt32?
        if form == 0x4c {
            describes = try readUnsignedLEB32()
            form = try readByte(or: .truncatedSectionContents)
        }
        if form == 0x4d {
            descriptor = try readUnsignedLEB32()
            form = try readByte(or: .truncatedSectionContents)
        }
        let kind: WebAssemblyHeapType
        var fields: [GCField] = []
        var signature = WebAssemblyFunctionType(parameters: [], results: [])
        switch form {
        case 0x60:
            kind = .function
            signature = try readFunctionType(limits: limits)
        case 0x5e:
            kind = .array
            fields = [try field()]
        case 0x5f:
            kind = .structure
            fields = try readVector(limits: limits) { try $0.field() }
        default: throw WebAssemblyBinaryError.unsupportedCompositeType(form)
        }
        return GCType(
            kind: kind,
            fields: fields,
            signature: signature,
            final: final,
            parent: parent,
            describes: describes,
            descriptor: descriptor
        )
    }

    private mutating func field() throws -> GCField {
        let first = try readByte(or: .truncatedSectionContents)
        let packed: Int? = first == 0x78 ? 1 : first == 0x77 ? 2 : nil
        let value: WebAssemblyValueType = packed != nil ? .i32 : try readValueType(firstByte: first)
        let mutable = try readByte(or: .truncatedSectionContents)
        guard mutable < 2 else { throw WebAssemblyBinaryError.invalidInitializerType }
        return GCField(value: value, packed: packed, mutable: mutable == 1)
    }
}

extension Array where Element == GCType {
    typealias Heap = WebAssemblyHeapType
    typealias Value = WebAssemblyValueType

    func kind(_ heap: Heap) -> Heap {
        if case .indexed(let i) = heap, i < count { return self[Int(i)].kind }
        return heap
    }

    func top(_ heap: Heap) -> Heap {
        switch kind(heap) {
        case .function, .noFunction: return .function
        case .external, .noExternal: return .external
        case .exception, .noException: return .exception
        default: return .any
        }
    }

    func accepts(_ expected: Value, _ actual: Value, from source: [GCType]? = nil) -> Bool {
        guard case .reference(let a) = actual, case .reference(let b) = expected else {
            return actual == expected
        }
        if a.heapType == .bottomReference { return true }
        return (!a.isNullable || b.isNullable) && subtype(a.heapType, b.heapType, from: source)
    }

    func subtype(_ actual: Heap, _ expected: Heap, from source: [GCType]? = nil) -> Bool {
        let origin = source ?? self
        guard origin.top(actual) == top(expected) else { return false }
        if expected == top(expected) { return true }
        switch actual {
        case .none, .noFunction, .noExternal, .noException: return true
        default: break
        }
        if case .indexed(let b) = expected {
            var cursor = actual
            while case .indexed(let a) = cursor, a < origin.count {
                if source == nil && a == b || equivalent(b, to: a, in: origin) { return true }
                guard let next = origin[Int(a)].parent, next < a else { break }
                cursor = .indexed(next)
            }
            return false
        }
        let k = origin.kind(actual)
        return k == expected || expected == .equality && (k == .i31 || k == .array || k == .structure)
    }

    // Compare entire recursive groups, with intra-group references relative to
    // the group start. Earlier groups form a DAG, traversed without recursion.
    func equivalent(_ lhs: UInt32, to rhs: UInt32, in other: [GCType]) -> Bool {
        var pending = [(lhs, rhs)]
        var seen = Set<UInt64>()
        while let (l, r) = pending.popLast() {
            guard l < count, r < other.count else { return false }
            let a = self[Int(l)].group
            let b = other[Int(r)].group
            guard a.count == b.count, Int(l) - a.lowerBound == Int(r) - b.lowerBound else { return false }
            if !seen.insert(UInt64(a.lowerBound) << 32 | UInt64(b.lowerBound)).inserted { continue }
            func pair(_ x: UInt32, _ y: UInt32) -> Bool {
                if x >= a.lowerBound || y >= b.lowerBound {
                    return Int(x) - a.lowerBound == Int(y) - b.lowerBound
                }
                pending.append((x, y))
                return true
            }
            func sameLink(_ x: UInt32?, _ y: UInt32?) -> Bool {
                if let x, let y { return pair(x, y) }
                return x == y
            }
            func same(_ x: Value, _ y: Value) -> Bool {
                if case .reference(let u) = x, case .reference(let v) = y, case .indexed(let i) = u.heapType,
                    case .indexed(let j) = v.heapType
                {
                    return u.isNullable == v.isNullable && pair(i, j)
                }
                return x == y
            }
            for (i, j) in zip(a, b) {
                let x = self[i]
                let y = other[j]
                guard x.kind == y.kind, x.final == y.final, sameLink(x.parent, y.parent),
                    sameLink(x.describes, y.describes), sameLink(x.descriptor, y.descriptor),
                    x.signature.parameters.elementsEqual(y.signature.parameters, by: same),
                    x.signature.results.elementsEqual(y.signature.results, by: same),
                    x.fields.elementsEqual(
                        y.fields,
                        by: { $0.packed == $1.packed && $0.mutable == $1.mutable && same($0.value, $1.value) }
                    )
                else { return false }
            }
        }
        return true
    }

    fileprivate func validSubtype(_ child: GCType, of base: GCType) -> Bool {
        guard child.kind == base.kind, child.fields.count >= base.fields.count,
            (child.describes == nil) == (base.describes == nil),
            (child.descriptor == nil) == (base.descriptor == nil),
            child.signature.parameters.elementsEqual(base.signature.parameters, by: { accepts($0, $1) }),
            child.signature.results.elementsEqual(base.signature.results, by: { accepts($1, $0) })
        else { return false }
        return zip(child.fields, base.fields).allSatisfy { c, b in
            c.mutable == b.mutable && c.packed == b.packed && accepts(b.value, c.value)
                && (!b.mutable || accepts(c.value, b.value))
        }
    }
}
