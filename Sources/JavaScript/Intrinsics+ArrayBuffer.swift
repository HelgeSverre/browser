/// A host allocation has a fixed size until the host invalidates it. An invalidated
/// allocation returns nil for both its length and any attempted byte access.
package protocol JSArrayBufferBacking: AnyObject {
    var byteLength: Int? { get }
    func withBytes<Result>(_ access: (inout [UInt8]) throws -> Result) rethrows -> Result?
}

extension JSContext {
    package func makeArrayBuffer(sharing backing: any JSArrayBufferBacking, reusing cached: JSValue?) throws
        -> JSValue
    {
        try perform {
            if case .object(let object)? = cached, object.realm === interpreter.realm,
                object.arrayBuffer?.backing === backing
            {
                return .object(object)
            }
            let object = interpreter.makeObject(
                prototype: interpreter.arrayBufferPrototype,
                kind: .arrayBuffer
            )
            object.arrayBuffer = try JSArrayBuffer(sharing: backing)
            return .object(object)
        }
    }
}

/// Fixed-length storage retained by an ArrayBuffer and all of its views.
final class JSArrayBuffer {
    static let maximumByteLength = Int(JSInterpreter.maximumSafeInteger)

    private var ownedBasePointer: UnsafeMutableRawPointer?
    private var ownedCount = 0
    fileprivate let backing: (any JSArrayBufferBacking)?
    var isTransferable: Bool { backing == nil }

    /// Direct pointer to owned buffer storage when attached and not host-backed.
    /// Callers must respect `ownedByteLength` bounds.
    @inline(__always)
    var ownedBase: UnsafeMutableRawPointer? { ownedBasePointer }
    @inline(__always)
    var ownedByteLength: Int { ownedCount }

    private static func checkLength(_ length: Int) throws {
        guard (0...maximumByteLength).contains(length) else {
            throw JSError.range("ArrayBuffer byte length exceeds the supported limit")
        }
    }

    private static func checkAllocation(_ byteLength: Int) throws {
        try Self.checkLength(byteLength)
        guard byteLength <= JSInterpreter.maximumMaterializedBytes else {
            throw JSError.range("ArrayBuffer storage exceeds physical memory")
        }
    }

