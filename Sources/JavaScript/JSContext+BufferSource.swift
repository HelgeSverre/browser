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

    /// Copies the bytes from an attached ArrayBuffer or view.
    package func bufferSourceBytes(_ value: JSValue, operation: String) throws -> [UInt8] {
        try perform { try interpreter.bufferSource(of: value, operation: operation).copiedBytes() }
    }

    /// Reports the byte capacity of an attached Uint8Array.
    package func uint8ArrayByteLength(_ value: JSValue, operation: String) throws -> Int {
        try perform { try interpreter.uint8ArraySource(of: value, operation: operation).byteLength }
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
