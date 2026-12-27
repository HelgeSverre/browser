import Foundation
import Networking
import Testing

@testable import Browser

struct FileBrowserModelTests {
    private static func makeEntry(
        _ name: String,
        kind: FileListing.Entry.Kind = .file,
        size: Int64? = nil,
        modified: FileTime? = nil,
        mode: UInt16? = nil,
        owner: String? = nil,
        access: FileAccess = .unknown
    ) -> FileListing.Entry {
        FileListing.Entry(
            name: Data(name.utf8),
            kind: kind,
            size: size,
            modified: modified,
            mode: mode,
            owner: owner,
            access: access
        )
    }

    @Test func foldersAlwaysSortFirstAndNamesUseFinderNaturalOrder() {
        let place = FilePlace.local(volume: "Mac", isReadOnly: false, hasTrash: true)
        let url = URL(fileURLWithPath: "/tmp/demo/", isDirectory: true)
        let entries = [
            Self.makeEntry("file10.txt", size: 100),
            Self.makeEntry("file2.txt", size: 20),
            Self.makeEntry("Alpha.txt", size: 500),
            Self.makeEntry("zeta", kind: .directory),
            Self.makeEntry("beta", kind: .directory),
            Self.makeEntry(".hidden", size: 5),
        ]
        var model = FileBrowserModel(state: .loaded(url: url, listing: FileListing(entries, place: place)))

        // Hidden files excluded by default; folders first; natural numeric sort.
        #expect(
            (0..<model.visibleCount).map { model.record(at: $0).displayName }
                == ["beta", "zeta", "Alpha.txt", "file2.txt", "file10.txt"]
        )

