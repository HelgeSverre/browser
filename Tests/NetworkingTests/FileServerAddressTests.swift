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

    @Test func listingsAreReadInTheFormsThatServersWrite() {
        typealias Entry = FileListing.Entry
        func entry(_ name: String, _ kind: Entry.Kind, _ size: Int64?, _ modified: String) -> Entry {
            Entry(name: Data(name.utf8), kind: kind, size: size, modified: modified)
        }
        let facts = """
            type=cdir;modify=20260131120000; .\r
            Type=dir;Modify=20260131120000; sub dir\r
            type=file;size=12;modify=20260131120000.123; a; b.txt\r

            """
        #expect(
            FileListing(facts: Data(facts.utf8)).entries == [
                entry("sub dir", .directory, nil, "2026-01-31 12:00"),
                entry("a; b.txt", .file, 12, "2026-01-31 12:00"),
            ]
        )
        let text = """
            total 8\r
            drwxr-xr-x    2 owner group 4096 Jan 31 12:00 ..\r
            drwxr-xr-x    2 owner group 4096 Jan 31 12:00 sub dir\r
            -rw-r--r--+   1 owner       12 Feb  1  2025  led by a space\r
            lrwxrwxrwx    1 owner group  3 Mar 10 09:30 link -> a/b\r
            01-31-26  12:00PM       <DIR>          other dir\r
            01-31-26  12:00PM                   34 file.txt\r

            """
        #expect(
            FileListing(text: Data(text.utf8)).entries == [
                entry("sub dir", .directory, nil, "Jan 31 12:00"),
                entry(" led by a space", .file, 12, "Feb 1 2025"),
                entry("link", .link, nil, "Mar 10 09:30"),
                entry("other dir", .directory, nil, "01-31-26 12:00PM"),
                entry("file.txt", .file, 34, "01-31-26 12:00PM"),
            ]
        )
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
        let restored = try JSONDecoder().decode(Credentials.self, from: JSONEncoder().encode(credentials))
        #expect(restored == credentials)
        #expect(try JSONDecoder().decode(Credentials.self, from: Data("{}".utf8)) == Credentials())
    }
}
