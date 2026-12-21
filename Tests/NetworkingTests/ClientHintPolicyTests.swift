import Foundation
import Testing

@testable import Networking

struct ClientHintPolicyTests {
    private let page = URL(string: "https://app.example.test/page")!
    private let peer = URL(string: "https://media.example.test/asset")!
    private let third = URL(string: "https://other.test/")!
    private let high = ClientHint.uaArch
    private let low = ClientHint.ua

    @Test func declarationsOverrideDefaultsForEachRequestOrigin() {
        let defaults = ClientHintPolicy(url: page)
        #expect(defaults.allows(low, for: peer))
        #expect(defaults.allows(high, for: page))
        #expect(!defaults.allows(high, for: peer))
        let mixed = ClientHintPolicy(url: page, permissionsPolicy: ["ch-ua=?0, ch-ua-arch=()"])
        #expect(mixed.allows(low, for: peer))
        #expect(!mixed.allows(high, for: page))

        let policy = ClientHintPolicy(
            url: page,
            permissionsPolicy: [
                "ch-ua=(), ch-ua-arch=(self \"https://*.example.test:443\")",
                "ch-ua-high-entropy-values=()",
            ]
        )
        #expect(!policy.allows(low, for: page))
        #expect(!policy.allowsHighEntropyValues)
        #expect(policy.allows(high, for: peer))
        #expect(!policy.allows(high, for: URL(string: "https://example.test/")!))
        #expect(!policy.allows(high, for: URL(string: "https://media.example.test:8443/")!))
        #expect(!policy.allows(high, for: URL(string: "https://notexample.test/")!))
        #expect(!policy.allows(high, for: third))
    }

    @Test func mediaCaptureFeaturesDefaultToSelfAndRespectDeclarations() {
        let defaults = ClientHintPolicy(url: page)
        #expect(defaults.allowsFeature("camera"))
        #expect(defaults.allowsFeature("microphone"))
        #expect(!defaults.allowsFeature("camera", for: HTTPOrigin(peer)))
        #expect(!defaults.allowsFeature("microphone", for: HTTPOrigin(peer)))

        let denied = ClientHintPolicy(
            url: page,
            permissionsPolicy: ["camera=(), microphone=(\"https://media.example.test\")"]
        )
        #expect(!denied.allowsFeature("camera"))
        #expect(!denied.allowsFeature("microphone"))
        #expect(denied.allowsFeature("microphone", for: HTTPOrigin(peer)))
    }

    @Test func headerSourcesUseSchemeAndPortMatchingForBothFieldSpellings() {
        let policy = ClientHintPolicy(
            url: page,
            permissionsPolicy: [
                #"ch-dpr=("http://media.example.test" "https://cdn.test:*" "https://*.*.test")"#,
                #"ch-ua-arch=("https://*:8443")"#,
                #"ch-ua-bitness=("http://127.0.0.1:8000")"#,
            ]
        )
        let otherPort = URL(string: "https://cdn.test:8443/")!
        for field in [ClientHint.legacyDPR, .dpr] {
            #expect(policy.allows(field, for: peer))
            #expect(policy.allows(field, for: otherPort))
            #expect(!policy.allows(field, for: page))
        }
        #expect(policy.allows(high, for: otherPort))
        #expect(!policy.allows(high, for: peer))
        #expect(policy.allows(.uaBitness, for: URL(string: "http://127.0.0.1:8000")!))
        #expect(!policy.allows(.uaBitness, for: URL(string: "http://127.0.0.1:8001")!))
        #expect(!policy.allows(high, for: URL(string: "https://127.0.0.1:8443")!))
    }

    @Test func firstPartyStatusRequiresAnUnbrokenChainOfSameOriginFrames() {
        let root = ClientHintPolicy(url: page)
        let child = ClientHintPolicy(url: page, container: root.container(allow: nil, src: page))
        let cross = ClientHintPolicy(url: peer, container: child.container(allow: nil, src: peer))
        let nested = ClientHintPolicy(url: page, container: cross.container(allow: nil, src: page))
        #expect(child.isFirstParty)
        #expect(!cross.isFirstParty)
        #expect(!nested.isFirstParty)
        #expect(!ClientHintPolicy(url: page, opaque: true).isFirstParty)
    }

