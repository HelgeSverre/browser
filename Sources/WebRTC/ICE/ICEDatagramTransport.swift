import Foundation

public struct ICEDatagram: Sendable, Hashable {
    public let payload: Data
    public let source: ICEEndpoint

    public init(payload: Data, source: ICEEndpoint) {
        self.payload = payload
        self.source = source
    }
}

/// Datagram I/O required by ICE. Production implementations must carry bytes
/// over an actual UDP socket. This protocol keeps ICE independent from a
/// browser session and lets local paired tests exercise the same socket path.
public protocol ICEDatagramTransport: Sendable {
    var localEndpoint: ICEEndpoint { get async throws }
    func send(_ payload: Data, to destination: ICEEndpoint) async throws
    func receive() async throws -> ICEDatagram
    /// Queries the route to a selected destination. Implementations return an
    /// explicit unknown result when the operating system cannot supply PMTU.
    func datagramBudget(to destination: ICEEndpoint) async -> ICEDatagramBudget
    func close() async
}

extension ICEDatagramTransport {
    public func datagramBudget(to destination: ICEEndpoint) async -> ICEDatagramBudget {
        .unknown(.transportDoesNotExposePathMTU)
    }
}