    private static func allocateOwned(byteLength: Int) -> UnsafeMutableRawPointer? {
        guard byteLength > 0 else { return UnsafeMutableRawPointer(bitPattern: 8) }
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: byteLength, alignment: 8)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: byteLength)
        return pointer
    }

    init(byteLength: Int) throws {
        try Self.checkAllocation(byteLength)
        ownedBasePointer = Self.allocateOwned(byteLength: byteLength)
        ownedCount = byteLength
        backing = nil
    }

    init(copying bytes: [UInt8]) throws {
        try Self.checkLength(bytes.count)
        let pointer = Self.allocateOwned(byteLength: bytes.count)
        if bytes.count > 0, let pointer {
            bytes.withUnsafeBytes { source in
                pointer.copyMemory(from: source.baseAddress!, byteCount: bytes.count)
            }
        }
        ownedBasePointer = pointer
        ownedCount = bytes.count
        backing = nil
    }

    init(sharing backing: any JSArrayBufferBacking) throws {
        guard let length = backing.byteLength else { throw JSError.type("ArrayBuffer is detached") }
        try Self.checkLength(length)
        ownedBasePointer = nil
        ownedCount = 0
        self.backing = backing
    }

    deinit {
        if ownedCount > 0 { ownedBasePointer?.deallocate() }
    }

    var byteLength: Int { ownedBasePointer != nil ? ownedCount : (backing?.byteLength ?? 0) }
    var isDetached: Bool { ownedBasePointer == nil && backing?.byteLength == nil }

    private func withBytes<Result>(_ access: (inout [UInt8]) throws -> Result) throws -> Result {
        if let pointer = ownedBasePointer {
            var copy =
                ownedCount > 0
                ? Array(
                    UnsafeBufferPointer(
                        start: pointer.assumingMemoryBound(to: UInt8.self),
                        count: ownedCount
                    )
                ) : []
            let result = try access(&copy)
            if ownedCount > 0, copy.count == ownedCount {
                copy.withUnsafeBytes { source in
                    pointer.copyMemory(from: source.baseAddress!, byteCount: ownedCount)
                }
            }
            return result
        }
        guard let result = try backing?.withBytes(access) else {
            throw JSError.type("ArrayBuffer is detached")
        }
        return result
    }

    func copiedBytes() throws -> [UInt8] {
        if let pointer = ownedBasePointer {
            guard ownedCount > 0 else { return [] }
            return Array(
                UnsafeBufferPointer(
                    start: pointer.assumingMemoryBound(to: UInt8.self),
                    count: ownedCount
                )
            )
        }
        return try withBytes { $0 }
    }

    func copiedBytes(in range: Range<Int>) throws -> [UInt8] {
        if let pointer = ownedBasePointer {
            guard range.lowerBound >= 0, range.upperBound <= ownedCount else {
                throw JSError.range("ArrayBuffer range is out of bounds")
            }
            guard !range.isEmpty else { return [] }
            return Array(
                UnsafeBufferPointer(
                    start: pointer.advanced(by: range.lowerBound).assumingMemoryBound(to: UInt8.self),
                    count: range.count
                )
            )
        }
        return try withBytes { bytes in
            guard range.lowerBound >= 0, range.upperBound <= bytes.count else {
                throw JSError.range("ArrayBuffer range is out of bounds")
            }
            return Array(bytes[range])
        }
    }

    /// Typed arrays use the platform's native byte order.
    @inline(__always)
    func integer<T: FixedWidthInteger & BitwiseCopyable>(at offset: Int, as type: T.Type) throws -> T {
        if let pointer = ownedBasePointer {
            guard offset >= 0, offset <= ownedCount - MemoryLayout<T>.size else {
                throw JSError.range("ArrayBuffer range is out of bounds")
            }
            return pointer.loadUnaligned(fromByteOffset: offset, as: type)
        }
        return try withBytes { bytes in
            guard offset >= 0, offset <= bytes.count - MemoryLayout<T>.size else {
                throw JSError.range("ArrayBuffer range is out of bounds")
            }
            return bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: type) }
        }
    }

    @inline(__always)
    func replaceInteger<T: FixedWidthInteger & BitwiseCopyable>(_ value: T, at offset: Int) throws {
        if let pointer = ownedBasePointer {
            guard offset >= 0, offset <= ownedCount - MemoryLayout<T>.size else {
                throw JSError.range("ArrayBuffer range is out of bounds")
            }
            pointer.storeBytes(of: value, toByteOffset: offset, as: T.self)
            return
        }
        try withBytes { bytes in
            guard offset >= 0, offset <= bytes.count - MemoryLayout<T>.size else {
                throw JSError.range("ArrayBuffer range is out of bounds")
            }
            bytes.withUnsafeMutableBytes { $0.storeBytes(of: value, toByteOffset: offset, as: T.self) }
        }
    }

    func replaceBytes(_ bytes: [UInt8], at offset: Int) throws {
        if let pointer = ownedBasePointer {
            guard offset >= 0, offset <= ownedCount, bytes.count <= ownedCount - offset else {
                throw JSError.range("ArrayBuffer range is out of bounds")
            }
            if !bytes.isEmpty {
                bytes.withUnsafeBytes { source in
                    pointer.advanced(by: offset).copyMemory(
                        from: source.baseAddress!,
                        byteCount: bytes.count
                    )
                }
            }
            return
        }
        try withBytes { target in
            guard offset >= 0, offset <= target.count, bytes.count <= target.count - offset else {
                throw JSError.range("ArrayBuffer range is out of bounds")
            }
            target.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
    }

    /// Repeat the first encoded element in place, doubling the filled prefix on each copy.
    func repeatPrefix(of range: Range<Int>, length: Int) throws {
        if let pointer = ownedBasePointer {
            guard range.lowerBound >= 0, range.upperBound <= ownedCount, length > 0, length <= range.count
            else { throw JSError.range("ArrayBuffer range is out of bounds") }
            let start = pointer.advanced(by: range.lowerBound).assumingMemoryBound(to: UInt8.self)
            var filled = length
            while filled < range.count {
                let count = min(filled, range.count - filled)
                start.advanced(by: filled).update(from: start, count: count)
                filled += count
            }
            return
        }
        try withBytes { bytes in
            guard range.lowerBound >= 0, range.upperBound <= bytes.count, length > 0, length <= range.count
            else { throw JSError.range("ArrayBuffer range is out of bounds") }
            bytes.withUnsafeMutableBufferPointer { buffer in
                let start = buffer.baseAddress!.advanced(by: range.lowerBound)
                var filled = length
                while filled < range.count {
                    let count = min(filled, range.count - filled)
                    start.advanced(by: filled).update(from: start, count: count)
                    filled += count
                }
            }
        }
    }

    /// Take ownership only after length conversion and allocation checks have succeeded.
    func transferBytes(toLength length: Int? = nil) throws -> [UInt8] {
        guard isTransferable else { throw JSError.type("ArrayBuffer is not transferable") }
        guard let pointer = ownedBasePointer else { throw JSError.type("ArrayBuffer is detached") }
        let targetLength = length ?? ownedCount
        if targetLength != ownedCount {
            try Self.checkAllocation(targetLength)
        }
        var result: [UInt8]
        if targetLength == 0 {
            result = []
        } else {
            let copyCount = min(ownedCount, targetLength)
            result = Array(repeating: 0, count: targetLength)
            if copyCount > 0 {
                result.withUnsafeMutableBytes { dest in
                    dest.baseAddress!.copyMemory(from: pointer, byteCount: copyCount)
                }
            }
        }
        detach()
        return result
    }

    func detach() {
        if ownedCount > 0 { ownedBasePointer?.deallocate() }
        ownedBasePointer = nil
        ownedCount = 0
    }
}

