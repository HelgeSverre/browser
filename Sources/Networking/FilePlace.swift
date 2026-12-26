import Foundation

/// What a place can do at all, before asking about rights in a specific folder.
package enum FileAction: String, CaseIterable, Codable, Hashable, Sendable {
    // Look
    case list
    case open
    case searchSubfolders
    case reportAccess
    case freeSpace
    case liveUpdates
    // Transfer
    case download
    case upload
    case resume
    case preserveDate
    // Change
    case newFolder
    case rename
    case move
    case duplicate
    case trash
    case delete
    case changePermissions
    // With other apps
    case revealInFinder
    case openInTerminal
    case openWith
    case quickLook
}

/// Where a folder lives, and what that place offers.
package struct FilePlace: Codable, Equatable, Sendable {
    package enum Location: Equatable, Sendable {
        /// A volume on this Mac.
        case local(volume: String, isReadOnly: Bool, hasTrash: Bool)
        /// A remote server and account. Passwords are never stored or serialized here.
        case server(FileServerAddress, account: String)
    }

    package let location: Location
    package let offers: Set<FileAction>
    package let isEncrypted: Bool

    package init(location: Location, offers: Set<FileAction>, isEncrypted: Bool) {
        self.location = location
        self.offers = offers
        self.isEncrypted = isEncrypted
    }

    /// What a local volume offers. Deleting for good is offered only when the volume has no Trash.
    package static func local(volume: String, isReadOnly: Bool, hasTrash: Bool) -> Self {
        var offers: Set<FileAction> = [
            .list, .open, .searchSubfolders, .reportAccess, .freeSpace, .liveUpdates,
            .revealInFinder, .openInTerminal, .openWith, .quickLook,
        ]
        if !isReadOnly {
            offers.formUnion([
                .upload, .preserveDate, .newFolder, .rename, .move, .duplicate, .changePermissions,
                hasTrash ? .trash : .delete,
            ])
        }
        return Self(
            location: .local(volume: volume, isReadOnly: isReadOnly, hasTrash: hasTrash),
            offers: offers,
            isEncrypted: false
        )
    }

    /// A remote server place. Any login embedded in `address` is stripped so credentials are never
    /// carried in serialized listings.
    package static func server(
        _ address: FileServerAddress,
        account: String,
        offers: Set<FileAction>,
        isEncrypted: Bool
    ) -> Self {
        let publicAddress = address.url.flatMap(FileServerAddress.init) ?? address
        return Self(
            location: .server(publicAddress, account: account),
            offers: offers,
            isEncrypted: isEncrypted
        )
    }

    // MARK: Protocol-agnostic presentation metadata

    package var isLocal: Bool {
        if case .local = location { true } else { false }
    }

    /// True when this place is a remote server whose connection is not encrypted.
    package var isUnencryptedRemote: Bool {
        if case .server = location { !isEncrypted } else { false }
    }

    /// The first breadcrumb label for this place.
    package var rootLabel: String {
        switch location {
        case .local: "Mac"
        case .server(let address, _): address.host
        }
    }

    package var serverHost: String? {
        if case .server(let address, _) = location { address.host } else { nil }
    }

    package var serverAccount: String? {
        if case .server(_, let account) = location { account } else { nil }
    }

    /// How the account is named in "What <subject> can do here".
    package var serverAccountSubject: String? {
        guard case .server(_, let account) = location else { return nil }
        return account.lowercased() == "anonymous" ? "guests" : account
    }

    /// How the account is named in the footer summary.
    package var serverAccountDisplay: String? {
        guard case .server(_, let account) = location else { return nil }
        return account.lowercased() == "anonymous" ? "Anonymous" : account
    }

    /// Human-readable transport label for the footer, or nil when local or omitted.
    package var transportDescription: String? {
        guard case .server(let address, _) = location else { return nil }
        return switch address.service {
        case .sftp: "SFTP"
        case .ftps, .ftpes: "FTP with TLS"
        case .ftp: nil
        }
    }

    /// Explanation shown under the capability list in the Details panel.
    package var accessExplanation: String {
        if offers.contains(.reportAccess) {
            return "As reported by the server. It may still refuse."
        }
        if case .server(let address, _) = location, address.service == .sftp {
            return "SFTP does not say what an account may do. The server decides when you try."
        }
        return "This server does not say what an account may do. The server decides when you try."
    }

    /// Label for copying a location ("Copy path" on this Mac, "Copy address" on a server).
    package var copyLocationLabel: String {
        isLocal ? "Copy path" : "Copy address"
    }

    /// The string copied for `url` when the user invokes Copy path / Copy address.
    package func copyLocationValue(for url: URL) -> String {
        isLocal ? url.path(percentEncoded: false) : url.absoluteString
    }

    /// Resolves the URL of `entry` inside `directoryURL`.
    package func entryURL(for entry: FileListing.Entry, in directoryURL: URL) -> URL? {
        switch location {
        case .local:
            LocalFileListing.entryURL(for: entry, in: directoryURL)
        case .server:
            FileServerAddress(directoryURL)?.url(of: entry)
        }
    }

    /// Resolves the parent directory URL of `directoryURL`, or nil at the root.
    package func parentURL(of directoryURL: URL) -> URL? {
        switch location {
        case .local:
            let canonical = LocalFileListing.canonicalDirectoryURL(for: directoryURL)
            let displayPath = canonical.path(percentEncoded: false)
            guard displayPath != "/" else { return nil }
            return LocalFileListing.canonicalDirectoryURL(for: canonical.deletingLastPathComponent())
        case .server:
            return FileServerAddress(directoryURL)?.parent
        }
    }

    /// Resolves a user-typed absolute directory path against this place without exposing protocol URLs.
    package func directoryURL(atPath rawPath: String) -> URL? {
        switch location {
        case .local:
            let expanded = (rawPath as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        case .server(let address, _):
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            var pathData = Data(trimmed.utf8)
            if address.service != .sftp, pathData.first == UInt8(ascii: "/") {
                // Keep leading slash as an absolute path on FTP when explicitly typed with `/`.
            }
            if !pathData.isEmpty, pathData.last != UInt8(ascii: "/") {
                pathData.append(UInt8(ascii: "/"))
            }
            return address.url(of: pathData)
        }
    }

    /// Breadcrumb segments from root to `directoryURL`, each paired with its navigable directory URL.
    package func breadcrumbs(for directoryURL: URL) -> [(label: String, url: URL)] {
        switch location {
        case .local:
            let canonical = LocalFileListing.canonicalDirectoryURL(for: directoryURL)
            let rootURL = URL(fileURLWithPath: "/", isDirectory: true)
            var crumbs: [(String, URL)] = [(rootLabel, rootURL)]
            let components = canonical.pathComponents.filter { $0 != "/" }
            var current = rootURL
            for component in components {
                current = current.appendingPathComponent(component, isDirectory: true)
                crumbs.append((component, current))
            }
            return crumbs
        case .server(let serverAddress, _):
            let currentAddress = FileServerAddress(directoryURL) ?? serverAddress
            let rootURL = currentAddress.url(of: Data()) ?? directoryURL
            var crumbs: [(String, URL)] = [(rootLabel, rootURL)]
            let rawPath = currentAddress.path
            let slash = UInt8(ascii: "/")
            let isAbsolute = rawPath.first == slash
            let parts = rawPath.split(separator: slash, omittingEmptySubsequences: true)
            var prefix = isAbsolute ? Data([slash]) : Data()
            for part in parts {
                prefix.append(contentsOf: part)
                prefix.append(slash)
                let label = String(decoding: part, as: UTF8.self)
                if let url = currentAddress.url(of: prefix) {
                    crumbs.append((label, url))
                }
            }
            return crumbs
        }
    }
}

extension FilePlace.Location: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, volume, isReadOnly, hasTrash, url, account
    }

    private enum Kind: String, Codable {
        case local, server
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .local(let volume, let isReadOnly, let hasTrash):
            try container.encode(Kind.local, forKey: .kind)
            try container.encode(volume, forKey: .volume)
            try container.encode(isReadOnly, forKey: .isReadOnly)
            try container.encode(hasTrash, forKey: .hasTrash)
        case .server(let address, let account):
            try container.encode(Kind.server, forKey: .kind)
            guard let url = address.url else {
                throw EncodingError.invalidValue(
                    address,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription: "FileServerAddress has no credential-free URL"
                    )
                )
            }
            try container.encode(url.absoluteString, forKey: .url)
            try container.encode(account, forKey: .account)
        }
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .local:
            self = .local(
                volume: try container.decode(String.self, forKey: .volume),
                isReadOnly: try container.decode(Bool.self, forKey: .isReadOnly),
                hasTrash: try container.decode(Bool.self, forKey: .hasTrash)
            )
        case .server:
            let raw = try container.decode(String.self, forKey: .url)
            guard let url = URL(string: raw), let address = FileServerAddress(url) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .url,
                    in: container,
                    debugDescription: "Invalid FileServerAddress URL"
                )
            }
            self = .server(address, account: try container.decode(String.self, forKey: .account))
        }
    }
}
