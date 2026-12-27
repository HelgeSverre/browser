import Compression
import JavaScript
import zlib

/// Installs the WHATWG Compression Streams API (`CompressionStream` and `DecompressionStream`).
enum ScriptCompressionStreams {
    private enum Format: String {
        case gzip
        case deflate
        case deflateRaw = "deflate-raw"
        case brotli

        var zlibWindowBits: Int32? {
            switch self {
            case .gzip: 15 + 16
            case .deflate: 15
            case .deflateRaw: -15
            case .brotli: nil
            }
        }
    }

    private enum Mode {
        case compress
        case decompress
    }

    private protocol StreamTransform: AnyObject {
        func transform(
            _ input: [UInt8],
            shouldInterrupt: () -> Bool,
            emit: ([UInt8]) throws -> Void
        ) throws
        func flush(
            shouldInterrupt: () -> Bool,
            emit: ([UInt8]) throws -> Void
        ) throws
        func close()
    }

    private static func makeTransform(mode: Mode, format: Format) throws -> any StreamTransform {
        if let windowBits = format.zlibWindowBits {
            return try ZlibTransform(mode: mode, windowBits: windowBits)
        }
        return try BrotliTransform(mode: mode)
    }

    private final class ZlibTransform: StreamTransform {
        private static let chunkSize = 16_384

        private let mode: Mode
        private var stream = z_stream()
        private var active = false
        private var reachedEnd = false

        init(mode: Mode, windowBits: Int32) throws {
            self.mode = mode
            let status: Int32
            switch mode {
            case .compress:
                status = deflateInit2_(
                    &stream,
                    Z_DEFAULT_COMPRESSION,
                    Z_DEFLATED,
                    windowBits,
                    8,
                    Z_DEFAULT_STRATEGY,
                    ZLIB_VERSION,
                    Int32(MemoryLayout<z_stream>.size)
                )
            case .decompress:
                status = inflateInit2_(
                    &stream,
                    windowBits,
                    ZLIB_VERSION,
                    Int32(MemoryLayout<z_stream>.size)
                )
            }
            guard status == Z_OK else {
                let kind = mode == .compress ? "compression" : "decompression"
                throw JSError.type("Failed to initialize \(kind) stream")
            }
            active = true
        }

        deinit {
            close()
        }

        func close() {
            guard active else { return }
            active = false
            switch mode {
            case .compress: _ = deflateEnd(&stream)
            case .decompress: _ = inflateEnd(&stream)
            }
        }

        func transform(
            _ input: [UInt8],
            shouldInterrupt: () -> Bool,
            emit: ([UInt8]) throws -> Void
        ) throws {
            guard !input.isEmpty else { return }
            if mode == .decompress && reachedEnd {
                throw JSError.type("Unexpected trailing data after compressed stream")
            }
            guard active else {
                throw JSError.type("Stream is closed")
            }
            try input.withUnsafeBytes { rawInput in
                guard let base = rawInput.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                var offset = 0
                while offset < rawInput.count {
                    guard active else { return }
                    let sliceLength = min(rawInput.count - offset, Int(uInt.max))
                    let hasMoreInput = offset + sliceLength < rawInput.count
                    stream.next_in = UnsafeMutablePointer(mutating: base.advanced(by: offset))
                    stream.avail_in = uInt(sliceLength)
                    defer {
                        stream.next_in = nil
                        stream.avail_in = 0
                    }
                    try pump(
                        flushMode: Z_NO_FLUSH,
                        hasMoreInput: hasMoreInput,
                        shouldInterrupt: shouldInterrupt,
                        emit: emit
                    )
                    offset += sliceLength
                }
            }
        }

        func flush(
            shouldInterrupt: () -> Bool,
            emit: ([UInt8]) throws -> Void
        ) throws {
            if mode == .decompress && reachedEnd {
                close()
                return
            }
            guard active else { return }
            defer { close() }
            stream.next_in = nil
            stream.avail_in = 0
            try pump(
                flushMode: Z_FINISH,
                hasMoreInput: false,
                shouldInterrupt: shouldInterrupt,
                emit: emit
            )
            if mode == .decompress && !reachedEnd {
                throw JSError.type("Truncated compressed stream")
            }
        }

