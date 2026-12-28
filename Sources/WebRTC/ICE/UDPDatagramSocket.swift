import Darwin
import Foundation

/// A bound UDP socket for the ICE transport. It has no browser policy, DNS,
/// cookies, or HTTP state, so it can safely be shared by candidate checks and
/// subsequently by the selected DTLS tuple.
public final class UDPDatagramSocket: @unchecked Sendable, ICEDatagramTransport {
    private let descriptor: Int32
    private let descriptorState: DescriptorState
    private let stream: AsyncThrowingStream<ICEDatagram, Error>
    private let continuation: AsyncThrowingStream<ICEDatagram, Error>.Continuation
    private let sendQueue = DispatchQueue(label: "WebRTC.UDP.send", qos: .userInitiated)
    private let reader: DispatchSourceRead
    private let boundEndpoint: ICEEndpoint
    // UDP's maximum payload is defined by its 16-bit length field. Reusing one
    // buffer on the serial read source avoids allocating and zeroing 64 KiB per datagram.
    private static let maximumDatagramBytes = 65_535
    private let receiveBuffer: UnsafeMutableRawPointer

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
        let fdState = DescriptorState(descriptor: fileDescriptor)
        descriptorState = fdState
        boundEndpoint = resolved
        receiveBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Self.maximumDatagramBytes,
            alignment: 1
        )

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
        reader.setCancelHandler { [sendQueue, fdState] in
            sendQueue.async { fdState.close() }
        }
        reader.activate()
    }

    deinit {
        closeSynchronously()
        receiveBuffer.deallocate()
    }

    public func send(_ payload: Data, to destination: ICEEndpoint) async throws {
        try ensureOpen()
        if try sendNonBlocking(payload, to: destination) { return }
        // Socket buffer was full; suspend on the serial send queue so a blocking
        // send cannot stall a Swift cooperative worker thread.
        try await withCheckedThrowingContinuation { completion in
            sendQueue.async { [self] in
                completion.resume(with: Result { try sendSynchronously(payload, to: destination) })
            }
        }
    }

    private func sendNonBlocking(_ payload: Data, to destination: ICEEndpoint) throws -> Bool {
        try descriptorState.withOpenDescriptor { fd in
            try destination.withSocketAddress { address, length in
                let result = payload.withUnsafeBytes { bytes in
                    Darwin.sendto(fd, bytes.baseAddress, bytes.count, MSG_DONTWAIT, address, length)
                }
                if result >= 0 {
                    guard result == payload.count else { throw ICETransportError.socket(EMSGSIZE) }
                    return true
                }
                let error = errno
                if error == EAGAIN || error == EWOULDBLOCK { return false }
                throw ICETransportError.socket(error)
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
        while !reader.isCancelled {
            var source = sockaddr_storage()
            var sourceLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let received = withUnsafeMutablePointer(to: &source) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(
                        descriptor,
                        receiveBuffer,
                        Self.maximumDatagramBytes,
                        MSG_DONTWAIT,
                        $0,
                        &sourceLength
                    )
                }
            }
            if received >= 0 {
                guard let endpoint = ICEEndpoint(socketAddress: source) else { continue }
                let payload = Data(bytes: receiveBuffer, count: Int(received))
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

/// Synchronizes non-blocking `sendto` calls against closing the socket
/// descriptor so closing cannot race with an in-flight send or hit a reused fd.
private final class DescriptorState: @unchecked Sendable {
    private let lock = NSLock()
    private let descriptor: Int32
    private var closed = false

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    func withOpenDescriptor<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw ICETransportError.closed }
        return try body(descriptor)
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        Darwin.close(descriptor)
    }
}
