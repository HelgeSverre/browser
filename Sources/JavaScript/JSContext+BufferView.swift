/// Intrinsic view metadata. Accessors and constructors supplied by script must
/// not participate when a host operation transfers and reconstructs a view.
package struct JSBufferView {
    package typealias Kind = JSStructuredCloneNode.ViewKind

    package let kind: Kind
    fileprivate let source: JSBufferSource
    package let bufferByteLength: Int

    package var byteOffset: Int { source.byteOffset }
    package var byteLength: Int { source.byteLength }

    package var elementSize: Int {
        switch kind {
        case .typedArray(let kind): kind.byteWidth
        case .dataView: 1
        }
    }

    /// Take ownership of the entire buffer, including bytes outside the view.
    package func transfer() throws -> [UInt8] {
        try source.buffer.transferBytes()
    }

    /// Copy bytes inside the view without touching bytes outside its range.
    package func copiedBytes() throws -> [UInt8] {
        try source.copiedBytes()
    }

    /// Borrow bytes inside the view without copying for owned buffer storage.
    /// `body` must not re-enter JavaScript or detach/resize the backing buffer.
    package func withUnsafeBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) throws -> Result {
        try source.withUnsafeBytes(body)
    }

    /// Replace bytes inside the view starting at `offset` bytes from the view's start.
    package func replaceBytes(_ bytes: [UInt8], at offset: Int = 0) throws {
        try source.replaceBytes(bytes, at: offset)
    }
}

extension JSContext {
    package func bufferView(_ value: JSValue) throws -> JSBufferView {
        try perform {
            let object = try interpreter.bufferObject(of: value, operation: "ArrayBufferView")
            let kind: JSBufferView.Kind
            if let view = object.typedArray {
                kind = .typedArray(view.elementKind)
            } else if object.dataView != nil {
                kind = .dataView
            } else {
                throw JSError.type("Expected an ArrayBufferView")
            }
            let source = try interpreter.bufferSource(of: value, operation: "ArrayBufferView")
            guard !source.buffer.isDetached else { throw JSError.type("ArrayBuffer is detached") }
            return JSBufferView(kind: kind, source: source, bufferByteLength: source.buffer.byteLength)
        }
    }

    package func makeBufferView(
        _ kind: JSBufferView.Kind,
        bytes: [UInt8],
        byteOffset: Int,
        byteLength: Int
    ) throws -> JSValue {
        try perform {
            let buffer = try interpreter.makeArrayBuffer(copying: bytes)
            switch kind {
            case .typedArray(let type):
                guard byteOffset.isMultiple(of: type.byteWidth), byteLength.isMultiple(of: type.byteWidth)
                else { throw JSError.range("Unaligned typed array view") }
                return .object(
                    try interpreter.makeTypedArray(
                        type,
                        bufferObject: buffer,
                        byteOffset: byteOffset,
                        length: byteLength / type.byteWidth
                    )
                )
            case .dataView:
                return .object(
                    try interpreter.makeDataView(
                        bufferObject: buffer,
                        byteOffset: byteOffset,
                        byteLength: byteLength
                    )
                )
            }
        }
    }

    package func allocateBufferBytes(_ count: Int) throws -> [UInt8] {
        try perform { try JSArrayBuffer(byteLength: count).copiedBytes() }
    }

    /// Borrows the raw bytes of a fixed-length typed array matching `kind` without copying.
    /// Returns `nil` when `value` is not a typed array of `kind`.
    /// `body` must not re-enter JavaScript or detach/resize the backing buffer.
    package func withTypedArrayBytes<Result>(
        _ value: JSValue,
        kind: JSTypedElementKind,
        operation: String = "TypedArray",
        _ body: (UnsafeRawBufferPointer) throws -> Result
    ) throws -> Result? {
        try perform {
            guard case .object(let object) = value, let view = object.typedArray,
                view.elementKind == kind
            else {
                return nil
            }
            guard !view.buffer.isResizable else {
                throw JSError.type("\(operation) requires a buffer with a fixed length")
            }
            guard !view.buffer.isDetached else {
                throw JSError.type("ArrayBuffer is detached")
            }
            return try view.buffer.withUnsafeBytes(
                in: view.byteOffset..<(view.byteOffset + view.byteLength),
                body
            )
        }
    }

    /// Borrows the raw bytes of a fixed-length ArrayBuffer, TypedArray, or DataView without copying.
    /// Passes `(bytes, elementSize, isView)` to `body`.
    /// `body` must not re-enter JavaScript or detach/resize the backing buffer.
    package func withBufferSourceBytes<Result>(
        _ value: JSValue,
        operation: String,
        _ body: (UnsafeRawBufferPointer, Int, Bool) throws -> Result
    ) throws -> Result {
        try perform {
            let object = try interpreter.bufferObject(of: value, operation: operation)
            if let buffer = object.arrayBuffer {
                guard !buffer.isResizable else {
                    throw JSError.type("\(operation) requires a buffer with a fixed length")
                }
                guard !buffer.isDetached else {
                    throw JSError.type("ArrayBuffer is detached")
                }
                return try buffer.withUnsafeBytes(in: 0..<buffer.byteLength) { raw in
                    try body(raw, 1, false)
                }
            }
            if let view = object.typedArray {
                guard !view.buffer.isResizable else {
                    throw JSError.type("\(operation) requires a buffer with a fixed length")
                }
                guard !view.buffer.isDetached else {
                    throw JSError.type("ArrayBuffer is detached")
                }
                return try view.buffer.withUnsafeBytes(
                    in: view.byteOffset..<(view.byteOffset + view.byteLength)
                ) { raw in
                    try body(raw, view.elementKind.byteWidth, true)
                }
            }
            if let view = object.dataView {
                guard !view.buffer.isResizable else {
                    throw JSError.type("\(operation) requires a buffer with a fixed length")
                }
                guard !view.buffer.isDetached else {
                    throw JSError.type("ArrayBuffer is detached")
                }
                return try view.buffer.withUnsafeBytes(
                    in: view.byteOffset..<(view.byteOffset + view.byteLength)
                ) { raw in
                    try body(raw, 1, true)
                }
            }
            throw JSError.type("\(operation) requires an ArrayBuffer or view")
        }
    }
}
