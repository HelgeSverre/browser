import AppKit
import Interface
import Networking
import Profile
import Synchronization
import Testing

@testable import Browser

/// The focus ring is drawn only in the key window, and a test process never owns one.
final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

/// Notes every request a browser makes and answers none, so the page protocol after it still does.
final class RequestLog: URLProtocol, @unchecked Sendable {
    private static let paths = Mutex<Set<String>>([])
    static var requested: Set<String> { paths.withLock { $0 } }
    static func clear() { paths.withLock { $0 = [] } }

    override class func canInit(with request: URLRequest) -> Bool {
        if let path = request.url?.path { paths.withLock { _ = $0.insert(path) } }
        return false
    }
}

/// Delays that end when a test says so.
@MainActor
final class ManualDelays: DelayScheduler {
    private var waiting: [(id: Int, delay: TimeInterval, work: @MainActor () -> Void)] = []
    private var made = 0

    var delays: [TimeInterval] { waiting.map(\.delay) }

    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> DelayedWork {
        made += 1
        let id = made
        waiting.append((id, delay, work))
        return DelayedWork { [weak self] in self?.waiting.removeAll { $0.id == id } }
    }

    func end() {
        let ended = waiting
        waiting = []
        for item in ended { item.work() }
    }
}

/// Lets the main actor run what is waiting for it until `condition` holds. It never sleeps.
@MainActor
func eventually(_ condition: () -> Bool) async {
    for _ in 0..<5000 where !condition() { await Task.yield() }
}

/// The AppKit tests share the viewport suite, so that they run in one series, and so do the helpers
/// they share.
extension ViewportTests {
    /// A browser on `profile` whose requests go to `protocols`, tried in order. Unless told otherwise
    /// the profile is in memory and the test pages answer.
    func makeBrowser(
        profile: UserProfile = UserProfile(),
        appearance: Settings.ColorMode? = nil,
        serving protocols: [AnyClass] = [TabPages.self],
        filterCatalogue: [CatalogueList] = []
    ) -> Browser {
        // Otherwise native tabs may block the test host on an IconServices lookup.
        NSApplication.shared.applicationIconImage = NSImage(
            systemSymbolName: "globe",
            accessibilityDescription: nil
        )
        return Browser(
            session: TabPages.session(serving: protocols),
            profile: profile,
            appearance: appearance,
            filterCatalogue: filterCatalogue
        )
    }

    /// AppKit can shrink a new window to fit the screen when it appears. Finish laying out
    /// its contents before reading frames or sending pointer events.
    func openWindow(_ browser: Browser) throws -> (BrowserWindow, BrowserTab) {
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let content = try #require(window.window?.contentView)
        content.layoutSubtreeIfNeeded()
        return (window, tab)
    }

    /// A path of its own under the temporary directory for a profile, named with `prefix`.
    func profileDirectory(_ prefix: String = "profile") -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: prefix + "-" + UUID().uuidString,
            directoryHint: .isDirectory
        )
    }

    /// A window or session can keep the profile lock after the browser quits.
    /// Yield until the next launch can open the same directory for writing.
    func released(_ directory: URL) async {
        for _ in 0..<1000 {
            let isFree = autoreleasepool {
                !UserProfile(location: .directory(directory)).isReadOnly
            }
            if isFree { return }
            await Task.yield()
        }
        Issue.record("The ended launch still holds its profile.")
    }

    /// Waits until a tab has loaded, run its page's tasks and drawn. A page's script may start
    /// another load, so the load and the tasks are awaited twice.
    func settle(_ tab: BrowserTab) async {
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
    }

    /// Loads a test page in a tab and waits for it to settle.
    func load(_ path: String, in tab: BrowserTab) async {
        tab.addressText = "https://example.test\(path)"
        tab.go()
        await settle(tab)
    }
}
