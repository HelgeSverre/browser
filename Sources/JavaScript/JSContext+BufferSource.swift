extension JSContext {
    /// Invalidates the host's old buffer and all its views when replacing backing storage.
    package func detachArrayBuffer(_ value: JSValue) throws {
        try perform {
            guard case .object(let object) = value, object.realm === interpreter.realm else {
                throw JSError.type("ArrayBuffer detachment requires a buffer from this context")
            }
            try interpreter.detachArrayBuffer(value)
        }
    }

    /// The largest byte sequence accepted by fixed-length buffer-backed APIs.
    package var maximumBufferSourceByteLength: Int { JSArrayBuffer.maximumByteLength }

    /// Produces an owned Uint8Array from bytes supplied by a host binding.
    package func makeUint8Array(copying bytes: [UInt8]) throws -> JSValue {
        try perform { .object(try interpreter.makeTypedArray(.uint8, copying: bytes)) }
    }

    package func makeUint8ClampedArray(copying bytes: [UInt8]) throws -> JSValue {
        try perform { .object(try interpreter.makeTypedArray(.uint8Clamped, copying: bytes)) }
    }

    package func uint8ClampedArrayBytes(_ value: JSValue, operation: String) throws -> [UInt8] {
        try perform {
            try interpreter.typedArraySource(.uint8Clamped, of: value, operation: operation).copiedBytes()
        }
    }

    /// Check the argument type separately when later conversions may modify the buffer.
    package func validateBufferSource(_ value: JSValue, operation: String) throws {
        _ = try perform { try interpreter.bufferSource(of: value, operation: operation) }
    }

    /// Copy the bytes of an ArrayBuffer or view. Web IDL treats detached sources as empty.
    package func bufferSourceBytes(
        _ value: JSValue,
        operation: String,
        detachedAsEmpty: Bool = false
    ) throws -> [UInt8] {
        try perform {
            let source = try interpreter.bufferSource(of: value, operation: operation)
            if detachedAsEmpty && source.buffer.isDetached { return [] }
            return try source.copiedBytes()
        }
    }

    /// Fill an ArrayBuffer or a view without writing outside its visible byte range.
    package func fillBufferSource(
        _ value: JSValue,
        operation: String,
        bytes: (Int) throws -> [UInt8]
    ) throws -> Int {
        try perform {
            let source = try interpreter.bufferSource(of: value, operation: operation)
            guard !source.buffer.isDetached else { throw JSError.type("ArrayBuffer is detached") }
            let result = try bytes(source.byteLength)
            try source.replaceBytes(result)
            return result.count
        }
    }

    package func uint8ArrayByteLength(
        _ value: JSValue,
        operation: String,
        detachedAsEmpty: Bool = false
    ) throws -> Int {
        try perform {
            let source = try interpreter.typedArraySource(.uint8, of: value, operation: operation)
            if !source.buffer.isDetached { return source.byteLength }
            if detachedAsEmpty { return 0 }
            throw JSError.type("ArrayBuffer is detached")
        }
    }

    /// Replaces a bounded range in an attached Uint8Array.
    package func replaceUint8ArrayBytes(
        _ bytes: [UInt8],
        in value: JSValue,
        at offset: Int,
        operation: String
    ) throws {
        try perform {
            try interpreter.typedArraySource(.uint8, of: value, operation: operation).replaceBytes(
                bytes,
                at: offset
            )
        }
    }
}

extension JSValue {
    /// Web IDL overload selection uses the intrinsic typed array brand even
    /// when a later argument conversion detaches the backing buffer.
    package var typedArrayKind: JSTypedElementKind? {
        guard case .object(let object) = self else { return nil }
        return object.typedArray?.elementKind
    }
}
