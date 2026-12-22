import AppKit
import Profile
import Workspace

/// `make new tab at end of tabs of window 1 with properties {URL:"…"}` and the like.
@objc(ScriptMakeCommand)
final class ScriptMakeCommand: NSCreateCommand {
    override func performDefaultImplementation() -> Any? {
        nonisolated(unsafe) let command = self
        return onMainThread {
            do { return try command.make().objectSpecifier } catch {
                (error as? ScriptFailure ?? ScriptFailure(error.localizedDescription)).report(in: command)
                return nil
            }
        }
    }

    @MainActor
    private func make() throws -> NSObject {
        guard let browser = NSApp.delegate as? Browser else { throw ScriptFailure("Browser is quitting.") }
        var properties = resolvedKeyDictionary
        let location = evaluatedArguments?["Location"] as? NSPositionalSpecifier
        let container = location.map(\.insertionContainer) ?? told
        let made: NSObject
        switch createClassDescription.className {
        case "window":
            guard let window = browser.openWindow().window else { throw ScriptFailure("No window opened.") }
            made = window
        case "tab":
            let window = (container as? ChromeWindow)?.windowController as? BrowserWindow
            if location != nil, window == nil {
                throw ScriptFailure("A tab goes in a window.", number: errAENoSuchObject)
            }
            made = try makeTab(
                in: window ?? browser.frontWindow ?? browser.openWindow(),
                at: location?.insertionIndex,
                address: properties.removeValue(forKey: "address") as? String
            )
        case "bookmark item", "bookmark folder":
            if location != nil, !(container is ScriptBookmarkFolder) {
                throw ScriptFailure("A bookmark goes in a bookmark folder.", number: errAENoSuchObject)
            }
            made = try makeBookmark(
                in: container as? ScriptBookmarkFolder ?? browser.scriptBookmarksBar,
                at: location,
                title: properties.removeValue(forKey: "title") as? String,
                address: properties.removeValue(forKey: "address") as? String
            )
        default:
            throw ScriptFailure("Browser cannot make that.", number: errAENoSuchObject)
        }
        for (key, value) in properties {
            guard createClassDescription.hasWritableProperty(forKey: key) else {
                throw ScriptFailure("“\(key)” cannot be set.", number: errAEWriteDenied)
            }
            made.setValue(made.coerceValue(value, forKey: key), forKey: key)
        }
        return made
    }

    /// The target of the `tell` around the command, which Cocoa leaves out of a command that has no
    /// direct parameter.
    @MainActor
    private var told: Any? {
        guard let subject = appleEvent?.attributeDescriptor(forKeyword: 0x7375_626A),  // 'subj'
            subject.descriptorType == typeObjectSpecifier
        else { return nil }
        return NSScriptObjectSpecifier(descriptor: subject)?.objectsByEvaluatingSpecifier
    }

    @MainActor
    private func makeTab(in window: BrowserWindow, at index: Int?, address: String?) throws -> ScriptTab {
        let tab = ScriptTab(window.openTab(showing: address == nil ? .start : nil))
        if let address {
            do { try tab.open(address) } catch {
                tab.tab.close()
                throw error
            }
        }
        if let index { window.move(tab.tab, toInsertionPoint: index) }
        return tab
    }

    /// The insertion point counts only elements of the new one's kind; the folder counts both.
    @MainActor
    private func makeBookmark(
        in folder: ScriptBookmarkFolder,
        at location: NSPositionalSpecifier?,
        title: String?,
        address: String?
    ) throws -> ScriptBookmark {
        let isFolder = createClassDescription.className == "bookmark folder"
        let node: Bookmark
        if isFolder {
            node = Bookmark(folder: title ?? "New Folder")
        } else {
            guard let address else {
                throw ScriptFailure("A bookmark item needs a URL.", number: errAEParamMissed)
            }
            node = Bookmark(title: title ?? address, url: try ScriptBookmarkItem.url(address))
        }
        let siblings: [ScriptBookmark] = isFolder ? folder.bookmarkFolders : folder.bookmarkItems
        let next = location.flatMap { siblings.indices.contains($0.insertionIndex) ? $0.insertionIndex : nil }
        try folder.store.update {
            try $0.add(node, to: folder.id, at: next.map { siblings[$0].index - 1 })
        }
        return isFolder
            ? ScriptBookmarkFolder(node.id, in: folder.store) : ScriptBookmarkItem(node.id, in: folder.store)
    }
}

@objc(ScriptDeleteCommand)
final class ScriptDeleteCommand: ScriptCommand {
    override func run() throws -> Any? {
        for target in try targets() {
            switch target {
            case let tab as ScriptTab: tab.tab.close()
            case let bookmark as ScriptBookmark: try bookmark.delete()
            default: throw ScriptFailure("Only tabs and bookmarks can be deleted.")
            }
        }
        return nil
    }
}

@objc(ScriptDuplicateCommand)
final class ScriptDuplicateCommand: ScriptCommand {
    override func run() throws -> Any? {
        let copies = try tabs().compactMap { target in
            target.window.flatMap { ScriptTab($0.duplicate(target.tab)).objectSpecifier }
        }
        return copies.count == 1 ? copies[0] : copies
    }
}

@objc(ScriptMoveCommand)
final class ScriptMoveCommand: ScriptCommand {
    override func run() throws -> Any? {
        let moving = try tabs()
        guard let location = evaluatedArguments?["ToLocation"] as? NSPositionalSpecifier,
            let window = (location.insertionContainer as? ChromeWindow)?.windowController as? BrowserWindow
        else { throw ScriptFailure("A tab moves to a place among the tabs of a window.") }
        // Each tab goes right before the one that stood at the insertion point, so several keep their order.
        let moved = Set(moving.map(\.tab.id))
        let next = window.strip.tabs.dropFirst(location.insertionIndex).first { !moved.contains($0.id) }?.id
        for target in moving {
            let index = window.strip.tabs.firstIndex { $0.id == next } ?? window.strip.tabs.count
            if target.window === window {
                window.move(target.tab, toInsertionPoint: index)
            } else {
                try browser.move(target.tab, to: window, at: index, joining: window.group(around: index))
            }
        }
        return nil
    }
}

/// Cocoa's own command answers without quitting an application that returns to `NSApplication.run`
/// from `main`.
@objc(ScriptQuitCommand)
final class ScriptQuitCommand: ScriptCommand {
    override func run() throws -> Any? {
        // The script gets its answer first.
        RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        return nil
    }
}

extension BrowserWindow {
    /// The group with tabs on both sides of an insertion point, which a tab put there joins.
    fileprivate func group(around index: Int) -> GroupID? {
        guard index > 0, index < strip.tabs.count, strip.tabs[index - 1].group == strip.tabs[index].group
        else { return nil }
        return strip.tabs[index].group
    }

    /// Put a tab of this window between the tabs now before and after `index`.
    fileprivate func move(_ tab: BrowserTab, toInsertionPoint index: Int) {
        guard let current = strip.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let group = group(around: index)
        update { $0.move(tab.id, to: current < index ? index - 1 : index, joining: group) }
    }
}
