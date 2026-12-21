import Darwin
import Foundation

/// A network endpoint used by ICE candidates and datagrams.
///
/// Numeric addresses are kept in network byte order. A hostname is permitted
/// for server configuration, while gathered and selected candidate endpoints
/// are always numeric.
public struct ICEEndpoint: Hashable, Sendable, CustomStringConvertible {
    public enum Host: Hashable, Sendable {
        /// An IPv4 address such as `0xC0000201` for 192.0.2.1.
        case ipv4(UInt32)
        /// The sixteen IPv6 octets, plus the interface scope required for a
        /// link-local address.
        case ipv6([UInt8], scopeID: UInt32)
        case hostname(String)
    }

    public let host: Host
    public let port: UInt16

    public init(host: Host, port: UInt16) {
        self.host = host
        self.port = port
    }

    public var description: String {
        switch host {
        case .ipv4(let address):
            return
                "\(address >> 24).\((address >> 16) & 0xFF).\((address >> 8) & 0xFF).\(address & 0xFF):\(port)"
        case .ipv6(let octets, let scopeID):
            let groups = stride(from: 0, to: octets.count, by: 2).map { index in
                String(format: "%02x%02x", octets[index], octets[index + 1])
            }
            let scope = scopeID == 0 ? "" : "%\(scopeID)"
            return "[\(groups.joined(separator: ":"))\(scope)]:\(port)"
        case .hostname(let name):
            return "\(name):\(port)"
        }
    }
}

extension ICEEndpoint {
    init?(socketAddress: sockaddr_storage) {
        switch Int32(socketAddress.ss_family) {
        case AF_INET:
            var address = socketAddress
            let value: sockaddr_in = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }
            self.init(
                host: .ipv4(UInt32(bigEndian: value.sin_addr.s_addr)),
                port: UInt16(bigEndian: value.sin_port)
            )
        case AF_INET6:
            var address = socketAddress
            let value: sockaddr_in6 = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            }
            let bytes = withUnsafeBytes(of: value.sin6_addr) { Array($0) }
            self.init(
                host: .ipv6(bytes, scopeID: value.sin6_scope_id),
                port: UInt16(bigEndian: value.sin6_port)
            )
        default:
            return nil
        }
    }

    func withSocketAddress<Result>(
        _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> Result
    ) throws -> Result {
        switch host {
        case .ipv4(let address):
            var socketAddress = sockaddr_in()
            socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            socketAddress.sin_family = sa_family_t(AF_INET)
            socketAddress.sin_port = port.bigEndian
            socketAddress.sin_addr = in_addr(s_addr: address.bigEndian)
            return try withUnsafePointer(to: &socketAddress) {
                try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    try body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        case .ipv6(let bytes, let scopeID):
            guard bytes.count == 16 else { throw ICETransportError.invalidEndpoint(self) }
            var socketAddress = sockaddr_in6()
            socketAddress.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            socketAddress.sin6_family = sa_family_t(AF_INET6)
            socketAddress.sin6_port = port.bigEndian
            socketAddress.sin6_scope_id = scopeID
            withUnsafeMutableBytes(of: &socketAddress.sin6_addr) { destination in
                destination.copyBytes(from: bytes)
            }
            return try withUnsafePointer(to: &socketAddress) {
                try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    try body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        case .hostname:
            throw ICETransportError.unresolvedHostname(self)
        }
    }
}

public enum ICETransportError: Error, Sendable, Equatable {
    case closed
    /// RFC 8445's candidate priority encodes component IDs from 1 through 256.
    case invalidComponent(UInt16)
    case invalidEndpoint(ICEEndpoint)
    case unresolvedHostname(ICEEndpoint)
    case socket(Int32)
}
