import Foundation
import Testing

@testable import Browser

struct AddressInputTests {
    private static let template = "https://search.example/find?q=%s"

    @Test(arguments: [
        ("about:start", InternalPage.start),
        ("  about:settings\n", .settings(.appearance)),
        ("ABOUT:SETTINGS/TABS", .settings(.tabs)),
    ])
    func internalAddressesOpenTheirPage(text: String, page: InternalPage) {
        for template in [nil, Self.template] {
            #expect(AddressInput.resolve(text, searchTemplate: template) == .internal(page))
        }
    }

    @Test(arguments: [
        ("https://example.org/docs?q=1#part", "https://example.org/docs?q=1#part"),
        ("HTTP://Example.org", "HTTP://Example.org"),
        ("file:///tmp/page.html", "file:///tmp/page.html"),
        ("FILE:///tmp/page.html", "FILE:///tmp/page.html"),
        ("file://localhost/tmp/page.html", "file://localhost/tmp/page.html"),
        ("gopher://example.org:7070/1/docs", "gopher://example.org:7070/1/docs"),
        ("gemini://example.org/docs", "gemini://example.org/docs"),
        ("ftp://example.org/docs/", "ftp://example.org/docs/"),
        ("sftp://name@example.org:2222/docs", "sftp://name@example.org:2222/docs"),
        ("http://example.net:8080/a/b", "http://example.net:8080/a/b"),
        ("example.org", "https://example.org"),
        ("docs.example/guide?page=2", "https://docs.example/guide?page=2"),
        ("example.net:8443", "https://example.net:8443"),
        ("localhost", "https://localhost"),
        ("LocalHost:8080/app", "https://LocalHost:8080/app"),
        ("[::1]:8080", "https://[::1]:8080"),
        ("example.org/?next=https://example.net/", "https://example.org/?next=https://example.net/"),
    ])
    func webAddressesOpenWithOrWithoutASearchTemplate(text: String, expected: String) throws {
        let url = try #require(URL(string: expected))
        for template in [nil, Self.template] {
            #expect(AddressInput.resolve(text, searchTemplate: template) == .web(url))
        }
    }

    @Test(arguments: [
        "",
        " \t\n",
        "ftp:example.org",
        "file://",
        "file:tmp/page.html",
        "file://example.org/tmp/page.html",
        "mailto:someone@example.org",
        "javascript:void(0)",
        "data:text/html,hello",
        "about:blank",
        "about:settings/unknown",
        "http:example.org",
        "https://",
        "gopher:example.org",
    ])
    func otherSchemesAndEmptyTextAreInvalid(text: String) {
        for template in [nil, Self.template] {
            #expect(AddressInput.resolve(text, searchTemplate: template) == .invalid)
        }
    }

    @Test(arguments: [
        ("grid layout", "https://search.example/find?q=grid%20layout"),
        ("notes", "https://search.example/find?q=notes"),
        ("what is example.org", "https://search.example/find?q=what%20is%20example.org"),
        ("someone@example.org", "https://search.example/find?q=someone%40example.org"),
        ("c++ & more?", "https://search.example/find?q=c%2B%2B%20%26%20more%3F"),
        ("ångström", "https://search.example/find?q=%C3%A5ngstr%C3%B6m"),
    ])
    func textThatIsNotAnAddressIsSearchedWhenATemplateIsSet(text: String, expected: String) throws {
        let url = try #require(URL(string: expected))
        #expect(AddressInput.resolve(text, searchTemplate: Self.template) == .search(url))
    }

    @Test(arguments: [nil, "", "https://search.example/find", "search %s", "about:search?q=%s"])
    func unusableTemplatesFallBackToTodaysBehaviour(template: String?) {
        #expect(
            AddressInput.resolve("notes", searchTemplate: template) == .web(URL(string: "https://notes")!)
        )
        #expect(AddressInput.resolve("grid layout", searchTemplate: template) == .invalid)
    }

    @Test func everyTemplateMarkerIsReplaced() {
        let destination = AddressInput.resolve("a b", searchTemplate: "https://search.example/%s?again=%s")
        #expect(destination == .search(URL(string: "https://search.example/a%20b?again=a%20b")!))
    }

    /// Without a template, every input the address field accepted before internal pages still opens the
    /// same URL. The reference is the field's earlier rule, written out independently here.
    @Test(arguments: [
        "example.org",
        "  https://example.org/a?b=c#d  ",
        "HTTPS://EXAMPLE.ORG/Path",
        "http://example.net:8080/",
        "docs.example/guide",
        "localhost:3000",
        "notes",
        "example.org:8443/x",
    ])
    func keepsEveryAddressTheFieldAcceptedBefore(text: String) throws {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let earlier = try #require(URL(string: input.contains("://") ? input : "https://" + input))
        try #require(
            ["http", "https"].contains(earlier.scheme?.lowercased()) && earlier.host()?.isEmpty == false
        )
        #expect(AddressInput.resolve(text, searchTemplate: nil) == .web(earlier))
    }
}