        private func pump(
            flushMode: Int32,
            hasMoreInput: Bool,
            shouldInterrupt: () -> Bool,
            emit: ([UInt8]) throws -> Void
        ) throws {
            var output = [UInt8](repeating: 0, count: Self.chunkSize)
            while true {
                guard active else { return }
                if shouldInterrupt() {
                    close()
                    throw JSError.budgetExceeded("Execution interrupted")
                }
                let (status, produced, availOut) = output.withUnsafeMutableBytes {
                    outRaw -> (Int32, Int, uInt) in
                    stream.next_out = outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    stream.avail_out = uInt(outRaw.count)
                    defer {
                        stream.next_out = nil
                        stream.avail_out = 0
                    }
                    let result =
                        mode == .compress
                        ? deflate(&stream, flushMode)
                        : inflate(&stream, flushMode)
                    return (result, outRaw.count - Int(stream.avail_out), stream.avail_out)
                }

                switch mode {
                case .compress:
                    switch status {
                    case Z_OK:
                        if produced > 0 { try emit(Array(output[..<produced])) }
                        if flushMode == Z_NO_FLUSH && stream.avail_in == 0 && availOut > 0 { return }
                        if flushMode == Z_FINISH && produced == 0 {
                            close()
                            throw JSError.type("Compression failed")
                        }
                    case Z_STREAM_END:
                        if produced > 0 { try emit(Array(output[..<produced])) }
                        return
                    case Z_BUF_ERROR:
                        if produced > 0 { try emit(Array(output[..<produced])) }
                        if flushMode == Z_NO_FLUSH && stream.avail_in == 0 { return }
                        if flushMode == Z_FINISH && availOut == 0 { continue }
                        close()
                        throw JSError.type("Compression failed")
                    default:
                        close()
                        throw JSError.type("Compression failed")
                    }
                case .decompress:
                    switch status {
                    case Z_OK:
                        if produced > 0 { try emit(Array(output[..<produced])) }
                        if stream.avail_in == 0 && availOut > 0 { return }
                    case Z_STREAM_END:
                        reachedEnd = true
                        if stream.avail_in > 0 || hasMoreInput {
                            close()
                            throw JSError.type("Unexpected trailing data after compressed stream")
                        }
                        close()
                        if produced > 0 { try emit(Array(output[..<produced])) }
                        return
                    case Z_BUF_ERROR:
                        if produced > 0 { try emit(Array(output[..<produced])) }
                        if flushMode == Z_FINISH {
                            if availOut == 0 { continue }
                            close()
                            throw JSError.type("Truncated compressed stream")
                        }
                        if stream.avail_in == 0 { return }
                        close()
                        throw JSError.type("Decompression failed")
                    default:
                        close()
                        throw JSError.type("Decompression failed")
                    }
                }
            }
        }
    }

    private final class BrotliTransform: StreamTransform {
        private static let chunkSize = 16_384

        private let mode: Mode
        private let stream: UnsafeMutablePointer<compression_stream>
        private var active = false
        private var reachedEnd = false

        init(mode: Mode) throws {
            self.mode = mode
            let pointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
            let operation =
                mode == .compress ? COMPRESSION_STREAM_ENCODE : COMPRESSION_STREAM_DECODE
            let status = compression_stream_init(pointer, operation, COMPRESSION_BROTLI)
            guard status == COMPRESSION_STATUS_OK else {
                pointer.deallocate()
                let kind = mode == .compress ? "compression" : "decompression"
                throw JSError.type("Failed to initialize \(kind) stream")
            }
            self.stream = pointer
            self.active = true
        }

        deinit {
            close()
            stream.deallocate()
        }

        func close() {
            guard active else { return }
            active = false
            _ = compression_stream_destroy(stream)
        }

        func transform(
            _ input: [UInt8],
            shouldInterrupt: () -> Bool,
            emit: ([UInt8]) throws -> Void
        ) throws {
            guard !input.isEmpty else { return }
            if mode == .decompress && reachedEnd {
                throw JSError.type("Unexpected trailing data after compressed stream")
            }
            guard active else {
                throw JSError.type("Stream is closed")
            }
            try input.withUnsafeBytes { rawInput in
                guard let base = rawInput.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return
                }
                stream.pointee.src_ptr = base
                stream.pointee.src_size = rawInput.count
                defer {
                    stream.pointee.src_size = 0
                }
                try pump(finalize: false, shouldInterrupt: shouldInterrupt, emit: emit)
            }
        }

        func flush(
            shouldInterrupt: () -> Bool,
            emit: ([UInt8]) throws -> Void
        ) throws {
            if mode == .decompress && reachedEnd {
                close()
                return
            }
            guard active else { return }
            defer { close() }
            var emptyByte: UInt8 = 0
            try withUnsafePointer(to: &emptyByte) { emptyPtr in
                stream.pointee.src_ptr = emptyPtr
                stream.pointee.src_size = 0
                try pump(finalize: true, shouldInterrupt: shouldInterrupt, emit: emit)
            }
            if mode == .decompress && !reachedEnd {
                throw JSError.type("Truncated compressed stream")
            }
        }

