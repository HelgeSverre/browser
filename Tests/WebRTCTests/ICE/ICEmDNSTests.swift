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
}