extension JSInterpreter {
    func makeArrayBuffer(copying bytes: [UInt8] = []) throws -> JSObject {
        let object = makeObject(prototype: arrayBufferPrototype, kind: .arrayBuffer)
        object.arrayBuffer = try JSArrayBuffer(copying: bytes)
        return object
    }

    func copiedArrayBufferBytes(_ value: JSValue) throws -> [UInt8] {
        try arrayBufferStorage(of: value, operation: "ArrayBuffer byte access").copiedBytes()
    }

    func replaceArrayBufferBytes(_ value: JSValue, with bytes: [UInt8], at offset: Int = 0) throws {
        try arrayBufferStorage(of: value, operation: "ArrayBuffer byte access")
            .replaceBytes(bytes, at: offset)
    }

    func detachArrayBuffer(_ value: JSValue) throws {
        let storage = try arrayBufferStorage(of: value, operation: "ArrayBuffer detachment")
        guard storage.isTransferable else { throw JSError.type("ArrayBuffer is not transferable") }
        storage.detach()
    }

    func arrayBufferStorage(of value: JSValue, operation: String) throws -> JSArrayBuffer {
        let object = try requireObject(value, operation)
        guard object.kind == .arrayBuffer, let storage = object.arrayBuffer else {
            throw JSError.type("\(operation) requires an ArrayBuffer")
        }
        return storage
    }

    func attachedArrayBuffer(of value: JSValue, operation: String) throws -> JSArrayBuffer {
        let storage = try arrayBufferStorage(of: value, operation: operation)
        guard !storage.isDetached else { throw JSError.type("ArrayBuffer is detached") }
        return storage
    }

