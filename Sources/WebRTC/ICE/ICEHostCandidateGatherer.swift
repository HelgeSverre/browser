import Darwin
import Foundation

/// Controls which local interfaces can contribute host candidates. The browser
/// integration can replace published numeric candidates with mDNS names while
/// retaining the numeric endpoint privately for the socket binding.
public enum ICEInterfacePolicy: Sendable, Hashable {
    /// Interfaces that are up, running, and not loopback.
    case nonLoopback
    /// Loopback interfaces only. This is useful for paired local tests and
    /// diagnostics that must not select a physical network route.
    case loopbackOnly
    /// Useful only for local, paired tests and explicit developer use.
    case includingLoopback
    /// An allow-list of operating-system interface names.
    case named(Set<String>)
}

public struct ICECandidateTransportBinding: Sendable {
    public let candidate: ICECandidate
    public let transport: any ICEDatagramTransport

    public init(candidate: ICECandidate, transport: any ICEDatagramTransport) {
        self.candidate = candidate
        self.transport = transport
    }
}

public enum ICEHostCandidateGatherer {
    /// Opens one UDP socket for each permitted local address. These are real
    /// bindings, never placeholder candidates, and remain owned by the caller.
    public static func gather(
        component: UInt16 = 1,
        policy: ICEInterfacePolicy = .nonLoopback
    ) async throws -> [ICECandidateTransportBinding] {
        guard (1...256).contains(component) else { throw ICETransportError.invalidComponent(component) }
        var interfaceList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaceList) == 0, let interfaceList else {
            throw ICETransportError.socket(errno)
        }
        defer { freeifaddrs(interfaceList) }

        var addresses: [(name: String, index: UInt32, endpoint: ICEEndpoint)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = interfaceList
        while let interface = cursor {
            defer { cursor = interface.pointee.ifa_next }
            let flags = interface.pointee.ifa_flags
            let isUsable = (flags & UInt32(IFF_UP | IFF_RUNNING)) == UInt32(IFF_UP | IFF_RUNNING)
            guard isUsable, let address = interface.pointee.ifa_addr else { continue }
            let name = String(cString: interface.pointee.ifa_name)
            let isLoopback = (flags & UInt32(IFF_LOOPBACK)) != 0
            guard includes(name: name, loopback: isLoopback, policy: policy) else { continue }
            guard let endpoint = endpoint(from: address) else { continue }
            addresses.append((name, if_nametoindex(interface.pointee.ifa_name), endpoint))
        }

        var seen = Set<ICEEndpoint>()
        var bindings: [ICECandidateTransportBinding] = []
        for entry in addresses where seen.insert(entry.endpoint).inserted {
            let socket = try UDPDatagramSocket(bind: entry.endpoint)
            let bound = try await socket.localEndpoint
            let localPreference = UInt32(max(0, Int(UInt16.max) - Int(min(entry.index, UInt32(UInt16.max)))))
            let priority =
                (UInt32(126) << 24) | (localPreference << 8) | (UInt32(256) - UInt32(component))
            let foundation = candidateFoundation(
                interface: entry.name,
                endpoint: bound,
                component: component
            )
            let candidate = ICECandidate(
                foundation: foundation,
                component: component,
                priority: priority,
                endpoint: bound,
                type: .host
            )
            bindings.append(ICECandidateTransportBinding(candidate: candidate, transport: socket))
        }
        return bindings
    }

    private static func includes(name: String, loopback: Bool, policy: ICEInterfacePolicy) -> Bool {
        switch policy {
        case .nonLoopback:
            !loopback
        case .loopbackOnly:
            loopback
        case .includingLoopback:
            true
        case .named(let names):
            names.contains(name)
        }
    }

    /// ICE foundations contain only RFC 8445 `ice-char`s. Keep the
    /// address-derived discriminator opaque so it cannot reveal a literal host
    /// address in signaling.
    private static func candidateFoundation(
        interface: String,
        endpoint: ICEEndpoint,
        component: UInt16
    ) -> String {
        ICEFoundation.hostCandidate(interface: interface, endpoint: endpoint, component: component)
    }

    private static func endpoint(from address: UnsafeMutablePointer<sockaddr>) -> ICEEndpoint? {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            let value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            return ICEEndpoint(host: .ipv4(UInt32(bigEndian: value.sin_addr.s_addr)), port: 0)
        case AF_INET6:
            let value = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            let bytes = withUnsafeBytes(of: value.sin6_addr) { Array($0) }
            return ICEEndpoint(host: .ipv6(bytes, scopeID: value.sin6_scope_id), port: 0)
        default:
            return nil
        }
    }
}