        // Reverse name sort keeps folders first!
        model.toggleSort(column: .name)
        #expect(
            (0..<model.visibleCount).map { model.record(at: $0).displayName }
                == ["zeta", "beta", "file10.txt", "file2.txt", "Alpha.txt"]
        )

        // Size sort keeps folders first!
        model.setSort(column: .size, ascending: false)
        #expect(
            (0..<model.visibleCount).map { model.record(at: $0).displayName }
                == ["zeta", "beta", "Alpha.txt", "file10.txt", "file2.txt"]
        )

        // Hidden files toggle reveals dotfiles.
        model.setShowsHiddenFiles(true)
        #expect(model.visibleCount == 6)

        // Filtering narrows visible entries case-insensitively.
        model.setFilter("FILE")
        #expect(
            (0..<model.visibleCount).map { model.record(at: $0).displayName }
                == ["file10.txt", "file2.txt"]
        )
    }

    @Test func columnsAdaptPurelyFromFilePlaceAndListingFacts() throws {
        let localPlace = FilePlace.local(volume: "Mac", isReadOnly: false, hasTrash: true)
        let localModel = FileBrowserModel(
            state: .loaded(
                url: URL(fileURLWithPath: "/tmp/", isDirectory: true),
                listing: FileListing([Self.makeEntry("a.txt")], place: localPlace)
            )
        )
        #expect(localModel.columns == [.name, .size, .kind, .changed])

        let remoteURL = try #require(URL(string: "ftpes://files.example.test/clients/"))
        let remoteAddr = try #require(FileServerAddress(remoteURL))

        // Remote place that offers access reporting AND listing has access verdicts -> Your access.
        let accessPlace = FilePlace.server(
            remoteAddr,
            account: "studio",
            offers: [.list, .open, .download, .reportAccess, .rename, .delete],
            isEncrypted: true
        )
        let accessEntry = Self.makeEntry(
            "brief.pdf",
            size: 1024,
            access: FileAccess(allowed: .open, refused: [.replace, .rename, .delete])
        )
        let accessModel = FileBrowserModel(
            state: .loaded(
                url: remoteURL,
                listing: FileListing(
                    [accessEntry],
                    access: FileAccess(allowed: [.open, .list]),
                    place: accessPlace
                )
            )
        )
        #expect(accessModel.columns == [.name, .size, .changed, .access])
        #expect(FileBrowserModel.accessSummaryText(for: accessEntry) == "Read only")

        // Remote place that does not report access -> Permissions and owner.
        let permsPlace = FilePlace.server(
            remoteAddr,
            account: "deploy",
            offers: [.list, .open, .download, .rename, .delete],
            isEncrypted: true
        )
        let permsEntry = Self.makeEntry("index.html", size: 512, mode: 0o644, owner: "deploy")
        let permsModel = FileBrowserModel(
            state: .loaded(url: remoteURL, listing: FileListing([permsEntry], place: permsPlace))
        )
        #expect(permsModel.columns == [.name, .size, .changed, .permissions])
        #expect(FileBrowserModel.permissionsAndOwnerText(for: permsEntry) == "rw-r--r--  deploy")
    }

    @Test func verdictsFollowFourRuleFirstMatchWinsTable() throws {
        let url = try #require(URL(string: "ftpes://files.example.test/clients/"))
        let addr = try #require(FileServerAddress(url))
        let place = FilePlace.server(
            addr,
            account: "studio",
            offers: [.list, .open, .download, .upload, .rename, .move, .delete, .reportAccess],
            isEncrypted: true
        )
        let entry = Self.makeEntry(
            "cover.png",
            size: 2048,
            access: FileAccess(allowed: [.open, .replace, .rename], refused: [.delete], refusedBy: .account)
        )
        var model = FileBrowserModel(
            state: .loaded(
                url: url,
                listing: FileListing(
                    [entry],
                    access: FileAccess(allowed: [.open, .list, .addFiles], refused: [.addFolders]),
                    place: place
                )
            )
        )

        // Rule 1: Not offered by place -> notPossible (e.g. trash & quickLook on server).
        #expect(model.verdict(for: .trash, on: entry) == .notPossible)
        #expect(model.verdict(for: .quickLook, on: entry) == .notPossible)

        // Rule 3: Reported by place -> allowed or refused.
        #expect(model.verdict(for: .open, on: entry) == .allowed)
        #expect(model.verdict(for: .rename, on: entry) == .allowed)
        #expect(model.verdict(for: .delete, on: entry) == .refused("Not allowed"))

        // Rule 2: Session refusal during this login overrides reported access (RFC 3659 perm is a guide only).
        model.refusals.recordRefusal(
            action: .rename,
            in: url,
            entryName: entry.name,
            message: "550 Rename refused"
        )
        #expect(model.verdict(for: .rename, on: entry) == .refused("550 Rename refused"))

        // Rule 4: Unknown when neither allowed nor refused.
        let unknownEntry = Self.makeEntry("mystery.bin", size: 10)
        #expect(model.verdict(for: .rename, on: unknownEntry) == .unknown)
        #expect(model.verdict(for: .rename, on: unknownEntry).isShownInBottomBar)
        #expect(!model.verdict(for: .delete, on: entry).isShownInBottomBar)
        #expect(model.verdict(for: .delete, on: entry).isShownInMenu)
        #expect(!model.verdict(for: .trash, on: entry).isShownInMenu)
    }

    @Test func statusChipsAppearOnlyWhenApplicable() throws {
        // Local writable volume: no chips (never "Not encrypted").
        let localRW = FilePlace.local(volume: "Mac", isReadOnly: false, hasTrash: true)
        let localRWModel = FileBrowserModel(
            state: .loaded(
                url: URL(fileURLWithPath: "/tmp/", isDirectory: true),
                listing: FileListing(
                    [],
                    access: FileAccess(allowed: [.open, .list, .addFiles, .addFolders]),
                    place: localRW
                )
            )
        )
        #expect(localRWModel.statusChips().isEmpty)

        // Local read-only volume: Read only only.
        let localRO = FilePlace.local(volume: "DiskImage", isReadOnly: true, hasTrash: false)
        let localROModel = FileBrowserModel(
            state: .loaded(
                url: URL(fileURLWithPath: "/Volumes/DiskImage/", isDirectory: true),
                listing: FileListing([], place: localRO)
            )
        )
        #expect(localROModel.statusChips() == [.readOnly])

        // Unencrypted read-only remote folder: Read only + Not encrypted.
        let plainURL = try #require(URL(string: "ftp://pub.example.test/pub/"))
        let plainAddr = try #require(FileServerAddress(plainURL))
        let plainPlace = FilePlace.server(
            plainAddr,
            account: "anonymous",
            offers: [.list, .open, .download, .reportAccess],
            isEncrypted: false
        )
        let roAccess = FileAccess(allowed: [.open, .list], refused: [.addFiles, .addFolders, .removeItems])
        let plainModel = FileBrowserModel(
            state: .loaded(url: plainURL, listing: FileListing([], access: roAccess, place: plainPlace))
        )
        #expect(plainModel.statusChips() == [.readOnly, .notEncrypted])

        // Add-only dropbox folder: Add only.
        let tlsURL = try #require(URL(string: "ftpes://drop.example.test/incoming/"))
        let tlsAddr = try #require(FileServerAddress(tlsURL))
        let tlsPlace = FilePlace.server(
            tlsAddr,
            account: "guest",
            offers: [.list, .open, .upload, .reportAccess],
            isEncrypted: true
        )
        let addOnlyAccess = FileAccess(allowed: [.open, .addFiles], refused: [.list])
        let dropModel = FileBrowserModel(
            state: .loaded(url: tlsURL, listing: FileListing([], access: addOnlyAccess, place: tlsPlace))
        )
        #expect(dropModel.statusChips() == [.addOnly])
    }

    @Test func fiftyThousandEntriesOpenSortAndFilterWithoutStall() {
        let count = 50_000
        let place = FilePlace.local(volume: "Mac", isReadOnly: false, hasTrash: true)
        let url = URL(fileURLWithPath: "/tmp/large-folder/", isDirectory: true)
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        var entries: [FileListing.Entry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            let isDir = i % 250 == 0
            entries.append(
                FileListing.Entry(
                    name: Data((isDir ? "folder-\(count - i)" : "item-\(count - i).dat").utf8),
                    kind: isDir ? .directory : .file,
                    size: isDir ? nil : Int64((i * 137) % 10_000_000),
                    modified: .instant(baseDate.addingTimeInterval(Double(i)))
                )
            )
        }
        let listing = FileListing(entries, place: place)

        let clock = ContinuousClock()
        let loadDuration = clock.measure {
            var model = FileBrowserModel(state: .loaded(url: url, listing: listing))
            #expect(model.visibleCount == count)
            #expect(model.record(at: 0).isFolder)
            #expect(model.record(at: 0).displayName == "folder-250")

            model.setFilter("item-4999")
            #expect(model.visibleCount == 11)  // item-4999 + item-49990..49999

            model.setFilter("")
            model.setSort(column: .size, ascending: false)
            #expect(model.visibleCount == count)
            #expect(model.record(at: 0).isFolder)
        }
        // Generous upper bound for debug builds on shared CI hardware while ensuring no O(n^2) stall.
        #expect(loadDuration < .seconds(5))
    }

    @Test func fileViewSourcesContainZeroProtocolChecks() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let filesDir = root.appending(path: "Sources/Browser/Files")
        let urls = try FileManager.default.contentsOfDirectory(
            at: filesDir,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }
        #expect(!urls.isEmpty)

        let forbiddenTokens = [
            "FileServerAddress",
            ".ftp",
            ".ftps",
            ".ftpes",
            ".sftp",
            "\"ftp\"",
            "\"ftps\"",
            "\"ftpes\"",
            "\"sftp\"",
        ]
        for fileURL in urls {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            for token in forbiddenTokens {
                #expect(
                    !source.contains(token),
                    "\(fileURL.lastPathComponent) must stay protocol-agnostic (found '\(token)')"
                )
            }
        }
    }
}
