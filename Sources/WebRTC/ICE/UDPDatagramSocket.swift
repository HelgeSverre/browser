import Darwin
import Foundation

/// A bound UDP socket for the ICE transport. It has no browser policy, DNS,
/// cookies, or HTTP state, so it can safely be shared by candidate checks and
/// subsequently by the selected DTLS tuple.
public final class UDPDatagramSocket: @unchecked Sendable, ICEDatagramTransport {
    private let descriptor: Int32
    private let stream: AsyncThrowingStream<ICEDatagram, Error>
    private let continuation: AsyncThrowingStream<ICEDatagram, Error>.Continuation
    private let sendQueue = DispatchQueue(label: "WebRTC.UDP.send", qos: .userInitiated)
    private let reader: DispatchSourceRead
    private let boundEndpoint: ICEEndpoint

    public var localEndpoint: ICEEndpoint {
        get async throws {
            try ensureOpen()
            return boundEndpoint
        }
    }

    /// Binds a numeric local endpoint. Use port zero to let the operating
    /// system choose a port, then read `localEndpoint` for the selected port.
    public init(bind endpoint: ICEEndpoint) throws {
        let fileDescriptor: Int32
        switch endpoint.host {
        case .ipv4:
            fileDescriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        case .ipv6:
            fileDescriptor = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        case .hostname:
            throw ICETransportError.unresolvedHostname(endpoint)
        }
        guard fileDescriptor >= 0 else { throw ICETransportError.socket(errno) }

        var reusable: Int32 = 1
        if setsockopt(
            fileDescriptor,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reusable,
            socklen_t(MemoryLayout<Int32>.size)
        )
            != 0
        {
            let error = errno
            Darwin.close(fileDescriptor)
            throw ICETransportError.socket(error)
        }

        do {
            try endpoint.withSocketAddress { address, length in
                guard Darwin.bind(fileDescriptor, address, length) == 0 else {
                    throw ICETransportError.socket(errno)
                }
            }
        } catch {
            Darwin.close(fileDescriptor)
            throw error
        }

        var local = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        guard
            getsockname(
                fileDescriptor,
                withUnsafeMutablePointer(to: &local) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }
                },
                &length
            ) == 0, let resolved = ICEEndpoint(socketAddress: local)
        else {
            let error = errno
            Darwin.close(fileDescriptor)
            throw ICETransportError.socket(error)
        }
        descriptor = fileDescriptor
        boundEndpoint = resolved

        let incoming = AsyncThrowingStream<ICEDatagram, Error>.makeStream()
        stream = incoming.stream
        continuation = incoming.continuation
        // Waiting for packets must not occupy a Swift concurrency worker per ICE candidate.
        reader = DispatchSource.makeReadSource(
            fileDescriptor: fileDescriptor,
            queue: .global(qos: .userInitiated)
        )
        reader.setEventHandler { [weak self] in self?.readAvailableDatagrams() }
        // Dispatch waits for the last read handler. Queue close behind any in-flight send too.
        reader.setCancelHandler { [sendQueue] in
            sendQueue.async { Darwin.close(fileDescriptor) }
        }
        reader.activate()
    }

    deinit {
        closeSynchronously()
    }

    public func send(_ payload: Data, to destination: ICEEndpoint) async throws {
        try ensureOpen()
        // Even a datagram send can block in the kernel. Suspend the caller while it runs.
        try await withCheckedThrowingContinuation { completion in
            sendQueue.async { [self] in
                completion.resume(with: Result { try sendSynchronously(payload, to: destination) })
            }
        }
    }

    private func sendSynchronously(_ payload: Data, to destination: ICEEndpoint) throws {
        // The socket may have closed while this send waited on the queue.
        try ensureOpen()
        try destination.withSocketAddress { address, length in
            let result = payload.withUnsafeBytes { bytes in
                Darwin.sendto(descriptor, bytes.baseAddress, bytes.count, 0, address, length)
            }
            guard result >= 0 else { throw ICETransportError.socket(errno) }
            guard result == payload.count else { throw ICETransportError.socket(EMSGSIZE) }
        }
    }

    public func receive() async throws -> ICEDatagram {
        try ensureOpen()
        for try await datagram in stream {
            return datagram
        }
        throw ICETransportError.closed
    }

    /// Measures the route from this socket's local address to the selected
    /// destination. macOS exposes an IPv6 path-MTU socket query. IPv4 has no
    /// corresponding per-path query, so RFC 8085's effective-MTU guidance is
    /// returned with an explicit conservative provenance.
    public func datagramBudget(to destination: ICEEndpoint) async -> ICEDatagramBudget {
        do {
            try ensureOpen()
        } catch let error as ICETransportError {
            if case .closed = error { return .failed(.closed) }
            return .unknown(.noKernelMeasurement)
        } catch {
            return .unknown(.noKernelMeasurement)
        }
        switch (boundEndpoint.host, destination.host) {
        case (.ipv4, .ipv4):
            return Self.rfc8085EffectiveMTUBudget(for: .ipv4)
        case (.ipv6, .ipv6):
            let measured = Self.ipv6PathMTUBudget(local: boundEndpoint, destination: destination)
            switch measured {
            case .measured, .failed:
                return measured
            case .unknown:
                return Self.rfc8085EffectiveMTUBudget(for: .ipv6)
            }
        case (.hostname, _), (_, .hostname):
            return .unknown(.unresolvedEndpoint)
        default:
            return .failed(.addressFamilyMismatch)
        }
    }

    public func close() async {
        closeSynchronously()
    }

    private func ensureOpen() throws {
        guard !reader.isCancelled else { throw ICETransportError.closed }
    }

    private func closeSynchronously() {
        reader.cancel()
        continuation.finish()
    }

    private func readAvailableDatagrams() {
        // UDP's maximum payload is defined by its 16-bit length field.
        let maximumDatagramBytes = 65_535
        while !reader.isCancelled {
            var payload = Data(count: maximumDatagramBytes)
            var source = sockaddr_storage()
            var sourceLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let received = payload.withUnsafeMutableBytes { bytes in
                withUnsafeMutablePointer(to: &source) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(
                            descriptor,
                            bytes.baseAddress,
                            bytes.count,
                            MSG_DONTWAIT,
                            $0,
                            &sourceLength
                        )
                    }
                }
            }
            if received >= 0 {
                guard let endpoint = ICEEndpoint(socketAddress: source) else { continue }
                payload.removeSubrange(Int(received)..<payload.count)
                continuation.yield(ICEDatagram(payload: payload, source: endpoint))
                continue
            }
            let error = errno
            if error == EINTR { continue }
            if error == EAGAIN || error == EWOULDBLOCK { return }
            reader.cancel()
            continuation.finish(throwing: ICETransportError.socket(error))
            return
        }
    }

    private static func ipv6PathMTUBudget(local: ICEEndpoint, destination: ICEEndpoint) -> ICEDatagramBudget {
        let probe = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard probe >= 0 else { return .failed(.socket(errno)) }
        defer { Darwin.close(probe) }

        let probeLocal = ICEEndpoint(host: local.host, port: 0)
        do {
            try probeLocal.withSocketAddress { address, length in
                guard Darwin.bind(probe, address, length) == 0 else { throw ICETransportError.socket(errno) }
            }
            try destination.withSocketAddress { address, length in
                guard Darwin.connect(probe, address, length) == 0 else {
                    throw ICETransportError.socket(errno)
                }
            }
        } catch let error as ICETransportError {
            if case .socket(let code) = error { return .failed(.socket(code)) }
            return .unknown(.unresolvedEndpoint)
        } catch {
            return .failed(.socket(errno))
        }

        var path = ip6_mtuinfo()
        var length = socklen_t(MemoryLayout<ip6_mtuinfo>.size)
        // macOS SDK netinet6/in6.h defines IPV6_PATHMTU as 44, but the C macro
        // is not imported into Swift's Darwin module.
        let ipv6PathMTUOption: Int32 = 44
        let result = withUnsafeMutablePointer(to: &path) { pointer in
            getsockopt(
                probe,
                IPPROTO_IPV6,
                ipv6PathMTUOption,
                UnsafeMutableRawPointer(pointer),
                &length
            )
        }
        guard result == 0 else { return .failed(.socket(errno)) }
        let mtu = Int(path.ip6m_mtu)
        guard mtu > 0 else { return .unknown(.noKernelMeasurement) }
        do {
            return .measured(try ICEMeasuredDatagramBudget(pathMTU: mtu, addressFamily: .ipv6))
        } catch let error as ICEDatagramBudgetFailure {
            return .failed(error)
        } catch {
            return .unknown(.noKernelMeasurement)
        }
    }

    /// RFC 8085 section 3.2 permits an application without a usable PMTU
    /// query to use the effective MTU: 576 bytes for IPv4 and 1280 bytes for
    /// IPv6. This is a protocol-defined conservative result, never a guessed
    /// transport default.
    private static func rfc8085EffectiveMTUBudget(for family: ICEPathAddressFamily) -> ICEDatagramBudget {
        let effectiveMTU: Int
        switch family {
        case .ipv4: effectiveMTU = 576
        case .ipv6: effectiveMTU = 1280
        }
        do {
            return .measured(
                try ICEMeasuredDatagramBudget(
                    pathMTU: effectiveMTU,
                    addressFamily: family,
                    source: .rfc8085EffectiveMTU
                )
            )
        } catch let error as ICEDatagramBudgetFailure {
            return .failed(error)
        } catch {
            return .unknown(.noKernelMeasurement)
        }
    }
}
