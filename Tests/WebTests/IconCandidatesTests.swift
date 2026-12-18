import Foundation
import HTML
import Testing

@testable import Web

struct IconCandidatesTests {
    private func candidates(
        _ html: String,
        url: String = "https://example.test/page",
        base: String? = nil,
        width: Double = 600,
        pixels: Int = 32,
        csp: [String] = [],
        fallback: Bool = true
    ) -> [String] {
        let documentURL = URL(string: url)!
        return IconCandidates(
            in: HTMLParser.parse(html).descendants,
            documentURL: documentURL,
            baseURL: base.map { URL(string: $0)! } ?? documentURL
        ).urls(
            viewportWidth: width,
            targetPixels: pixels,
            policy: ScriptPolicy(documentURL: documentURL, headerValues: csp).iconRequestPolicy,
            allowFallback: fallback
        ).map(\.absoluteString)
    }

    @Test func linkRelationTypeAndMediaDetermineEligibility() {
        let html = """
            <link rel="shortcut ICON" href=" mark.ico " type="image/x-icon">
            <link rel="alternate&#12;icon" href="../day" type="IMAGE/SVG+XML; charset=utf-8" media="(min-width: 600px)">
            <link rel="iconic" href="other">
            <link rel="icon" href="video" type="video/mp4">
            <link rel="icon" href="unknown" type="image/unknown">
            <link rel="icon" href="blank" media="print">
            <link rel="icon" href=" ">
            <svg><link rel="icon" href="graphic"/></svg>
            <a rel="icon" href="anchor"></a>
            """
        let base = "https://static.test/img/"
        #expect(candidates(html, base: base) == ["https://static.test/day", base + "mark.ico"])
        #expect(candidates(html, base: base, width: 599) == [base + "mark.ico"])
    }

    @Test func bestDeclaredSizeWinsWithLastLinkBreakingTies() {
        let html = """
            <link rel="icon" href="multi" sizes="16x16 32X32">
            <link rel="icon" href="vector" sizes="AnY">
            <link rel="icon" href="big" sizes="48x48">
            <link rel="icon" href="small" sizes="24x24">
            <link rel="icon" href="bad" sizes="032x32 32x+32 32x32x32 32x0 32x 999999999999999999999x32">
            """
        let root = "https://example.test/"
        #expect(candidates(html) == ["vector", "multi", "big", "small", "bad"].map { root + $0 })
        #expect(candidates(html, pixels: 16) == ["vector", "multi", "small", "big", "bad"].map { root + $0 })
        #expect(candidates(html, pixels: 64) == ["vector", "big", "multi", "small", "bad"].map { root + $0 })

        let shapes = """
            <link rel=icon href=square sizes=24x24>
            <link rel=icon href=wide sizes=32x16>
            <link rel=icon href=unknown sizes=0x0>
            """
        #expect(candidates(shapes) == ["square", "wide", "unknown"].map { root + $0 })
    }

    @Test func normalizedDuplicatesKeepTheirBestRankAndAllDistinctFallbacks() {
        let html = """
            <link rel="icon" href="one" sizes="32x32">
            <link rel="icon" href="extra">
            <link rel="icon" href="four">
            <link rel="icon" href="three">
            <link rel="icon" href="two" media="">
            <link rel="icon" href="https://EXAMPLE.TEST:443/dir/%2e%2e/one#mark">
            <link rel="icon" href="https://other.test/disallowed" sizes="any">
            """
        let expected = ["one", "two", "three", "four", "extra"].map { "https://example.test/" + $0 }
        #expect(candidates(html, csp: ["img-src 'self'"]) == expected)
        #expect(candidates(html, csp: ["default-src 'nonce-A' 'self' 'strict-dynamic'"]) == expected)
    }

    @Test func fallbackUsesTheHTTPDocumentOriginOnlyWhenPermitted() {
        let html = #"<link rel="apple-touch-icon" href="custom">"#
        let url = "http://user:pass@example.test:8080/dir/page?q#fragment"
        let base = "https://static.test/"
        #expect(candidates(html, url: url, base: base) == ["http://example.test:8080/favicon.ico"])
        #expect(candidates(html) == ["https://example.test/favicon.ico"])
        #expect(candidates(html, fallback: false).isEmpty)
        #expect(candidates(html, url: "file:///dir/page", base: base).isEmpty)
        #expect(candidates(html, csp: ["img-src 'none'"]).isEmpty)
    }

    @Test func ineligibleIconLinksStillSuppressFallback() {
        #expect(candidates("<link rel=icon>").isEmpty)
        #expect(candidates("<link rel=icon href=a media=print>").isEmpty)
        #expect(candidates("<link rel=icon href=a type=text/plain>").isEmpty)
        #expect(candidates("<link rel=icon href=https://other.test/a>", csp: ["img-src 'self'"]).isEmpty)
    }

    @Test func explicitLocalIconsRespectTheDocumentPolicy() {
        let html = """
            <link rel="icon" href="file:///dir/icon.png" type="image/png">
            <link rel="icon" href="data:image/gif;base64,AA==" type="image/gif">
            """
        let data = "data:image/gif;base64,AA=="
        #expect(candidates(html, url: "file:///dir/page") == [data, "file:///dir/icon.png"])
        #expect(candidates(html, fallback: false) == [data])
    }
}
