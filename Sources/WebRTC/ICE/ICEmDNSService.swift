import Darwin
import Dispatch
import Foundation
import dnssd

/// A live DNS-SD registration. Keeping this object alive keeps the hostname
/// reachable on the local network. Releasing it withdraws the mDNS record.
public final class ICEMDNSPublication: @unchecked Sendable {
    public enum Status: Sendable, Equatable {
        case active
        case failed(Int32)
    }

    public let advertisement: ICECandidateAdvertisement
    public let hostname: String

    private let queue: DispatchQueue
    private let lifetime: DNSServiceLifetime
    private let state: RegistrationState

    fileprivate init(
        advertisement: ICECandidateAdvertisement,
        hostname: String,
        queue: DispatchQueue,
        lifetime: DNSServiceLifetime,
        state: RegistrationState
    ) {
        self.advertisement = advertisement
        self.hostname = hostname
        self.queue = queue
        self.lifetime = lifetime
        self.state = state
    }

    public var status: Status { state.status }

    deinit {
        let lifetime = lifetime
        queue.async {
            lifetime.deallocate()
        }
    }
}

/// Publishes fresh, per-candidate `.local.` hostnames with macOS DNS-SD.
/// It exposes only hostname candidates to upper layers and leaves socket-bound
/// numeric candidates in the ICE transport.
public actor ICEMDNSPublisher {
    private let queue = DispatchQueue(label: "Browser.WebRTC.mDNS")
    private var publications: [ICEMDNSPublication] = []

    public init() {}

    public func publish(
        _ candidates: [ICECandidate],
        policy: ICEHostCandidatePublicationPolicy = .mdns
    ) async throws -> [ICEMDNSPublication] {
        guard policy == .mdns else { return [] }
        var result: [ICEMDNSPublication] = []
        for candidate in candidates where candidate.type == .host {
            let hostname = UUID().uuidString.lowercased() + ".local."
            let advertisement = try ICEMDNSCandidatePolicy.advertise(candidate, hostname: hostname)
            let publication = try await register(advertisement: advertisement, hostname: hostname)
            result.append(publication)
        }
        publications.append(contentsOf: result)
        return result
    }

    public func close() {
        publications.removeAll()
    }

    private func register(advertisement: ICECandidateAdvertisement, hostname: String) async throws
        -> ICEMDNSPublication
    {
        let record = try Self.record(for: advertisement.localTransportCandidate.endpoint)
        let state = RegistrationState()
        let callbackContext = Unmanaged.passRetained(state).toOpaque()
        var reference: DNSServiceRef?
        let connectionResult = DNSServiceCreateConnection(&reference)
        guard connectionResult == kDNSServiceErr_NoError, let reference else {
            Unmanaged<RegistrationState>.fromOpaque(callbackContext).release()
            throw ICEMDNSError.registrationFailed(connectionResult)
        }
        let lifetime = DNSServiceLifetime(
            reference: reference,
            callbackContext: callbackContext,
            contextKind: .registration
        )
        var recordReference: DNSRecordRef?
        let registrationResult = hostname.withCString { name in
            record.data.withUnsafeBytes { bytes in
                DNSServiceRegisterRecord(
                    reference,
                    &recordReference,
                    // Each host candidate uses a fresh UUIDv4 `.local.` name, so
                    // skip RFC 6762 initial probing while keeping conflict resolution.
                    DNSServiceFlags(kDNSServiceFlagsKnownUnique | kDNSServiceFlagsForceMulticast),
                    0,
                    name,
                    record.type,
                    UInt16(kDNSServiceClass_IN),
                    UInt16(record.data.count),
                    bytes.baseAddress,
                    0,
                    registrationCallback,
                    callbackContext
                )
            }
        }
        guard registrationResult == kDNSServiceErr_NoError else {
            lifetime.deallocate()
            throw ICEMDNSError.registrationFailed(registrationResult)
        }
        let schedulingResult = DNSServiceSetDispatchQueue(reference, queue)
        guard schedulingResult == kDNSServiceErr_NoError else {
            lifetime.deallocate()
            throw ICEMDNSError.registrationFailed(schedulingResult)
        }
        // Wait for mDNSResponder to accept the KnownUnique record (~0.3 ms) so
        // an immediate peer LocalOnly lookup does not race into multicast fallback.
        do {
            try await withTaskCancellationHandler {
                try await state.waitForInitialConfirmation()
            } onCancel: {
                state.cancelInitialWait()
            }
        } catch {
            queue.async {
                lifetime.deallocate()
            }
            throw error
        }
        return ICEMDNSPublication(
            advertisement: advertisement,
            hostname: hostname,
            queue: queue,
            lifetime: lifetime,
            state: state
        )
    }

    private static func record(for endpoint: ICEEndpoint) throws -> (type: UInt16, data: Data) {
        switch endpoint.host {
        case .ipv4(let address):
            var data = Data()
            data.appendNetwork(address)
            return (UInt16(kDNSServiceType_A), data)
        case .ipv6(let bytes, _):
            guard bytes.count == 16 else { throw ICEMDNSError.numericEndpointRequired }
            return (UInt16(kDNSServiceType_AAAA), Data(bytes))
        case .hostname:
            throw ICEMDNSError.numericEndpointRequired
        }
    }

}

