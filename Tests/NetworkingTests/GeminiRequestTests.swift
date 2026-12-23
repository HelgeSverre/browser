import Foundation
import Testing

@testable import Networking

struct GeminiRequestTests {
    @Test(arguments: [
        ("gemini://example.test", "gemini://example.test/"),
        ("GEMINI://Example.test?a%20b", "gemini://example.test/?a%20b"),
        ("gemini://example.test:1966/A?b#c", "gemini://example.test:1966/A?b"),
        ("gemini://[::1]/a", "gemini://[::1]/a"),
    ])
    func theRequestIsTheAddressWithoutItsFragment(address: String, line: String) throws {
        let url = try #require(URL(string: address))
        let request = try #require(GeminiRequest(url))
        #expect(String(decoding: request.request, as: UTF8.self) == line + "\r\n")
        #expect(request.port == url.port ?? 1965)
        #expect(!request.host.contains("["))
    }

    @Test func anAddressAServerMustRejectIsNotRequested() throws {
        let start = "gemini://example.test/"
        let longest = start + String(repeating: "a", count: 1024 - start.utf8.count)
        #expect(try GeminiRequest(#require(URL(string: longest))) != nil)
        for address in [
            longest + "a", "gemini://name@example.test/", "gemini://:x@example.test/", "gemini:a",
        ] {
            #expect(try GeminiRequest(#require(URL(string: address))) == nil)
        }
    }

    @Test func aStatusLineNeedsTwoDigitsInRange() throws {
        let prompt = try #require(GeminiReply(line: "19 Wie hei\u{DF}t du?"))
        #expect(prompt.kind == .input && prompt.message == "Wie hei\u{DF}t du?")
        #expect(GeminiReply(line: "51")?.kind == .permanentFailure)
        for line in ["", "2", "09 a", "70 a", "200 a", "2x a", "20text/plain"] {
            #expect(GeminiReply(line: line) == nil)
        }
    }

    @Test func anAnswerReplacesTheQuery() throws {
        let url = try #require(URL(string: "gemini://example.test/ask?old=1#part"))
        let answer = url.answering(with: "a+b & c\r\n\u{E9}?")
        #expect(answer?.absoluteString == "gemini://example.test/ask?a%2Bb%20%26%20c%0A%C3%A9%3F")
    }

    @Test func aServerIsNewAgainWhenItsCertificateExpires() {
        let expiry = Date(timeIntervalSince1970: 1000)
        let certificate = ServerCertificate(fingerprint: "ab", expires: expiry)
        var servers = KnownServers()
        servers.remember(certificate, of: "example.test:1965")
        #expect(servers.certificate(of: "example.test:1965", at: expiry - 1) == certificate)
        #expect(servers.certificate(of: "example.test:1965", at: expiry) == nil)
        #expect(servers.certificate(of: "example.test:1966", at: expiry - 1) == nil)
    }
}
