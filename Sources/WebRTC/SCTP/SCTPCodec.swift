import Foundation

/// RFC 9260 packet and chunk codec. DTLS supplies integrity for WebRTC traffic,
/// while CRC32C remains required by SCTP packet framing and is verified here.
public enum SCTPCodec {
    public static func decode(_ datagram: Data) throws -> SCTPPacket {
        guard datagram.count >= 12,
            let sourcePort = bytes16(datagram, at: 0),
            let destinationPort = bytes16(datagram, at: 2),
            let verificationTag = bytes32(datagram, at: 4),
            let checksum = sctpChecksum(datagram, at: 8)
        else {
            throw SCTPFailure.malformedPacket
        }
        guard checksum == crc32c(datagram, zeroingRange: 8..<12) else { throw SCTPFailure.malformedPacket }

        var offset = 12
        var chunks: [SCTPChunk] = []
        while offset < datagram.count {
            guard offset + 4 <= datagram.count,
                let type = byte(datagram, at: offset),
                let flags = byte(datagram, at: offset + 1),
                let length = bytes16(datagram, at: offset + 2),
                length >= 4
            else {
                throw SCTPFailure.malformedPacket
            }
            let end = offset + Int(length)
            guard end <= datagram.count else { throw SCTPFailure.malformedPacket }
            let value = Data(datagram[(offset + 4)..<end])
            chunks.append(try decodeChunk(type: type, flags: flags, value: value))
            let padded = (Int(length) + 3) & ~3
            guard offset + padded <= datagram.count || end == datagram.count else {
                throw SCTPFailure.malformedPacket
            }
            offset += padded
        }
        return SCTPPacket(
            sourcePort: sourcePort,
            destinationPort: destinationPort,
            verificationTag: verificationTag,
            chunks: chunks
        )
    }

    public static func encode(_ packet: SCTPPacket) throws -> Data {
        var data = Data()
        var estimatedBytes = 12
        for chunk in packet.chunks {
            if case .data(let payload) = chunk {
                estimatedBytes += 16 + payload.payload.count + 3
            } else {
                estimatedBytes += 32
            }
        }
        data.reserveCapacity(estimatedBytes)
        append(packet.sourcePort, to: &data)
        append(packet.destinationPort, to: &data)
        append(packet.verificationTag, to: &data)
        append(UInt32.zero, to: &data)
        for chunk in packet.chunks { try encode(chunk, to: &data) }
        let checksum = crc32c(data, zeroingRange: 8..<12)
        data[8] = UInt8(truncatingIfNeeded: checksum)
        data[9] = UInt8(truncatingIfNeeded: checksum >> 8)
        data[10] = UInt8(truncatingIfNeeded: checksum >> 16)
        data[11] = UInt8(truncatingIfNeeded: checksum >> 24)
        return data
    }

    private static func encode(_ chunk: SCTPChunk, to data: inout Data) throws {
        if case .data(let payload) = chunk {
            let unpaddedLength = 16 + payload.payload.count
            guard unpaddedLength <= Int(UInt16.max) else {
                throw SCTPFailure.protocolViolation("SCTP chunk exceeds its 16-bit length field")
            }
            var flags: UInt8 = payload.ending ? 0x01 : 0
            if payload.beginning { flags |= 0x02 }
            if payload.unordered { flags |= 0x04 }
            data.append(0)
            data.append(flags)
            append(UInt16(unpaddedLength), to: &data)
            append(payload.tsn, to: &data)
            append(payload.streamID, to: &data)
            append(payload.sequenceNumber, to: &data)
            append(payload.ppid, to: &data)
            data.append(payload.payload)
            let padding = (4 - (unpaddedLength & 3)) & 3
            for _ in 0..<padding { data.append(0) }
            return
        }
        let encodedChunk = try encodeChunk(chunk)
        guard encodedChunk.value.count <= Int(UInt16.max) - 4 else {
            throw SCTPFailure.protocolViolation("SCTP chunk exceeds its 16-bit length field")
        }
        data.append(encodedChunk.type)
        data.append(encodedChunk.flags)
        append(UInt16(encodedChunk.value.count + 4), to: &data)
        data.append(encodedChunk.value)
        let padding = (4 - ((encodedChunk.value.count + 4) & 3)) & 3
        for _ in 0..<padding { data.append(0) }
    }