    private func arrayBufferLength(_ value: JSValue, default defaultLength: Int = 0) throws -> Int {
        if case .undefined = value { return defaultLength }
        let length = try toIntegerOrInfinity(value)
        guard length.isFinite, length >= 0, length <= Double(JSArrayBuffer.maximumByteLength) else {
            throw JSError.range("invalid ArrayBuffer byte length")
        }
        return Int(length)
    }

    func installArrayBuffer() {
        let prototype = arrayBufferPrototype
        let constructor = constructor("ArrayBuffer", 1, prototype: prototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else { throw JSError.type("ArrayBuffer requires 'new'") }
            let object = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: newTarget, default: prototype),
                kind: .arrayBuffer
            )
            object.arrayBuffer = try JSArrayBuffer(byteLength: interpreter.arrayBufferLength(arguments.at(0)))
            return .object(object)
        }
        let byteLength = getter(prototype, "byteLength") { interpreter, this, _, _ in
            let storage = try interpreter.arrayBufferStorage(
                of: this,
                operation: "ArrayBuffer.prototype.byteLength"
            )
            return .number(Double(storage.byteLength))
        }
        prototype.defineOwn(
            "byteLength",
            JSProperty(slot: .accessor(getter: byteLength, setter: nil), writable: false, enumerable: false)
        )
        let detached = getter(prototype, "detached") { interpreter, this, _, _ in
            let storage = try interpreter.arrayBufferStorage(
                of: this,
                operation: "ArrayBuffer.prototype.detached"
            )
            return .boolean(storage.isDetached)
        }
        prototype.defineOwn(
            "detached",
            JSProperty(slot: .accessor(getter: detached, setter: nil), writable: false, enumerable: false)
        )
        // ArrayBufferCopyAndDetach has the same result for both methods on fixed-length buffers.
        for name in ["transfer", "transferToFixedLength"] {
            method(prototype, name, 0) { interpreter, this, arguments, _ in
                let source = try interpreter.arrayBufferStorage(
                    of: this,
                    operation: "ArrayBuffer.prototype.\(name)"
                )
                let length = try interpreter.arrayBufferLength(arguments.at(0), default: source.byteLength)
                let bytes = try source.transferBytes(toLength: length)
                return .object(try interpreter.makeArrayBuffer(copying: bytes))
            }
        }
        method(prototype, "slice", 2) { interpreter, this, arguments, _ in
            let sourceObject = try interpreter.requireObject(this, "ArrayBuffer.prototype.slice")
            let source = try interpreter.attachedArrayBuffer(
                of: this,
                operation: "ArrayBuffer.prototype.slice"
            )
            let length = Double(source.byteLength)
            let first = try interpreter.relativeIndex(arguments.at(0), length: length, fallback: 0)
            let final = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: length)
            let range = Int(first)..<Int(max(first, final))
            let species = try interpreter.speciesConstructor(sourceObject, default: constructor)
            guard
                case .object(let target) = try interpreter.construct(species, [.number(Double(range.count))])
            else {
                throw JSError.type("ArrayBuffer species constructor did not return an object")
            }
            guard target !== sourceObject else {
                throw JSError.type("ArrayBuffer species constructor returned the source buffer")
            }
            let destination = try interpreter.attachedArrayBuffer(
                of: .object(target),
                operation: "ArrayBuffer species constructor"
            )
            guard destination.byteLength >= range.count else {
                throw JSError.type("ArrayBuffer species constructor returned a buffer that is too small")
            }
            // Even an empty slice must detect a transfer during species construction.
            try destination.replaceBytes(source.copiedBytes(in: range), at: 0)
            return .object(target)
        }
        method(constructor, "isView", 1) { _, _, arguments, _ in
            guard case .object(let object) = arguments.at(0) else { return .boolean(false) }
            return .boolean(object.typedArray != nil || object.dataView != nil)
        }
        defineSpeciesGetter(on: constructor)
        defineTag(prototype, "ArrayBuffer")
    }
}
