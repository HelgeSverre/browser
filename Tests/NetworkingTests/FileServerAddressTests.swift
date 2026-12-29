import Foundation
import Testing

@testable import Networking

struct FileServerAddressTests {
    @Test(arguments: [
        // The path of an FTP address starts in the login directory, unless it has a slash of its own.
        ("ftp://example.test", "ftp://example.test", "", "/"),
        ("FTP://Example.test:21/a/b", "ftp://example.test", "a/b", "/a/b"),
        ("ftpes://example.test/%2Fetc/", "ftpes://example.test", "/etc/", "/%2Fetc/"),
        ("ftps://name:pass@example.test:21/a;type=i", "ftps://example.test:21", "a", "/a"),
        ("sftp://name@[::1]:2222/a%20b?c#part", "sftp://[::1]:2222", "/a b?c", "/a%20b%3Fc"),
        ("sftp://example.test", "sftp://example.test", "", ""),
    ])
    func anAddressNamesAServerAndThePathAsItsBytes(
        text: String,
        server: String,
        path: String,
        spelled: String
    ) throws {
        let address = try #require(URL(string: text).flatMap(FileServerAddress.init))
        #expect(address.server == server)
        #expect(address.path == Data(path.utf8))
        #expect(address.url?.absoluteString == server + spelled)
    }

    @Test(arguments: [
        "ftp://example.test/a%0D%0AQUIT", "ftp://na%0Ame@example.test/", "sftp://example.test/a%00",
        "ftp:///a", "https://example.test/",
    ])
    func anAddressThatCouldEndACommandEarlyIsRejected(text: String) {
        #expect(URL(string: text).flatMap(FileServerAddress.init) == nil)
    }

    @Test(arguments: [
        ("ftp://example.test/", nil), ("ftp://example.test/a/", "ftp://example.test/"),
        ("ftp://example.test/a/b/", "ftp://example.test/a/"),
        ("ftp://example.test/%2Fa/", "ftp://example.test/%2F"), ("ftp://example.test/%2F", nil),
        ("sftp://example.test/a/", "sftp://example.test/"), ("sftp://example.test/", nil),
    ])
    func aDirectoryKnowsTheOneAboveIt(text: String, parent: String?) throws {
        let address = try #require(URL(string: text).flatMap(FileServerAddress.init))
        #expect(address.parent?.absoluteString == parent)
    }

    @Test func aSavedLoginReplacesTheOneOfTheSameUser() throws {
        var credentials = Credentials()
        for (user, password) in [("one", "old"), ("two", "b"), ("one", "a")] {
            credentials.save(ServerLogin(user: user, password: password), for: "sftp://example.test")
        }
        #expect(credentials.logins.count == 2)
        #expect(credentials.login(for: "sftp://example.test") == ServerLogin(user: "one", password: "a"))
        #expect(credentials.login(for: "sftp://example.test", user: "two")?.password == "b")
        #expect(credentials.login(for: "ftp://example.test") == nil)
        let url = try #require(URL(string: "ftps://example.test/"))
        let server = "ftps://example.test"
        credentials.trust(
            FileServerTrustRequired(url: url, server: server, expected: nil, presented: "first")
        )
        credentials.trust(
            FileServerTrustRequired(url: url, server: server, expected: nil, presented: "stale")
        )
        #expect(credentials.trustedServers == [server: "first"])
        let restored = try JSONDecoder().decode(Credentials.self, from: JSONEncoder().encode(credentials))
        #expect(restored == credentials)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Credentials.self, from: Data("{}".utf8))
        }
    }
}