    private static func decodeChunk(type: UInt8, flags: UInt8, value: Data) throws -> SCTPChunk {
        switch type {
        case 0:
            guard value.count >= 12,
                let tsn = bytes32(value, at: 0),
                let streamID = bytes16(value, at: 4),
                let sequenceNumber = bytes16(value, at: 6),
                let ppid = bytes32(value, at: 8)
            else { throw SCTPFailure.malformedPacket }
            return .data(
                SCTPData(
                    tsn: tsn,
                    streamID: streamID,
                    sequenceNumber: sequenceNumber,
                    ppid: ppid,
                    payload: Data(value.dropFirst(12)),
                    beginning: flags & 0x02 != 0,
                    ending: flags & 0x01 != 0,
                    unordered: flags & 0x04 != 0
                )
            )
        case 1, 2:
            let initial = try decodeInit(value)
            return type == 1 ? .initChunk(initial) : .initAck(initial)
        case 3: return .sack(try decodeSack(value))
        case 4: return .heartbeat(value)
        case 5: return .heartbeatAck(value)
        case 6: return .abort(value)
        case 7:
            guard let tsn = bytes32(value, at: 0), value.count == 4 else { throw SCTPFailure.malformedPacket }
            return .shutdown(cumulativeTSN: tsn)
        case 8:
            guard value.isEmpty else { throw SCTPFailure.malformedPacket }
            return .shutdownAck
        case 10: return .cookieEcho(value)
        case 11:
            guard value.isEmpty else { throw SCTPFailure.malformedPacket }
            return .cookieAck
        case 14:
            guard value.isEmpty else { throw SCTPFailure.malformedPacket }
            return .shutdownComplete
        case 130: return .reconfig(try decodeReconfig(value))
        case 192: return .forwardTSN(try decodeForwardTSN(value))
        default: return .unknown(type: type, flags: flags, value: value)
        }
    }

    private static func encodeChunk(_ chunk: SCTPChunk) throws -> (type: UInt8, flags: UInt8, value: Data) {
        switch chunk {
        case .initChunk(let initial): return (1, 0, try encodeInit(initial))
        case .initAck(let initial): return (2, 0, try encodeInit(initial))
        case .sack(let sack): return (3, 0, try encodeSack(sack))
        case .data(let data):
            var flags: UInt8 = data.ending ? 0x01 : 0
            if data.beginning { flags |= 0x02 }
            if data.unordered { flags |= 0x04 }
            var value = Data()
            append(data.tsn, to: &value)
            append(data.streamID, to: &value)
            append(data.sequenceNumber, to: &value)
            append(data.ppid, to: &value)
            value.append(data.payload)
            return (0, flags, value)
        case .heartbeat(let value): return (4, 0, value)
        case .heartbeatAck(let value): return (5, 0, value)
        case .abort(let value): return (6, 0, value)
        case .shutdown(let tsn): return (7, 0, encoded(tsn))
        case .shutdownAck: return (8, 0, Data())
        case .cookieEcho(let value): return (10, 0, value)
        case .cookieAck: return (11, 0, Data())
        case .shutdownComplete: return (14, 0, Data())
        case .reconfig(let reconfiguration): return (130, 0, try encodeReconfig(reconfiguration))
        case .forwardTSN(let forward): return (192, 0, encodeForwardTSN(forward))
        case .unknown(let type, let flags, let value): return (type, flags, value)
        }
    }

    private static func decodeInit(_ value: Data) throws -> SCTPInit {
        guard value.count >= 16,
            let initiateTag = bytes32(value, at: 0), initiateTag != 0,
            let rwnd = bytes32(value, at: 4),
            let outboundStreams = bytes16(value, at: 8),
            let inboundStreams = bytes16(value, at: 10),
            let initialTSN = bytes32(value, at: 12)
        else { throw SCTPFailure.malformedPacket }
        let parameters = try decodeParameters(Data(value.dropFirst(16)))
        return SCTPInit(
            initiateTag: initiateTag,
            advertisedReceiverWindow: rwnd,
            outboundStreams: outboundStreams,
            inboundStreams: inboundStreams,
            initialTSN: initialTSN,
            supportedExtensions: parameters[0x8008] ?? Data(),
            stateCookie: parameters[7]
        )
    }

    private static func encodeInit(_ initial: SCTPInit) throws -> Data {
        var value = Data()
        append(initial.initiateTag, to: &value)
        append(initial.advertisedReceiverWindow, to: &value)
        append(initial.outboundStreams, to: &value)
        append(initial.inboundStreams, to: &value)
        append(initial.initialTSN, to: &value)
        if let cookie = initial.stateCookie { try appendParameter(type: 7, value: cookie, to: &value) }
        if !initial.supportedExtensions.isEmpty {
            try appendParameter(type: 0x8008, value: initial.supportedExtensions, to: &value)
        }
        return value
    }

