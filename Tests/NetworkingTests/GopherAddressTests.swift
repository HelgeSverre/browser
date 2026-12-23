import Foundation
import Testing

@testable import Networking

struct GopherAddressTests {
    @Test(arguments: [
        ("gopher://example.test", "1", ""),
        ("gopher://example.test/", "1", ""),
        ("GOPHER://example.test:7070/0/docs/a%20b", "0", "/docs/a b"),
        ("gopher://example.test/1/find?name#part", "1", "/find?name"),
        ("gopher://example.test/9caf%E9%23%25", "9", "caf\u{E9}#%"),
        ("gopher://[::1]/0x", "0", "x"),
    ])
    func selectorsAreTheDecodedBytesAfterTheType(text: String, type: String, selector: String) throws {
        let url = try #require(URL(string: text))
        let address = try #require(GopherAddress(url))
        #expect(address.type == type.utf8.first)
        #expect(address.selector == selector.data(using: .isoLatin1))
        #expect(address.search == nil)
        #expect(address.port == (text.contains("7070") ? 7070 : 70))
        #expect(!address.host.contains("["))
    }

    @Test(arguments: [
        "gopher://example.test/0a%0D%0Ab", "gopher://example.test/0a%0A", "gopher://example.test/0a%00",
        "gopher://example.test/7a%09b%0D", "gopher://example.test/0a%09b%09+",
        "gopher://user@example.test/0a",
        "gopher:///0a", "https://example.test/0a",
    ])
    func addressesThatCouldSendMoreThanOneLineAreRejected(text: String) throws {
        #expect(GopherAddress(try #require(URL(string: text))) == nil)
    }

    @Test(arguments: [
        "", "/a b?c=d#e%f", "/../up/./here/..", "/caf\u{E9}", "//double//", "a\\b|c<d>\"e\"^`{}[]", "GET /?x",
    ])
    func generatedAddressesKeepTheSelector(text: String) throws {
        let selector = try #require(text.data(using: .isoLatin1))
        for host in ["example.test", "::1", "127.0.0.1"] {
            let address = try #require(GopherAddress(host: host, port: 7070, type: 0x31, selector: selector))
            let url = try #require(address.url)
            #expect(GopherAddress(url) == address)
            #expect(url.standardized.absoluteString == url.absoluteString)
        }
    }

    @Test func aSearchSendsTheSelectorATabAndTheWordsOnOneLine() throws {
        let url = try #require(URL(string: "gopher://example.test/7/find"))
        let server = try #require(GopherAddress(url))
        #expect(server.request == Data("/find\r\n".utf8))
        let search = try #require(server.searching(for: "two\r\nwords\tå"))
        #expect(search.request == Data("/find\ttwo words å\r\n".utf8))
        #expect(try GopherAddress(#require(search.url)) == search)
    }

    @Test(arguments: [
        ("0", "x", "text/plain"), ("h", "x", "text/html"), ("1", "x", "application/gopher-menu"),
        ("7", "x", "application/gopher-menu"), ("9", "GIF89a", "application/octet-stream"),
        ("g", "GIF89a......", "image/gif"), ("I", "\u{FF}\u{D8}\u{FF}.........", "image/jpeg"),
        ("I", "not an image", "application/octet-stream"),
    ])
    func theItemTypeAndForImagesTheBytesDecideTheFormat(type: String, body: String, expected: String) throws {
        let item = try #require(type.utf8.first)
        let address = try #require(
            GopherAddress(host: "example.test", type: item, selector: Data("/a/b.bin".utf8))
        )
        let headers = address.headers(
            startingWith: try #require(body.data(using: .isoLatin1)),
            isComplete: true
        )
        #expect(headers?["Content-Type"] == expected)
        let isDownload = expected == "application/octet-stream"
        #expect(headers?["Content-Disposition"] == (isDownload ? "attachment; filename=\"b.bin\"" : nil))
    }

    @Test func menuLinesBecomeAddressesAndStopAtThePeriod() throws {
        let text =
            "iWelcome\tfake\t(NULL)\t0\r\n0About\t/about?\texample.test\t70\r\n"
            + "+Mirror\t/copy\tmirror.test\t7070\r\n1Plus\t\texample.test\t70\t+\n"
            + "hSite\tURL:https://example.org/\texample.test\t70\n"
            + "hScript\tURL:javascript:x\texample.test\t70\n8Login\t\texample.test\t23\n"
            + "0No port\t/x\texample.test\tport\nplain words\n\n.\r\n0After\t/x\texample.test\t70\r\n"
        func item(_ type: String, _ selector: String, _ host: String, _ port: Int = 70) -> GopherMenu.Target?
        {
            GopherAddress(host: host, port: port, type: type.utf8.first!, selector: Data(selector.utf8))
                .map(GopherMenu.Target.item)
        }
        let lines = GopherMenu.lines(Data(text.utf8))
        #expect(
            lines.map { String(decoding: $0.name, as: UTF8.self) } == [
                "Welcome", "About", "Mirror", "Plus", "Site", "Script", "Login", "No port", "plain words", "",
            ]
        )
        #expect(
            lines.map(\.target) == [
                nil, item("0", "/about?", "example.test"), item("0", "/copy", "mirror.test", 7070),
                item("1", "", "example.test"), .page(URL(string: "https://example.org/")!), nil, nil, nil, nil,
                nil,
            ]
        )
    }

    @Test(arguments: [
        ("one\r\n..two\r\n.\r\n", "one\n.two\n"), ("..one\r\ntwo", "..one\r\ntwo"), ("one\n.\n", "one\n"),
        ("one\r\n.\r\ntwo\r\n", "one\r\n.\r\ntwo\r\n"), (".", ""), ("", ""),
    ])
    func onlyAFinalPeriodChangesAText(sent: String, shown: String) {
        #expect(GopherText.body(Data(sent.utf8)) == Data(shown.utf8))
    }
}