    @Test func aFrameCanRestrictButNeverRestoreAnInheritedDenial() {
        let parent = ClientHintPolicy(url: page, permissionsPolicy: ["ch-ua-arch=(*)"])
        let allow = "ch-ua-arch; ch-ua-high-entropy-values 'none'"
        let inherited = parent.container(allow: allow, src: peer)
        let child = ClientHintPolicy(url: peer, container: inherited)
        #expect(child.allows(high, for: peer))
        #expect(!child.allows(high, for: page))
        #expect(child.allows(low, for: page))
        #expect(!child.allowsHighEntropyValues)
        let grandchild = ClientHintPolicy(
            url: third,
            permissionsPolicy: ["ch-ua-high-entropy-values=*"],
            container: child.container(allow: "ch-ua-high-entropy-values *", src: third)
        )
        #expect(!grandchild.allowsHighEntropyValues)

        for denied in [
            parent.container(allow: nil, src: peer),
            parent.container(allow: allow, src: third),
            parent.container(allow: "ch-ua-arch 'self'; ch-ua-arch *", src: peer),
        ] {
            let restricted = ClientHintPolicy(
                url: peer,
                permissionsPolicy: ["ch-ua-arch=*"],
                container: denied
            )
            #expect(!restricted.allows(high, for: peer))
        }
    }

    @Test func opaqueDocumentsSeparateLocalPermissionsFromNetworkDelegation() {
        let feature = "ch-ua-high-entropy-values"
        let root = ClientHintPolicy(url: page)
        let sandbox = root.container(allow: "ch-ua-arch *", src: peer, sandboxed: true)
        let child = ClientHintPolicy(
            url: peer,
            permissionsPolicy: ["\(feature)=(self), ch-ua-arch=*"],
            container: sandbox,
            opaque: true
        )
        #expect(child.allowsHighEntropyValues)
        #expect(!child.allowsFeature(feature, for: HTTPOrigin(peer)))
        #expect(!child.isFirstParty)
        #expect(!child.allows(low, for: peer))
        #expect(!child.allowsAnyOrigin(high))
        #expect(!child.allows(high, for: peer))
        let context = ClientHintContext(policy: child, requested: [high])
        #expect(context.sent(for: peer, persisted: [low]).isEmpty)
        #expect(context.available(for: peer).isEmpty)
        let denied = ClientHintPolicy(
            url: peer,
            permissionsPolicy: ["\(feature)=()"],
            container: sandbox,
            opaque: true
        )
        #expect(!denied.allowsHighEntropyValues)
        let nested = denied.container(allow: "\(feature) *", src: third, sandboxed: true)
        #expect(!nested.declaredPolicy.allowsHighEntropyValues)
        let explicit = ClientHintPolicy(
            url: page,
            permissionsPolicy: ["\(feature)=(self \"https://media.example.test\")"]
        )
        let container = explicit.container(allow: "\(feature) *", src: peer)
        #expect(ClientHintPolicy(url: peer, container: container).allowsHighEntropyValues)
        #expect(!ClientHintPolicy(url: peer, container: container, opaque: true).allowsHighEntropyValues)
    }

    @Test func delegatingARequestDoesNotGrantAChildWhenTheParentIsExcluded() {
        let parent = ClientHintPolicy(
            url: page,
            permissionsPolicy: ["ch-ua-arch=(\"https://media.example.test\")"]
        )
        #expect(parent.allows(high, for: peer))
        let inherited = parent.container(allow: "ch-ua-arch *", src: peer)
        #expect(!ClientHintPolicy(url: peer, container: inherited).allows(high, for: peer))

        let defaults = ClientHintPolicy(url: page)
        #expect(!defaults.allows(high, for: peer))
        let explicit = defaults.container(allow: "ch-ua-arch 'SRC'", src: peer)
        #expect(ClientHintPolicy(url: peer, container: explicit).allows(high, for: peer))
    }

    @Test func delegateCHAddsOnlyConcreteOriginsToTheRequestedFeature() {
        var policy = ClientHintPolicy(url: page)
        let hints = policy.applyDelegateCH(
            "Sec-CH-UA-Arch https://media.example.test/; sec-ch-ua-arch https://other.test; unknown *"
        )
        #expect(hints == [high])
        #expect(policy.allows(high, for: page))
        #expect(policy.allows(high, for: peer))
        #expect(!policy.allows(high, for: third))
        _ = policy.applyDelegateCH("sec-ch-ua-arch * 'self' https://user@other.test")
        #expect(!policy.allows(high, for: third))
        _ = policy.applyDelegateCH("sec-ch-ua-arch https://other.test")
        #expect(policy.allows(high, for: third))
        #expect(policy.allows(high, for: peer))

        var unrestricted = ClientHintPolicy(url: page, permissionsPolicy: ["ch-ua-arch=*"])
        let skipped = unrestricted.applyDelegateCH("Sec-CH-UA-Arch https://other.test")
        #expect(skipped.isEmpty)
    }
}
