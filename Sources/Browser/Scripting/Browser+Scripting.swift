import AppKit

/// The scripted application. `NSApplication` hands these keys to its delegate.
extension Browser {
    static let scriptingCommands = [
        MenuCommand(
            menu: .view,
            title: "Allow JavaScript from Apple Events",
            action: #selector(Browser.toggleJavaScriptFromAppleEvents(_:))
        )
    ]

    private static let scriptedKeys: Set = [
        "scriptWindows", "scriptBookmarkFolders", "scriptBookmarksBar", "scriptOtherBookmarks",
    ]

    func application(_ sender: NSApplication, delegateHandlesKey key: String) -> Bool {
        Self.scriptedKeys.contains(key)
    }

    /// The browser windows from front to back, then those not on screen.
    @objc var scriptWindows: [ChromeWindow] {
        let all = windows.compactMap { $0.window as? ChromeWindow }
        let ordered = NSApp.orderedWindows.compactMap { $0 as? ChromeWindow }.filter(all.contains)
        return ordered + all.filter { !ordered.contains($0) }
    }

    /// The application answers this one, so it works from the background and without a window.
    @objc func toggleJavaScriptFromAppleEvents(_ sender: Any?) {
        profile.settings.update { $0.allowsJavaScriptFromAppleEvents.toggle() }
    }

    @objc var scriptBookmarkFolders: [ScriptBookmarkFolder] { [scriptBookmarksBar, scriptOtherBookmarks] }

    @objc var scriptBookmarksBar: ScriptBookmarkFolder {
        ScriptBookmarkFolder(profile.bookmarks.value.bar, in: profile.bookmarks)
    }

    @objc var scriptOtherBookmarks: ScriptBookmarkFolder {
        ScriptBookmarkFolder(profile.bookmarks.value.other, in: profile.bookmarks)
    }
}

extension NSApplication {
    var scriptDescription: NSScriptClassDescription? { classDescription as? NSScriptClassDescription }
}
