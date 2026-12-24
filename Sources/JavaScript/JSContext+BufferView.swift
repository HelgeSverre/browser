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
}