/// Resolves remote `.local.` candidate names with mDNS and returns numeric
/// candidates for ICE checks. The hostname remains outside ICE's socket path.
public enum ICEMDNSResolver {
    public static func resolve(_ candidate: ICECandidate) async throws -> [ICECandidate] {
        guard case .hostname(let hostname) = candidate.endpoint.host else { return [candidate] }
        guard let hostname = ICECandidateAdvertisement.canonicalLocalHostname(hostname) else {
            throw ICEMDNSError.invalidHostname
        }
        try Task.checkCancellation()
        do {
            return try await Resolution(candidate: candidate, hostname: hostname, localOnly: true).run()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return try await Resolution(candidate: candidate, hostname: hostname, localOnly: false).run()
        }
    }
}

private final class RegistrationState: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ICEMDNSPublication.Status = .active
    private var initialResult: Result<Void, Error>?
    private var initialContinuation: CheckedContinuation<Void, Error>?

    var status: ICEMDNSPublication.Status {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func waitForInitialConfirmation() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let initialResult {
                lock.unlock()
                continuation.resume(with: initialResult)
                return
            }
            initialContinuation = continuation
            lock.unlock()
        }
    }

    func cancelInitialWait() {
        completeInitial(.failure(CancellationError()))
    }

    func didRegister(_ code: Int32) {
        if code != kDNSServiceErr_NoError {
            didFail(code)
            completeInitial(.failure(ICEMDNSError.registrationFailed(code)))
        } else {
            completeInitial(.success(()))
        }
    }

    private func completeInitial(_ result: Result<Void, Error>) {
        lock.lock()
        guard initialResult == nil else {
            lock.unlock()
            return
        }
        initialResult = result
        let continuation = initialContinuation
        initialContinuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func didFail(_ code: Int32) {
        lock.lock()
        defer { lock.unlock() }
        value = .failed(code)
    }
}

/// Owns the C resources that must be released together exactly once. The lock
/// serializes a DNS-SD callback, cancellation, and final object destruction.
private final class DNSServiceLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var reference: DNSServiceRef?
    private var callbackContext: UnsafeMutableRawPointer?
    private let contextKind: DNSServiceContextKind

    init(
        reference: DNSServiceRef,
        callbackContext: UnsafeMutableRawPointer,
        contextKind: DNSServiceContextKind
    ) {
        self.reference = reference
        self.callbackContext = callbackContext
        self.contextKind = contextKind
    }

    func deallocate() {
        lock.lock()
        let reference = reference
        self.reference = nil
        let callbackContext = callbackContext
        self.callbackContext = nil
        lock.unlock()
        if let reference { DNSServiceRefDeallocate(reference) }
        if let callbackContext { releaseCallbackContext(callbackContext, kind: contextKind) }
    }
}

private enum DNSServiceContextKind: Sendable {
    case registration
    case resolution
}

private func releaseCallbackContext(_ context: UnsafeMutableRawPointer, kind: DNSServiceContextKind) {
    switch kind {
    case .registration:
        Unmanaged<RegistrationState>.fromOpaque(context).release()
    case .resolution:
        Unmanaged<Resolution>.fromOpaque(context).release()
    }
}

private let registrationCallback: DNSServiceRegisterRecordReply = { _, _, _, errorCode, context in
    guard let context else { return }
    Unmanaged<RegistrationState>.fromOpaque(context).takeUnretainedValue().didRegister(errorCode)
}

private final class Resolution: @unchecked Sendable {
    private let candidate: ICECandidate
    private let hostname: String
    private let localOnly: Bool
    private let queue = DispatchQueue(label: "Browser.WebRTC.mDNS.Resolve")
    private let lock = NSLock()
    private var endpoints: Set<ICEEndpoint> = []
    private var continuation: CheckedContinuation<[ICECandidate], Error>?
    private var lifetime: DNSServiceLifetime?
    private var completed = false

