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
