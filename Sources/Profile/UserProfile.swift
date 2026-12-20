// The user's bookmarks, favorites and settings, and the files that hold them.
import Foundation

/// Where a profile keeps its files.
public enum ProfileLocation: Sendable, Equatable {
    /// Nothing is read or written.
    case memory
    /// One JSON file per store in this directory, which is created when missing.
    case directory(URL)
}

/// The user's bookmarks, favorites and settings, plus any other store the browser asks for by name.
///
/// A profile on disk takes `profile.lock` in its directory. When the lock is unavailable, every store
/// loads read-only and reports ``StoreFailure/locked``.
@MainActor public final class UserProfile {
    public let location: ProfileLocation
    public let bookmarks: Store<BookmarkTree>
    public let favorites: Store<Favorites>
    public let settings: Store<Settings>
    public var history: Store<BrowsingHistory> { store("history", default: BrowsingHistory()) }
    let files: ProfileFiles?
    private let scheduler: any WriteScheduler
    private var stores: [String: any FlushableStore]

    public init(
        location: ProfileLocation = .memory,
        scheduler: any WriteScheduler = .delayed(milliseconds: 300)
    ) {
        let files: ProfileFiles? =
            switch location {
            case .memory: nil
            // Retention and clearing apply to every copy of the browsing history.
            case .directory(let url): ProfileFiles(directory: url, unarchived: ["history"])
            }
        let bookmarks = Self.open("bookmarks", default: BookmarkTree(), migrations: [], files, scheduler)
        let favorites = Self.open("favorites", default: Favorites(), migrations: [], files, scheduler)
        let settings = Self.open("settings", default: Settings(), migrations: [], files, scheduler)
        self.location = location
        self.files = files
        self.scheduler = scheduler
        self.bookmarks = bookmarks
        self.favorites = favorites
        self.settings = settings
        stores = ["bookmarks": bookmarks, "favorites": favorites, "settings": settings]
    }

    /// The store saved as `<name>.json`, loaded on first use or started from `default`. Later calls with the
    /// same name return the same store. The name may use letters, digits, `-` and `_`.
    public func store<Value: Codable & Sendable & Equatable>(
        _ name: String,
        default value: Value,
        migrations: [Migration] = []
    ) -> Store<Value> {
        if let existing = stores[name] {
            guard let store = existing as? Store<Value> else {
                preconditionFailure("The store \(name) holds another type.")
            }
            return store
        }
        precondition(
            !name.isEmpty
                && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") },
            "A store name must be a plain file name."
        )
        let store = Self.open(name, default: value, migrations: migrations, files, scheduler)
        stores[name] = store
        return store
    }

    /// Whether the profile could not acquire its exclusive lock and must not modify files on disk.
    public var isReadOnly: Bool { files?.isReadOnly ?? false }

    /// Called on the main actor when a store's write fails and remains unsaved.
    public var onWriteFailure: (@MainActor () -> Void)? {
        get { files?.onWriteFailure }
        set { files?.onWriteFailure = newValue }
    }

    /// Writes every store's unsaved changes now. The browser calls this before quitting.
    public func flush() {
        for store in stores.values {
            store.flush()
        }
    }

    private static func open<Value: Codable & Sendable & Equatable>(
        _ name: String,
        default value: Value,
        migrations: [Migration],
        _ files: ProfileFiles?,
        _ scheduler: any WriteScheduler
    ) -> Store<Value> {
        let version = migrations.count + 1
        guard let files else {
            return Store(value: value, file: nil, version: version, scheduler: scheduler, loadFailure: nil)
        }
        let loaded = files.load(Value.self, from: name, migrations: migrations)
        return Store(
            value: loaded.value ?? value,
            file: (files, name),
            version: version,
            scheduler: scheduler,
            loadFailure: files.isReadOnly ? .locked : loaded.failure
        )
    }
}
