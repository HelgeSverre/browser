import CryptoKit
import Foundation

/// RFC 6455 WebSocket opcodes.
public enum WebSocketOpcode: UInt8, Sendable, Equatable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA

    public var isControl: Bool { rawValue >= 0x8 }
}

/// Errors produced while decoding RFC 6455 frames or messages.
public enum WebSocketCodecError: Error, Sendable, Equatable {
    case reservedBitsSet(UInt8)
    case invalidOpcode(UInt8)
    case fragmentedControlFrame
    case controlFrameTooLarge(UInt64)
    case invalidPayloadLengthEncoding
    case unexpectedContinuation
    case unexpectedDataFrameWhileFragmented
    case unmaskedClientFrame
    case invalidClosePayload
    case invalidUTF8
    case lengthOverflow
    case messageTooLarge
}

/// A single decoded or outgoing RFC 6455 frame.
public struct WebSocketFrame: Sendable, Equatable {
    public let fin: Bool
    public let opcode: WebSocketOpcode
    public let masked: Bool
    public let payload: Data

    public init(
        fin: Bool = true,
        opcode: WebSocketOpcode,
        masked: Bool = false,
        payload: Data = Data()
    ) {
        self.fin = fin
        self.opcode = opcode
        self.masked = masked
        self.payload = payload
    }
}

/// A complete reassembled WebSocket message (or control frame).
public enum WebSocketMessage: Sendable, Equatable {
    case text(String)
    case binary(Data)
    case ping(Data)
    case pong(Data)
    case close(code: UInt16, reason: String)
}

/// RFC 6455 frame encoder and opening-handshake helpers.
public enum WebSocketCodec {
    public static let magicGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    /// Computes the RFC 6455 `Sec-WebSocket-Accept` response header value for a client key.
    public static func acceptKey(for clientKey: String) -> String {
        let trimmed = clientKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let combined = trimmed + magicGUID
        let digest = Insecure.SHA1.hash(data: Data(combined.utf8))
        return Data(digest).base64EncodedString()
    }

    /// Serializes the HTTP/1.1 `101 Switching Protocols` response for a WebSocket upgrade.
    public static func encodeHandshakeResponse(
        acceptKey: String,
        protocolName: String? = nil
    ) -> Data {
        var response = "HTTP/1.1 101 Switching Protocols\r\n"
        response += "Upgrade: websocket\r\n"
        response += "Connection: Upgrade\r\n"
        response += "Sec-WebSocket-Accept: \(acceptKey)\r\n"
        if let protocolName, !protocolName.isEmpty {
            response += "Sec-WebSocket-Protocol: \(protocolName)\r\n"
        }
        response += "\r\n"
        return Data(response.utf8)
    }

    /// Encodes a single RFC 6455 frame. Server-to-client frames are unmasked (`maskingKey == nil`).
    public static func encodeFrame(
        opcode: WebSocketOpcode,
        payload: Data = Data(),
        fin: Bool = true,
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) -> Data {
        let count = payload.count
        var headerLength = 2
        if count >= 126 && count <= Int(UInt16.max) {
            headerLength += 2
        } else if count > Int(UInt16.max) {
            headerLength += 8
        }
        if maskingKey != nil {
            headerLength += 4
        }

        var output = Data()
        output.reserveCapacity(headerLength + count)

        let firstByte: UInt8 = (fin ? 0x80 : 0x00) | opcode.rawValue
        output.append(firstByte)

        let maskBit: UInt8 = maskingKey != nil ? 0x80 : 0x00
        if count <= 125 {
            output.append(maskBit | UInt8(count))
        } else if count <= Int(UInt16.max) {
            output.append(maskBit | 126)
            let len16 = UInt16(count)
            output.append(UInt8((len16 >> 8) & 0xFF))
            output.append(UInt8(len16 & 0xFF))
        } else {
            output.append(maskBit | 127)
            let len64 = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                output.append(UInt8((len64 >> shift) & 0xFF))
            }
        }

        if let key = maskingKey {
            output.append(contentsOf: [key.0, key.1, key.2, key.3])
            let keyBytes = [key.0, key.1, key.2, key.3]
            var maskedPayload = [UInt8](payload)
            applyMask(keyBytes, to: &maskedPayload)
            output.append(contentsOf: maskedPayload)
        } else {
            output.append(payload)
        }

