import Foundation

/// The numbers of the SSH messages in use, from RFC 4250 §4.1 and RFC 5656 §7.1.
enum SSHMessage: UInt8 {
    case disconnect = 1
    case ignore = 2
    case unimplemented = 3
    case debug = 4
    case serviceRequest = 5
    case serviceAccept = 6
    case keyExchangeInit = 20
    case newKeys = 21
    case keyExchangeECDHInit = 30
    case keyExchangeECDHReply = 31
    case userAuthRequest = 50
    case userAuthFailure = 51
    case userAuthSuccess = 52
    case userAuthBanner = 53
    case userAuthInfoRequest = 60
    case userAuthInfoResponse = 61
    case globalRequest = 80
    case requestFailure = 82
    case channelOpen = 90
    case channelOpenConfirmation = 91
    case channelOpenFailure = 92
    case channelWindowAdjust = 93
    case channelData = 94
    case channelExtendedData = 95
    case channelEOF = 96
    case channelClose = 97
    case channelRequest = 98
    case channelSuccess = 99
    case channelFailure = 100
}

/// Writes the data types of RFC 4251 §5, which SFTP shares.
struct SSHWriter {
    private(set) var data = Data()

    init() {}
    init(_ message: SSHMessage) { data.append(message.rawValue) }

    mutating func byte(_ value: UInt8) { data.append(value) }
    mutating func bool(_ value: Bool) { data.append(value ? 1 : 0) }
    mutating func uint32(_ value: UInt32) { integer(value) }
    mutating func uint64(_ value: UInt64) { integer(value) }

    mutating func string(_ value: some Collection<UInt8>) {
        uint32(UInt32(value.count))
        data.append(contentsOf: value)
    }

    mutating func string(_ value: String) { string(value.utf8) }

    mutating func names(_ value: [String]) { string(value.joined(separator: ",")) }

    /// An unsigned number from its bytes. It has no zeros at the start, except one where the first bit would
    /// make it negative.
    mutating func number(_ bytes: Data) {
        let digits = bytes.drop { $0 == 0 }
        string((digits.first ?? 0) & 0x80 == 0 ? Data(digits) : [0] + digits)
    }

    private mutating func integer(_ value: some FixedWidthInteger) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}

/// Reads the same types. A message that is too short is an error of the server.
struct SSHReader {
    private var rest: Data

    init(_ data: Data) { rest = data }

    var hasRemaining: Bool { !rest.isEmpty }

    mutating func byte() throws -> UInt8 { try take(1).first ?? 0 }
    mutating func bool() throws -> Bool { try byte() != 0 }
    mutating func uint32() throws -> UInt32 { UInt32(try integer(4)) }
    mutating func uint64() throws -> UInt64 { try integer(8) }
    mutating func string() throws -> Data { try take(Int(uint32())) }
    mutating func text() throws -> String { String(decoding: try string(), as: UTF8.self) }
    mutating func names() throws -> [String] { try text().split(separator: ",").map(String.init) }

    mutating func take(_ count: Int) throws -> Data {
        guard rest.count >= count else { throw URLError(.badServerResponse) }
        defer { rest = rest.dropFirst(count) }
        return Data(rest.prefix(count))
    }

    private mutating func integer(_ size: Int) throws -> UInt64 {
        try take(size).reduce(0) { $0 << 8 | UInt64($1) }
    }
}
