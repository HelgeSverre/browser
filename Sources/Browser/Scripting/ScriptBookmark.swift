import AppKit
import Profile
import Web

/// A bookmark or a folder as scripts see it.
@MainActor
class ScriptBookmark: NSObject {
    let id: BookmarkID
    let store: Store<BookmarkTree>

    init(_ id: BookmarkID, in store: Store<BookmarkTree>) {
        self.id = id
        self.store = store
        super.init()
    }

    /// The key of the parent folder's elements this one is among.
    nonisolated class var elementKey: String { "" }

    private var isRoot: Bool { id == store.value.bar || id == store.value.other }

    override nonisolated var objectSpecifier: NSScriptObjectSpecifier? {
        onMainThread {
            if isRoot {
                guard let application = NSApp.scriptDescription else { return nil }
                return NSPropertySpecifier(
                    containerClassDescription: application,
                    containerSpecifier: nil,
                    key: id == store.value.bar ? "scriptBookmarksBar" : "scriptOtherBookmarks"
                )
            }
            guard let parent = store.value.parent(of: id),
                let container = ScriptBookmarkFolder(parent, in: store).objectSpecifier,
                let description = container.keyClassDescription
            else { return nil }
            return NSUniqueIDSpecifier(
                containerClassDescription: description,
                containerSpecifier: container,
                key: Self.elementKey,
                uniqueID: uniqueID
            )
        }
    }

    @objc var uniqueID: String { id.raw.uuidString }

    @objc var title: String {
        get { store.value.node(id)?.title ?? "" }
        set {
            guard !isRoot else {
                ScriptFailure("This folder cannot be renamed.").report()
                return
            }
            store.update { $0.rename(id, newValue) }
        }
    }

    /// The place in the parent folder, links and folders counted together from 1.
    @objc var index: Int {
        guard let parent = store.value.parent(of: id) else { return id == store.value.other ? 2 : 1 }
        return (store.value.children(of: parent).firstIndex { $0.id == id } ?? -1) + 1
    }

    func delete() throws {
        guard !isRoot else { throw ScriptFailure("This folder cannot be deleted.") }
        store.update { $0.remove(id) }
    }
}

@objc(ScriptBookmarkFolder)
final class ScriptBookmarkFolder: ScriptBookmark {
    override class var elementKey: String { "bookmarkFolders" }

    @objc var bookmarkFolders: [ScriptBookmarkFolder] {
        store.value.children(of: id).filter(\.isFolder).map { ScriptBookmarkFolder($0.id, in: store) }
    }

    @objc var bookmarkItems: [ScriptBookmarkItem] {
        store.value.children(of: id).filter { !$0.isFolder }.map { ScriptBookmarkItem($0.id, in: store) }
    }
}

@objc(ScriptBookmarkItem)
final class ScriptBookmarkItem: ScriptBookmark {
    override class var elementKey: String { "bookmarkItems" }

    @objc var address: String {
        get { store.value.node(id)?.url?.absoluteString ?? "" }
        set {
            do {
                let url = try Self.url(newValue)
                try store.update { try $0.setURL(id, url) }
            } catch {
                (error as? ScriptFailure ?? ScriptFailure("The bookmark no longer exists.")).report()
            }
        }
    }

    static func url(_ address: String) throws -> URL {
        guard case .web(let url) = AddressInput.resolve(address, searchTemplate: nil) else {
            throw ScriptFailure("“\(address)” is not a web address.", number: errAECoercionFail)
        }
        return url
    }
}