        private func pump(
            finalize: Bool,
            shouldInterrupt: () -> Bool,
            emit: ([UInt8]) throws -> Void
        ) throws {
            let flags = finalize ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            var output = [UInt8](repeating: 0, count: Self.chunkSize)
            while true {
                guard active else { return }
                if shouldInterrupt() {
                    close()
                    throw JSError.budgetExceeded("Execution interrupted")
                }
                let (status, produced, remainingOut) = output.withUnsafeMutableBytes {
                    outRaw -> (compression_status, Int, Int) in
                    let base = outRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    stream.pointee.dst_ptr = base
                    stream.pointee.dst_size = outRaw.count
                    let result = compression_stream_process(stream, flags)
                    return (result, outRaw.count - stream.pointee.dst_size, stream.pointee.dst_size)
                }

                switch mode {
                case .compress:
                    switch status {
                    case COMPRESSION_STATUS_OK:
                        if produced > 0 { try emit(Array(output[..<produced])) }
                        if !finalize && stream.pointee.src_size == 0 && remainingOut > 0 { return }
                        if finalize && produced == 0 && remainingOut > 0 {
                            close()
                            throw JSError.type("Compression failed")
                        }
                    case COMPRESSION_STATUS_END:
                        if produced > 0 { try emit(Array(output[..<produced])) }
                        return
                    default:
                        close()
                        throw JSError.type("Compression failed")
                    }
                case .decompress:
                    switch status {
                    case COMPRESSION_STATUS_OK:
                        if produced > 0 { try emit(Array(output[..<produced])) }
                        if stream.pointee.src_size == 0 && remainingOut > 0 { return }
                        if produced == 0 && remainingOut > 0 {
                            close()
                            throw JSError.type("Decompression failed")
                        }
                    case COMPRESSION_STATUS_END:
                        reachedEnd = true
                        if stream.pointee.src_size > 0 {
                            close()
                            throw JSError.type("Unexpected trailing data after compressed stream")
                        }
                        close()
                        if produced > 0 { try emit(Array(output[..<produced])) }
                        return
                    default:
                        close()
                        throw JSError.type("Decompression failed")
                    }
                }
            }
        }
    }

    static func install(in context: JSContext, endpoints: ScriptStreams.TransformEndpoints) {
        installInterface("CompressionStream", mode: .compress, in: context, endpoints: endpoints)
        installInterface("DecompressionStream", mode: .decompress, in: context, endpoints: endpoints)
    }

    private static func installInterface(
        _ name: String,
        mode: Mode,
        in context: JSContext,
        endpoints: ScriptStreams.TransformEndpoints
    ) {
        let readable = JSHostSlot("readable")
        let writable = JSHostSlot("writable")
        let interface = context.installHostInterface(name, length: 1) { [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            guard let formatArgument = args.first else {
                throw JSError.type("\(name) requires a format argument")
            }
            let label = try context.string(formatArgument)
            guard let format = Format(rawValue: label) else {
                throw JSError.type("Unsupported compression format '\(label)'")
            }
            let codec = try makeTransform(mode: mode, format: format)
            let transform = context.makeHostFunction("transform", length: 2) { [weak context] args in
                guard let context else { throw JSError.host("Context closed") }
                let chunk = args.first ?? .undefined
                let bytes = try context.bufferSourceBytes(chunk, operation: name)
                let stream: ScriptStream = try ScriptStreams.state(args.dropFirst().first ?? .undefined)
                try codec.transform(bytes, shouldInterrupt: { context.interruptionRequested }) { output in
                    let array = try context.makeUint8Array(copying: output)
                    try stream.enqueue(array)
                }
                return .undefined
            }
            let flush = context.makeHostFunction("flush", length: 1) { [weak context] args in
                guard let context else { throw JSError.host("Context closed") }
                let stream: ScriptStream = try ScriptStreams.state(args.first ?? .undefined)
                try codec.flush(shouldInterrupt: { context.interruptionRequested }) { output in
                    let array = try context.makeUint8Array(copying: output)
                    try stream.enqueue(array)
                }
                return .undefined
            }
            let cancel = context.makeHostFunction("cancel", length: 1) { _ in
                codec.close()
                return .undefined
            }
            let transformer = context.frozenRecord([
                ("transform", .object(transform)),
                ("flush", .object(flush)),
                ("cancel", .object(cancel)),
            ])
            do {
                try endpoints.attach(
                    to: object,
                    readable: readable,
                    writable: writable,
                    arguments: [.object(transformer)],
                    in: context
                )
            } catch {
                codec.close()
                throw error
            }
        }
        interface.getter("readable") { try ScriptStreams.slotValue(readable, of: $0) }
        interface.getter("writable") { try ScriptStreams.slotValue(writable, of: $0) }
    }
}