    init(candidate: ICECandidate, hostname: String, localOnly: Bool) {
        self.candidate = candidate
        self.hostname = hostname
        self.localOnly = localOnly
    }

    func run() async throws -> [ICECandidate] {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !completed else {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                let context = Unmanaged.passRetained(self).toOpaque()
                lock.unlock()
                // Return negative results immediately when checking local registrations
                // so remote LAN names fall back to multicast without waiting.
                let queryFlags =
                    localOnly
                    ? DNSServiceFlags(kDNSServiceFlagsReturnIntermediates)
                    : DNSServiceFlags(kDNSServiceFlagsForceMulticast)
                let interfaceIndex =
                    localOnly
                    ? UInt32(kDNSServiceInterfaceIndexLocalOnly)
                    : UInt32(kDNSServiceInterfaceIndexAny)
                var reference: DNSServiceRef?
                let result = hostname.withCString { name in
                    DNSServiceGetAddrInfo(
                        &reference,
                        queryFlags,
                        interfaceIndex,
                        DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6),
                        name,
                        resolutionCallback,
                        context
                    )
                }
                guard result == kDNSServiceErr_NoError, let reference else {
                    Unmanaged<Resolution>.fromOpaque(context).release()
                    finish(.failure(ICEMDNSError.resolutionFailed(result)))
                    return
                }
                let lifetime = DNSServiceLifetime(
                    reference: reference,
                    callbackContext: context,
                    contextKind: .resolution
                )
                lock.lock()
                guard !completed else {
                    lock.unlock()
                    lifetime.deallocate()
                    return
                }
                self.lifetime = lifetime
                let queueResult = DNSServiceSetDispatchQueue(reference, queue)
                if queueResult != kDNSServiceErr_NoError {
                    self.lifetime = nil
                }
                lock.unlock()
                guard queueResult == kDNSServiceErr_NoError else {
                    lifetime.deallocate()
                    finish(.failure(ICEMDNSError.resolverUnavailable(queueResult)))
                    return
                }
            }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
    }

    func receive(flags: DNSServiceFlags, errorCode: Int32, address: UnsafePointer<sockaddr>?) {
        let isLocalMiss = localOnly && errorCode == kDNSServiceErr_NoSuchRecord
        guard errorCode == kDNSServiceErr_NoError || isLocalMiss else {
            finish(.failure(ICEMDNSError.resolutionFailed(errorCode)))
            return
        }
        if errorCode == kDNSServiceErr_NoError,
            flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0,
            let address,
            let endpoint = endpoint(from: address)
        {
            lock.lock()
            endpoints.insert(endpoint)
            lock.unlock()
        }
        if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0 {
            lock.lock()
            let resolved = endpoints.map { endpoint in
                try? ICEMDNSCandidatePolicy.resolve(candidate, endpoint: endpoint)
            }.compactMap { $0 }
            lock.unlock()
            finish(resolved.isEmpty ? .failure(ICEMDNSError.noAddresses) : .success(resolved))
        }
    }

    private func endpoint(from address: UnsafePointer<sockaddr>) -> ICEEndpoint? {
        var storage = sockaddr_storage()
        let byteCount = min(Int(address.pointee.sa_len), MemoryLayout<sockaddr_storage>.size)
        guard byteCount > 0 else { return nil }
        withUnsafeMutableBytes(of: &storage) { destination in
            destination.baseAddress?.copyMemory(from: address, byteCount: byteCount)
        }
        guard let endpoint = ICEEndpoint(socketAddress: storage) else { return nil }
        return ICEEndpoint(host: endpoint.host, port: candidate.endpoint.port)
    }

    private func finish(_ result: Result<[ICECandidate], Error>) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let continuation = continuation
        self.continuation = nil
        let lifetime = lifetime
        self.lifetime = nil
        lock.unlock()
        if let lifetime {
            queue.async {
                lifetime.deallocate()
            }
        }
        continuation?.resume(with: result)
    }
}

private let resolutionCallback: DNSServiceGetAddrInfoReply = {
    _,
    flags,
    _,
    errorCode,
    _,
    address,
    _,
    context in
    guard let context else { return }
    Unmanaged<Resolution>.fromOpaque(context).takeUnretainedValue().receive(
        flags: flags,
        errorCode: errorCode,
        address: address
    )
}