    private static func decodeSack(_ value: Data) throws -> SCTPSack {
        guard value.count >= 12,
            let cumulativeTSNAck = bytes32(value, at: 0),
            let rwnd = bytes32(value, at: 4),
            let gapCount = bytes16(value, at: 8),
            let duplicateCount = bytes16(value, at: 10)
        else { throw SCTPFailure.malformedPacket }
        let expectedLength = 12 + Int(gapCount) * 4 + Int(duplicateCount) * 4
        guard value.count == expectedLength else { throw SCTPFailure.malformedPacket }
        var offset = 12
        var gaps: [ClosedRange<UInt16>] = []
        for _ in 0..<gapCount {
            guard let start = bytes16(value, at: offset), let end = bytes16(value, at: offset + 2), start > 0,
                start <= end
            else {
                throw SCTPFailure.malformedPacket
            }
            gaps.append(start...end)
            offset += 4
        }
        var duplicates: [UInt32] = []
        for _ in 0..<duplicateCount {
            guard let tsn = bytes32(value, at: offset) else { throw SCTPFailure.malformedPacket }
            duplicates.append(tsn)
            offset += 4
        }
        return SCTPSack(
            cumulativeTSNAck: cumulativeTSNAck,
            advertisedReceiverWindow: rwnd,
            gapAcknowledgements: gaps,
            duplicateTSNs: duplicates
        )
    }

    private static func encodeSack(_ sack: SCTPSack) throws -> Data {
        guard sack.gapAcknowledgements.count <= Int(UInt16.max), sack.duplicateTSNs.count <= Int(UInt16.max)
        else {
            throw SCTPFailure.protocolViolation("SCTP SACK count exceeds its 16-bit field")
        }
        var value = Data()
        append(sack.cumulativeTSNAck, to: &value)
        append(sack.advertisedReceiverWindow, to: &value)
        append(UInt16(sack.gapAcknowledgements.count), to: &value)
        append(UInt16(sack.duplicateTSNs.count), to: &value)
        for gap in sack.gapAcknowledgements {
            append(gap.lowerBound, to: &value)
            append(gap.upperBound, to: &value)
        }
        for duplicate in sack.duplicateTSNs { append(duplicate, to: &value) }
        return value
    }

    private static func decodeReconfig(_ value: Data) throws -> SCTPReconfig {
        let parameters = try decodeParameters(value)
        var requestSequenceNumber: UInt32?
        var streams: [UInt16] = []
        var requestResponseSequenceNumber: UInt32?
        var senderLastAssignedTSN: UInt32?
        if let request = parameters[13], request.count >= 12, let sequence = bytes32(request, at: 0) {
            requestSequenceNumber = sequence
            requestResponseSequenceNumber = bytes32(request, at: 4)
            senderLastAssignedTSN = bytes32(request, at: 8)
            var offset = 12
            while offset < request.count {
                guard let stream = bytes16(request, at: offset) else { throw SCTPFailure.malformedPacket }
                streams.append(stream)
                offset += 2
            }
        }
        var responseSequenceNumber: UInt32?
        var result: UInt32?
        if let response = parameters[16], response.count >= 8 {
            responseSequenceNumber = bytes32(response, at: 0)
            result = bytes32(response, at: 4)
        }
        return SCTPReconfig(
            requestSequenceNumber: requestSequenceNumber,
            requestResponseSequenceNumber: requestResponseSequenceNumber,
            senderLastAssignedTSN: senderLastAssignedTSN,
            streams: streams,
            responseSequenceNumber: responseSequenceNumber,
            result: result
        )
    }

    private static func encodeReconfig(_ reconfiguration: SCTPReconfig) throws -> Data {
        var value = Data()
        if let sequence = reconfiguration.requestSequenceNumber,
            let responseSequence = reconfiguration.requestResponseSequenceNumber,
            let lastAssignedTSN = reconfiguration.senderLastAssignedTSN
        {
            var request = Data()
            append(sequence, to: &request)
            append(responseSequence, to: &request)
            append(lastAssignedTSN, to: &request)
            for stream in reconfiguration.streams { append(stream, to: &request) }
            try appendParameter(type: 13, value: request, to: &value)
        }
        if let sequence = reconfiguration.responseSequenceNumber, let result = reconfiguration.result {
            var response = Data()
            append(sequence, to: &response)
            append(result, to: &response)
            try appendParameter(type: 16, value: response, to: &value)
        }
        return value
    }

