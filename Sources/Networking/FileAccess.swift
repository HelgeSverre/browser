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

    /// Who refused an action.
    package enum Refusal: Codable, Hashable, Sendable {
        /// The account's file permissions refused it.
        case account
        /// The volume is read-only or the item is locked.
        case disk
        /// macOS privacy settings refused it.
        case macOS
        /// A server refused it, with the server's message.
        case server(String)
    }

    package var allowed: FileActions
    package var refused: FileActions
    /// Maps individual `FileActions` bit values (as decimal strings for object JSON) to who refused them.
    private var refusalReasons: [String: Refusal]

    package init(allowed: FileActions = [], refused: FileActions = [], refusedBy reason: Refusal? = nil) {
        self.allowed = allowed
        self.refused = refused
        self.refusalReasons = [:]
        if let reason {
            recordRefusal(reason, for: refused)
        }
    }

    package static let unknown = Self()

    package func verdict(on action: FileActions) -> Verdict {
        if !refused.isDisjoint(with: action) { return .refused }
        return allowed.isSuperset(of: action) ? .allowed : .unknown
    }

    /// Marks `action` as allowed and clears any recorded refusal for it.
    package mutating func allow(_ action: FileActions) {
        allowed.insert(action)
        refused.subtract(action)
        for bit in Self.bits(in: action) {
            refusalReasons.removeValue(forKey: String(bit))
        }
    }

    /// Marks `action` as refused by `reason` and removes it from `allowed`.
    package mutating func refuse(_ action: FileActions, by reason: Refusal) {
        refused.insert(action)
        allowed.subtract(action)
        recordRefusal(reason, for: action)
    }

    /// Who refused `action`, if recorded.
    package func refusal(for action: FileActions) -> Refusal? {
        guard !refused.isDisjoint(with: action) else { return nil }
        for bit in Self.bits(in: action) {
            if let reason = refusalReasons[String(bit)] { return reason }
        }
        return nil
    }

    private mutating func recordRefusal(_ reason: Refusal, for action: FileActions) {
        for bit in Self.bits(in: action) {
            refusalReasons[String(bit)] = reason
        }
    }

    private static func bits(in action: FileActions) -> [UInt8] {
        (0..<8).compactMap { shift in
            let mask = UInt8(1) << shift
            return action.rawValue & mask != 0 ? mask : nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case allowed, refused, refusalReasons
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        allowed = try container.decode(FileActions.self, forKey: .allowed)
        refused = try container.decode(FileActions.self, forKey: .refused)
        refusalReasons = try container.decodeIfPresent([String: Refusal].self, forKey: .refusalReasons) ?? [:]
    }
}

extension FileAccess {
    /// The `perm` fact of RFC 3659 §7.5.5. A right that applies to the item and is not listed is missing.
    init(permissions: some StringProtocol, of kind: FileListing.Entry.Kind) {
        let letters = Set(permissions.lowercased())
        // Some servers put a Unix mode here. Its letters describe different users and groups.
        guard letters.isSubset(of: "acdeflmprw") else {
            self = .unknown
            return
        }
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
