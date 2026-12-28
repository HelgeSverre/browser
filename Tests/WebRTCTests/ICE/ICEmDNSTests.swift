import Foundation
import Testing

@testable import WebRTC

@Suite("mDNS host candidate privacy")
struct ICEMDNSTests {
    private let privateEndpoint = ICEEndpoint(host: .ipv4(0xC0A8_0107), port: 50_000)

    @Test func advertisementReplacesOnlyTheSignalingEndpoint() throws {
        let candidate = ICECandidate(
            foundation: "host-a",
            priority: 1,
            endpoint: privateEndpoint,
            type: .host
        )
        let advertisement = try ICEMDNSCandidatePolicy.advertise(candidate, hostname: "rtc-abc123.local.")
        #expect(
            advertisement.candidateForSignaling.endpoint
                == ICEEndpoint(host: .hostname("rtc-abc123.local"), port: 50_000)
        )
        #expect(advertisement.candidateForSignaling.relatedEndpoint == nil)
        #expect(advertisement.localTransportCandidate == candidate)
    }

    @Test func dnsPresentationFormsCanonicalizeToTheSameMDNSHostname() throws {
        let candidate = ICECandidate(
            foundation: "host-a",
            priority: 1,
            endpoint: privateEndpoint,
            type: .host
        )

        for hostname in ["peer-id.local", "peer-id.local."] {
            let advertisement = try ICEMDNSCandidatePolicy.advertise(candidate, hostname: hostname)
            #expect(
                advertisement.candidateForSignaling.endpoint
                    == ICEEndpoint(host: .hostname("peer-id.local"), port: 50_000)
            )
            #expect(ICECandidateAdvertisement.canonicalLocalHostname(hostname) == "peer-id.local.")
        }
    }

    @Test func resolvedCandidateRetainsSignaledPortAndMetadata() throws {
        let advertised = ICECandidate(
            foundation: "host-a",
            priority: 1,
            endpoint: .init(host: .hostname("rtc-abc123.local."), port: 50_000),
            type: .host
        )
        let resolved = try ICEMDNSCandidatePolicy.resolve(
            advertised,
            endpoint: ICEEndpoint(host: .ipv6(Array(repeating: 0, count: 15) + [1], scopeID: 4), port: 0)
        )
        #expect(resolved.endpoint.port == 50_000)
        #expect(resolved.endpoint.host == .ipv6(Array(repeating: 0, count: 15) + [1], scopeID: 4))
        #expect(resolved.foundation == advertised.foundation)
    }

    @Test func numericAndMalformedNamesCannotBecomeAdvertisements() {
        let numeric = ICECandidate(foundation: "x", priority: 1, endpoint: privateEndpoint, type: .host)
        for hostname in [
            "192.168.1.7", "peer.example", "peer.other.local", "-peer.local", "peer-.local",
            "peer.local..",
        ] {
            #expect(throws: ICEMDNSError.invalidHostname) {
                try ICEMDNSCandidatePolicy.advertise(numeric, hostname: hostname)
            }
        }
        let relay = ICECandidate(foundation: "x", priority: 1, endpoint: privateEndpoint, type: .relay)
        #expect(throws: ICEMDNSError.hostCandidateRequired) {
            try ICEMDNSCandidatePolicy.advertise(relay, hostname: "rtc-valid.local.")
        }
    }

    @Test func suppressingHostCandidatesDoesNotRevealNumericAddress() async throws {
        let publisher = ICEMDNSPublisher()
        let publications = try await publisher.publish(
            [ICECandidate(foundation: "x", priority: 1, endpoint: privateEndpoint, type: .host)],
            policy: .suppressHostCandidates
        )
        #expect(publications.isEmpty)
    }

    @Test func publishedHostCandidatesResolveWithoutProbingDelay() async throws {
        let ipv4 = ICECandidate(
            foundation: "host-v4",
            priority: 1,
            endpoint: ICEEndpoint(host: .ipv4(0xC000_0201), port: 50_001),
            type: .host
        )
        let ipv6 = ICECandidate(
            foundation: "host-v6",
            priority: 2,
            endpoint: ICEEndpoint(
                host: .ipv6(
                    [0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
                    scopeID: 0
                ),
                port: 50_002
            ),
            type: .host
        )
        let publisher = ICEMDNSPublisher()
        defer { Task { await publisher.close() } }
        let publications = try await publisher.publish([ipv4, ipv6])
        #expect(publications.count == 2)

        let clock = ContinuousClock()
        for (expected, publication) in zip([ipv4, ipv6], publications) {
            let start = clock.now
            let resolved = try await ICEMDNSResolver.resolve(publication.advertisement.candidateForSignaling)
            let elapsed = start.duration(to: clock.now)
            #expect(resolved.count == 1)
            #expect(resolved[0].endpoint == expected.endpoint)
            // RFC 6762 initial probing with kDNSServiceFlagsUnique takes ~650-970 ms.
            #expect(elapsed < .milliseconds(400))
        }
    }
}
