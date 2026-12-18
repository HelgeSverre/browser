import DOM
import Foundation
import HTML
import Networking
import Testing

@testable import Web

struct ClientHintMetadataTests {
    private let page = URL(string: "https://example.test/")!
    private let target = URL(string: "https://assets.test/")!

    @Test func onlyOriginalSecureTopLevelHeadMetadataIsEligible() throws {
        let document = HTMLParser.parse(
            """
            <head>
            <meta http-equiv=AcCePt-Ch content="Sec-CH-UA-Arch, DPR">
            <meta http-equiv=accept-ch content='Sec-CH-Width, "quoted"'>
            <meta http-equiv=delegate-ch content="Sec-CH-UA-Model https://assets.test">
            </head>
            <body><meta http-equiv=accept-ch content=Sec-CH-Width>
            """
        )
        let elements = document.descendants
        defer { withExtendedLifetime(document) {} }
        for (top, secure) in [(false, true), (true, false)] {
            #expect(ClientHintMetadata.capture(elements, isTopLevel: top, isSecureContext: secure).isEmpty)
        }
        let metadata = ClientHintMetadata.capture(elements, isTopLevel: true, isSecureContext: true)
        let meta = try #require(elements.first { $0.tag == "meta" })
        meta.attributes["content"] = "Sec-CH-UA-Bitness"
        var context = ClientHintContext(policy: ClientHintPolicy(url: page), requested: [.uaFullVersion])
        for element in elements { metadata[ObjectIdentifier(element)]?.apply(to: &context) }
        #expect(context.requested == [.uaFullVersion, .uaArch, .legacyDPR, .uaModel])
        #expect(context.policy?.allows(.uaModel, for: target) == true)
        #expect(context.policy?.allows(.uaArch, for: target) == false)
    }

    @Test(arguments: ["<script></script>", "<style></style>", "<link rel=stylesheet href=sheet>"])
    func onlyDelegateCHRequiresEarlyMetadata(_ prior: String) {
        let document = HTMLParser.parse(
            """
            <head>\(prior)
            <meta http-equiv=delegate-ch content="Sec-CH-UA-Arch https://assets.test">
            <meta http-equiv=accept-ch content=Sec-CH-UA-Model>
            </head>
            """
        )
        let metadata = ClientHintMetadata.capture(
            document.descendants,
            isTopLevel: true,
            isSecureContext: true
        )
        var context = ClientHintContext(policy: ClientHintPolicy(url: page))
        for element in document.descendants { metadata[ObjectIdentifier(element)]?.apply(to: &context) }
        #expect(context.requested == [.uaModel])
        #expect(context.policy?.allows(.uaArch, for: target) == false)
    }
}