    private static func decodeForwardTSN(_ value: Data) throws -> SCTPForwardTSN {
        guard value.count >= 4, value.count.isMultiple(of: 4), let tsn = bytes32(value, at: 0) else {
            throw SCTPFailure.malformedPacket
        }
        var streams: [(streamID: UInt16, sequenceNumber: UInt16)] = []
        var offset = 4
        while offset < value.count {
            guard let streamID = bytes16(value, at: offset),
                let sequenceNumber = bytes16(value, at: offset + 2)
            else {
                throw SCTPFailure.malformedPacket
            }
            streams.append((streamID, sequenceNumber))
            offset += 4
        }
        return SCTPForwardTSN(newCumulativeTSN: tsn, streams: streams)
    }

    private static func encodeForwardTSN(_ forward: SCTPForwardTSN) -> Data {
        var value = encoded(forward.newCumulativeTSN)
        for stream in forward.streams {
            append(stream.streamID, to: &value)
            append(stream.sequenceNumber, to: &value)
        }
        return value
    }

    private static func decodeParameters(_ value: Data) throws -> [UInt16: Data] {
        var result: [UInt16: Data] = [:]
        var offset = 0
        while offset < value.count {
            guard offset + 4 <= value.count,
                let type = bytes16(value, at: offset),
                let length = bytes16(value, at: offset + 2),
                length >= 4
            else { throw SCTPFailure.malformedPacket }
            let end = offset + Int(length)
            guard end <= value.count else { throw SCTPFailure.malformedPacket }
            result[type] = Data(value[(offset + 4)..<end])
            offset += (Int(length) + 3) & ~3
        }
        return result
    }

    private static func appendParameter(type: UInt16, value: Data, to data: inout Data) throws {
        guard value.count <= Int(UInt16.max) - 4 else {
            throw SCTPFailure.protocolViolation("SCTP parameter exceeds its 16-bit length field")
        }
        append(type, to: &data)
        append(UInt16(value.count + 4), to: &data)
        data.append(value)
        let padding = (4 - (value.count + 4) % 4) % 4
        if padding > 0 { data.append(Data(repeating: 0, count: padding)) }
    }

    private static func byte(_ data: Data, at offset: Int) -> UInt8? {
        guard offset >= 0, offset < data.count else { return nil }
        return data[data.startIndex + offset]
    }

    private static func bytes16(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let index = data.startIndex + offset
        return UInt16(data[index]) << 8 | UInt16(data[index + 1])
    }

    private static func bytes32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let index = data.startIndex + offset
        return UInt32(data[index]) << 24 | UInt32(data[index + 1]) << 16 | UInt32(data[index + 2]) << 8
            | UInt32(data[index + 3])
    }

    /// SCTP's reflected CRC-32C remainder is carried least-significant byte
    /// first in the common header (RFC 9260, Section 6.8.1). This is the one
    /// multi-byte SCTP header field that does not use network byte order.
    private static func sctpChecksum(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let index = data.startIndex + offset
        return UInt32(data[index]) | UInt32(data[index + 1]) << 8 | UInt32(data[index + 2]) << 16
            | UInt32(data[index + 3]) << 24
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    private static func encoded<T: FixedWidthInteger>(_ value: T) -> Data {
        var result = Data()
        append(value, to: &result)
        return result
    }

    private static let crc32cTable: [UInt32] = (0..<256).map { index in
        var crc = UInt32(index)
        for _ in 0..<8 {
            crc = crc & 1 == 1 ? (crc >> 1) ^ 0x82F6_3B78 : crc >> 1
        }
        return crc
    }

    /// RFC 9260 CRC-32C uses a reflected polynomial. The raw remainder is
    /// serialized least-significant byte first in the common header.
    private static func crc32c(_ data: Data, zeroingRange: Range<Int>) -> UInt32 {
        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var crc: UInt32 = 0xFFFF_FFFF
            let count = bytes.count
            let zeroStart = min(zeroingRange.lowerBound, count)
            let zeroEnd = min(zeroingRange.upperBound, count)
            crc32cTable.withUnsafeBufferPointer { table in
                for index in 0..<zeroStart {
                    crc = table[Int(UInt8(truncatingIfNeeded: crc) ^ bytes[index])] ^ (crc >> 8)
                }
                for _ in zeroStart..<zeroEnd {
                    crc = table[Int(UInt8(truncatingIfNeeded: crc))] ^ (crc >> 8)
                }
                for index in zeroEnd..<count {
                    crc = table[Int(UInt8(truncatingIfNeeded: crc) ^ bytes[index])] ^ (crc >> 8)
                }
            }
            return ~crc
        }
    }
}
