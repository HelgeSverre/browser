import Foundation
import Testing

@testable import Networking

struct FileListingTests {
    private typealias Entry = FileListing.Entry

    private static func entry(
        _ name: String,
        _ kind: Entry.Kind,
        _ describe: (inout Entry) -> Void = { _ in }
    )
        -> Entry
    {
        var entry = Entry(name: Data(name.utf8), kind: kind)
        describe(&entry)
        return entry
    }

    @Test func factsDescribeTheDirectoryAndItsEntries() {
        // 2026-01-31 12:00:05 UTC.
        let time = FileTime.instant(Date(timeIntervalSince1970: 1_769_860_805))
        let facts = """
            type=cdir;modify=20260131120005;perm=el; .\r
            type=pdir;perm=el; ..\r
            Type=dir;Modify=20260131120005;UNIX.mode=2755;UNIX.owner=501;UNIX.group=20; sub dir\r
            type=file;size=12;modify=20260131120005.123;create=20260131120005;unique=8u1; a; b.txt\r
            type=OS.unix=slink:to/it; link\r
            type=OS.unix=socket; socket\r
            modify=soon; plain\r

            """
        let listing = FileListing(facts: Data(facts.utf8))
        #expect(
            listing.entries == [
                Self.entry("sub dir", .directory) {
                    $0.modified = time
                    $0.mode = 0o2755
                    $0.owner = "501"
                    $0.group = "20"
                },
                Self.entry("a; b.txt", .file) {
                    $0.size = 12
                    $0.modified = time
                    $0.created = time
                    $0.identity = Data("8u1".utf8)
                },
                Self.entry("link", .link) { $0.target = Data("to/it".utf8) },
                Self.entry("socket", .other), Self.entry("plain", .file),
            ]
        )
        #expect(time.text == "2026-01-31 12:00")
        #expect(listing.access.verdict(on: [.open, .list]) == .allowed)
        #expect(listing.access.verdict(on: .addFiles) == .refused)
        #expect(FileListing(body: listing.body) == listing)
    }

    @Test func linesForPeopleAreReadInTheFormsThatServersWrite() {
        let text = """
            total 8\r
            drwxr-xr-x    2 owner group 4096 Jan 31 12:00 ..\r
            drwxr-sr-t    2 owner group 4096 Jan 31 12:00 sub dir\r
            -rwSr--r--+   1 owner       12 Feb  1  2025  led by a space\r
            lrwxrwxrwx    1 owner domain users  3 Mar 10 09:30 link -> a/b\r
            crw-------    1 owner group 1,   3 Mar 10 09:30 device\r
            01-31-26  12:00PM       <DIR>          other dir\r
            01-31-26  12:00PM                   34 file.txt\r

            """
        #expect(
            FileListing(text: Data(text.utf8)).entries == [
                Self.entry("sub dir", .directory) {
                    ($0.modified, $0.mode, $0.owner, $0.group) = (
                        .text("Jan 31 12:00"), 0o3755, "owner", "group"
                    )
                },
                Self.entry(" led by a space", .file) {
                    ($0.modified, $0.mode, $0.owner) = (.text("Feb 1 2025"), 0o4644, "owner")
                    $0.size = 12
                },
                Self.entry("link", .link) {
                    ($0.modified, $0.mode) = (.text("Mar 10 09:30"), 0o777)
                    ($0.owner, $0.group) = ("owner", "domain users")
                    $0.target = Data("a/b".utf8)
                },
                Self.entry("device", .other) {
                    ($0.modified, $0.mode, $0.owner, $0.group) = (
                        .text("Mar 10 09:30"), 0o600, "owner", "group"
                    )
                },
                Self.entry("other dir", .directory) { $0.modified = .text("01-31-26 12:00PM") },
                Self.entry("file.txt", .file) {
                    $0.modified = .text("01-31-26 12:00PM")
                    $0.size = 34
                },
            ]
        )
    }

    /// The meaning of each letter is that of RFC 3659 §7.5.5.
    @Test(
        arguments: [
            ("file", "Rf", [.open, .rename], [.replace, .delete]),
            ("file", "adw", [.replace, .delete], [.open, .rename]),
            ("file", "", [], [.open, .replace, .rename, .delete]),
            ("dir", "elf", [.open, .list, .rename], [.addFiles, .addFolders, .removeItems, .delete]),
            ("dir", "cmpd", [.addFiles, .addFolders, .removeItems, .delete], [.open, .list, .rename]),
            // Whether a link can be read depends on what it leads to.
            ("OS.unix=symlink", "d", [.delete], [.rename]),
        ] as [(String, String, FileActions, FileActions)]
    )
    func aServerThatReportsRightsAllowsOrRefusesEachAction(
        type: String,
        rights: String,
        allowed: FileActions,
        refused: FileActions
    ) throws {
        let line = Data("type=\(type);perm=\(rights); name".utf8)
        let access = try #require(FileListing(facts: line).entries.first).access
        #expect(access == FileAccess(allowed: allowed, refused: refused))
    }

    @Test func anActionThatTheServerSaysNothingAboutIsUnknown() throws {
        // Unix mode bits do not say which actions the current account can perform.
        for facts in ["type=file;", "type=dir;perm=drwx------;", "type=file;perm=-rw-r-----;"] {
            let entry = try #require(FileListing(facts: Data("\(facts) name".utf8)).entries.first)
            #expect(entry.access == .unknown)
        }
        let link = FileAccess(permissions: "", of: .link)
        #expect(link.verdict(on: .open) == .unknown && link.verdict(on: [.open, .delete]) == .refused)
    }
}
