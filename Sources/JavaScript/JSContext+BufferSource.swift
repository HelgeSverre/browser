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
        try perform { .object(try interpreter.makeUint8Array(copying: bytes)) }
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

    package func uint8ArrayByteLength(
        _ value: JSValue,
        operation: String,
        detachedAsEmpty: Bool = false
    ) throws -> Int {
        try perform {
            let source = try interpreter.uint8ArraySource(of: value, operation: operation)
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
            try interpreter.uint8ArraySource(of: value, operation: operation).replaceBytes(bytes, at: offset)
        }
    }
}
