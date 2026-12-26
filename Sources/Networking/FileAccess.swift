/// What can be done with an item, or in a folder.
package struct FileActions: OptionSet, Codable, Hashable, Sendable {
    package let rawValue: UInt8

    package init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Read a file, or enter a folder.
    package static let open = Self(rawValue: 1 << 0)
    /// Write a file in place of this one.
    package static let replace = Self(rawValue: 1 << 1)
    /// Give it another name or folder.
    package static let rename = Self(rawValue: 1 << 2)
    package static let delete = Self(rawValue: 1 << 3)
    /// See what a folder contains.
    package static let list = Self(rawValue: 1 << 4)
    /// Create a file in a folder, or move one there.
    package static let addFiles = Self(rawValue: 1 << 5)
    package static let addFolders = Self(rawValue: 1 << 6)
    /// Delete what a folder contains.
    package static let removeItems = Self(rawValue: 1 << 7)
}

/// What an account may do with an item. An action in neither set is unknown, and only trying it tells.
package struct FileAccess: Codable, Hashable, Sendable {
    package enum Verdict: Sendable { case allowed, refused, unknown }

    package var allowed: FileActions
    package var refused: FileActions

    package init(allowed: FileActions = [], refused: FileActions = []) {
        self.allowed = allowed
        self.refused = refused
    }

    package static let unknown = Self()

    package func verdict(on action: FileActions) -> Verdict {
        if !refused.isDisjoint(with: action) { return .refused }
        return allowed.isSuperset(of: action) ? .allowed : .unknown
    }
}

extension FileAccess {
    /// The `perm` fact of RFC 3659 §7.5.5. A right that applies to the item and is not listed is missing.
    init(permissions: some StringProtocol, of kind: FileListing.Entry.Kind) {
        let letters = Set(permissions.lowercased())
        let actions: [Character: FileActions] =
            switch kind {
            case .directory:
                [
                    "e": .open, "l": .list, "c": .addFiles, "m": .addFolders, "p": .removeItems,
                    "f": .rename, "d": .delete,
                ]
            default: ["r": .open, "w": .replace, "f": .rename, "d": .delete]
            }
        self.init()
        for (letter, action) in actions {
            if letters.contains(letter) {
                allowed.insert(action)
            } else if kind == .file || kind == .directory || action == .rename || action == .delete {
                // Whether a link can be read or written depends on what it leads to.
                refused.insert(action)
            }
        }
    }
}