        return output
    }

    public static func encodeFrame(
        _ frame: WebSocketFrame,
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) -> Data {
        encodeFrame(
            opcode: frame.opcode,
            payload: frame.payload,
            fin: frame.fin,
            maskingKey: maskingKey
        )
    }

    public static func encodeText(
        _ text: String,
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) -> Data {
        encodeFrame(opcode: .text, payload: Data(text.utf8), fin: true, maskingKey: maskingKey)
    }

    public static func encodeBinary(
        _ data: Data,
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) -> Data {
        encodeFrame(opcode: .binary, payload: data, fin: true, maskingKey: maskingKey)
    }

    public static func encodePing(
        _ data: Data = Data(),
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) -> Data {
        encodeFrame(opcode: .ping, payload: data, fin: true, maskingKey: maskingKey)
    }

    public static func encodePong(
        _ data: Data = Data(),
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) -> Data {
        encodeFrame(opcode: .pong, payload: data, fin: true, maskingKey: maskingKey)
    }

    public static func encodeClose(
        code: UInt16 = 1000,
        reason: String = "",
        maskingKey: (UInt8, UInt8, UInt8, UInt8)? = nil
    ) -> Data {
        var payload = Data()
        payload.append(UInt8((code >> 8) & 0xFF))
        payload.append(UInt8(code & 0xFF))
        if !reason.isEmpty {
            payload.append(Data(reason.utf8))
        }
        return encodeFrame(opcode: .close, payload: payload, fin: true, maskingKey: maskingKey)
    }

    fileprivate static func applyMask(_ key: [UInt8], to bytes: inout [UInt8]) {
        guard key.count == 4 else { return }
        let k0 = key[0]
        let k1 = key[1]
        let k2 = key[2]
        let k3 = key[3]
        bytes.withUnsafeMutableBufferPointer { buffer in
            var i = 0
            let count = buffer.count
            while i + 4 <= count {
                buffer[i] ^= k0
                buffer[i + 1] ^= k1
                buffer[i + 2] ^= k2
                buffer[i + 3] ^= k3
                i += 4
            }
            if i < count {
                buffer[i] ^= k0
                if i + 1 < count {
                    buffer[i + 1] ^= k1
                    if i + 2 < count {
                        buffer[i + 2] ^= k2
                    }
                }
            }
        }
    }
}

/// Incremental streaming RFC 6455 frame decoder with continuation-frame reassembly.
public struct WebSocketDecoder: Sendable {
    /// Large enough for screenshots, file contents and long scripts.
    public static let defaultMaximumMessageBytes = 100 << 20

    public let requireMasked: Bool
    public let maximumMessageBytes: Int

    private var buffer: [UInt8] = []
    private var readOffset: Int = 0
    private var fragmentOpcode: WebSocketOpcode?
    private var fragmentPayload: [UInt8] = []

    public init(
        requireMasked: Bool = false,
        maximumMessageBytes: Int = Self.defaultMaximumMessageBytes
    ) {
        self.requireMasked = requireMasked
        self.maximumMessageBytes = maximumMessageBytes
    }

