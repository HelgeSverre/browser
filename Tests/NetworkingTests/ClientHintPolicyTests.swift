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

    @Test func headerSourcesUseSchemeAndPortMatchingForBothFieldSpellings() {
        let policy = ClientHintPolicy(
            url: page,
            permissionsPolicy: [
                #"ch-dpr=("http://media.example.test" "https://cdn.test:*" "https://*.*.test")"#,
                #"ch-ua-arch=("https://*:8443")"#,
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
    }

    @Test func firstPartyStatusRequiresAnUnbrokenChainOfSameOriginFrames() {
        let root = ClientHintPolicy(url: page)
        let child = ClientHintPolicy(url: page, inherited: root.inherited(for: page, allow: nil, src: page))
        let cross = ClientHintPolicy(url: peer, inherited: child.inherited(for: peer, allow: nil, src: peer))
        let nested = ClientHintPolicy(url: page, inherited: cross.inherited(for: page, allow: nil, src: page))
        #expect(child.isFirstParty)
        #expect(!cross.isFirstParty)
        #expect(!nested.isFirstParty)
        #expect(!ClientHintPolicy(url: page, opaque: true).isFirstParty)
    }

    @Test func aFrameCanRestrictButNeverRestoreAnInheritedDenial() {
        let parent = ClientHintPolicy(url: page, permissionsPolicy: ["ch-ua-arch=(*)"])
        let allow = "ch-ua-arch; ch-ua-high-entropy-values 'none'"
        let inherited = parent.inherited(for: peer, allow: allow, src: peer)
        let child = ClientHintPolicy(url: peer, inherited: inherited)
        #expect(child.allows(high, for: peer))
        #expect(!child.allows(high, for: page))
        #expect(child.allows(low, for: page))
        #expect(!child.allowsHighEntropyValues)
        let grandchild = ClientHintPolicy(
            url: third,
            permissionsPolicy: ["ch-ua-high-entropy-values=*"],
            inherited: child.inherited(for: third, allow: "ch-ua-high-entropy-values *", src: third)
        )
        #expect(!grandchild.allowsHighEntropyValues)

        for denied in [
            parent.inherited(for: peer, allow: nil, src: peer),
            parent.inherited(for: peer, allow: allow, src: third),
            parent.inherited(for: peer, allow: "ch-ua-arch 'self'; ch-ua-arch *", src: peer),
            parent.inherited(for: peer, allow: "ch-ua-arch *", src: peer, opaque: true),
        ] {
            let restricted = ClientHintPolicy(
                url: peer,
                permissionsPolicy: ["ch-ua-arch=*"],
                inherited: denied
            )
            #expect(!restricted.allows(high, for: peer))
        }
    }

    @Test func delegatingARequestDoesNotGrantAChildWhenTheParentIsExcluded() {
        let parent = ClientHintPolicy(
            url: page,
            permissionsPolicy: ["ch-ua-arch=(\"https://media.example.test\")"]
        )
        #expect(parent.allows(high, for: peer))
        let inherited = parent.inherited(for: peer, allow: "ch-ua-arch *", src: peer)
        #expect(!ClientHintPolicy(url: peer, inherited: inherited).allows(high, for: peer))

        let defaults = ClientHintPolicy(url: page)
        #expect(!defaults.allows(high, for: peer))
        let explicit = defaults.inherited(for: peer, allow: "ch-ua-arch 'SRC'", src: peer)
        #expect(ClientHintPolicy(url: peer, inherited: explicit).allows(high, for: peer))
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