    /// Appends newly received bytes from the transport.
    public mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        buffer.append(contentsOf: data)
    }

    /// Decodes the next complete raw frame if enough bytes are buffered, or returns `nil`.
    public mutating func nextFrame() throws -> WebSocketFrame? {
        let available = buffer.count - readOffset
        guard available >= 2 else { return nil }

        let byte0 = buffer[readOffset]
        let byte1 = buffer[readOffset + 1]

        let fin = (byte0 & 0x80) != 0
        let rsv = byte0 & 0x70
        if rsv != 0 {
            throw WebSocketCodecError.reservedBitsSet(rsv)
        }

        let rawOpcode = byte0 & 0x0F
        guard let opcode = WebSocketOpcode(rawValue: rawOpcode) else {
            throw WebSocketCodecError.invalidOpcode(rawOpcode)
        }

        let masked = (byte1 & 0x80) != 0
        if requireMasked && !masked {
            throw WebSocketCodecError.unmaskedClientFrame
        }

        let len7 = byte1 & 0x7F
        if opcode.isControl {
            if !fin {
                throw WebSocketCodecError.fragmentedControlFrame
            }
            if len7 > 125 {
                throw WebSocketCodecError.controlFrameTooLarge(UInt64(len7))
            }
        }

        var cursor = readOffset + 2
        let payloadLengthU64: UInt64

        switch len7 {
        case 0...125:
            payloadLengthU64 = UInt64(len7)
        case 126:
            guard buffer.count - cursor >= 2 else { return nil }
            let length = (UInt64(buffer[cursor]) << 8) | UInt64(buffer[cursor + 1])
            if length < 126 {
                throw WebSocketCodecError.invalidPayloadLengthEncoding
            }
            payloadLengthU64 = length
            cursor += 2
        case 127:
            guard buffer.count - cursor >= 8 else { return nil }
            var length: UInt64 = 0
            for i in 0..<8 {
                length = (length << 8) | UInt64(buffer[cursor + i])
            }
            if (length & (UInt64(1) << 63)) != 0 || length < 65536 {
                throw WebSocketCodecError.invalidPayloadLengthEncoding
            }
            payloadLengthU64 = length
            cursor += 8
        default:
            throw WebSocketCodecError.invalidPayloadLengthEncoding
        }

        guard let payloadLength = Int(exactly: payloadLengthU64) else {
            throw WebSocketCodecError.lengthOverflow
        }
        guard payloadLength <= maximumMessageBytes - (opcode.isControl ? 0 : fragmentPayload.count) else {
            throw WebSocketCodecError.messageTooLarge
        }

        let maskLength = masked ? 4 : 0
        guard buffer.count - cursor >= maskLength + payloadLength else {
            return nil
        }

        var maskKey: [UInt8]?
        if masked {
            maskKey = Array(buffer[cursor..<(cursor + 4)])
            cursor += 4
        }

        var payloadBytes = Array(buffer[cursor..<(cursor + payloadLength)])
        cursor += payloadLength

        readOffset = cursor
        compactIfNeeded()

        if let maskKey {
            WebSocketCodec.applyMask(maskKey, to: &payloadBytes)
        }

        return WebSocketFrame(
            fin: fin,
            opcode: opcode,
            masked: masked,
            payload: Data(payloadBytes)
        )
    }

    /// Decodes frames and reassembles fragmented messages until the next complete message
    /// (or control frame) is available, or returns `nil` if more bytes are needed.
    public mutating func nextMessage() throws -> WebSocketMessage? {
        while let frame = try nextFrame() {
            if frame.opcode.isControl {
                switch frame.opcode {
                case .ping:
                    return .ping(frame.payload)
                case .pong:
                    return .pong(frame.payload)
                case .close:
                    return try parseClosePayload(frame.payload)
                default:
                    throw WebSocketCodecError.invalidOpcode(frame.opcode.rawValue)
                }
            }

            switch frame.opcode {
            case .continuation:
                guard let activeOpcode = fragmentOpcode else {
                    throw WebSocketCodecError.unexpectedContinuation
                }
                fragmentPayload.append(contentsOf: frame.payload)
                if frame.fin {
                    let complete = fragmentPayload
                    fragmentOpcode = nil
                    fragmentPayload = []
                    return try decodeDataMessage(opcode: activeOpcode, bytes: complete)
                }

            case .text, .binary:
                if fragmentOpcode != nil {
                    throw WebSocketCodecError.unexpectedDataFrameWhileFragmented
                }
                if frame.fin {
                    return try decodeDataMessage(opcode: frame.opcode, bytes: Array(frame.payload))
                } else {
                    fragmentOpcode = frame.opcode
                    fragmentPayload = Array(frame.payload)
                }

            default:
                throw WebSocketCodecError.invalidOpcode(frame.opcode.rawValue)
            }
        }
        return nil
    }

    /// Decodes and returns all complete messages currently buffered.
    public mutating func drainMessages() throws -> [WebSocketMessage] {
        var messages: [WebSocketMessage] = []
        while let message = try nextMessage() {
            messages.append(message)
        }
        return messages
    }

    private func decodeDataMessage(opcode: WebSocketOpcode, bytes: [UInt8]) throws -> WebSocketMessage {
        switch opcode {
        case .text:
            guard let text = String(bytes: bytes, encoding: .utf8) else {
                throw WebSocketCodecError.invalidUTF8
            }
            return .text(text)
        case .binary:
            return .binary(Data(bytes))
        default:
            throw WebSocketCodecError.invalidOpcode(opcode.rawValue)
        }
    }

    private func parseClosePayload(_ payload: Data) throws -> WebSocketMessage {
        if payload.isEmpty {
            return .close(code: 1005, reason: "")
        }
        if payload.count == 1 {
            throw WebSocketCodecError.invalidClosePayload
        }
        let bytes = [UInt8](payload)
        let code = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        let reasonBytes = bytes.dropFirst(2)
        guard let reason = String(bytes: reasonBytes, encoding: .utf8) else {
            throw WebSocketCodecError.invalidUTF8
        }
        return .close(code: code, reason: reason)
    }

    private mutating func compactIfNeeded() {
        if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= 8192)
            readOffset = 0
        } else if readOffset >= 4096 && readOffset * 2 >= buffer.count {
            buffer.removeFirst(readOffset)
            readOffset = 0
        }
    }
}
