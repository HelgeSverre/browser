import AppKit
import Profile
import Workspace

/// The open windows as the profile saves them, so the next launch can bring them back.
///
/// Each window writes its own snapshot as it changes. The saved value is never rebuilt from the
/// live windows at quit, when some of them are already gone.
///
/// A snapshot carries no identity of its own. The session keeps one owner per saved snapshot, in
/// the same order, and a snapshot whose window has closed has none.
@MainActor
final class WindowSession {
    /// Nil when nothing is saved: a profile in memory, or one that is read-only.
    private let store: Store<[WindowSnapshot]>?
    /// The window that owns each snapshot of the store, in the store's order.
    private var owners: [ObjectIdentifier?]
    private var isRestoring = false
    /// Set once the application has agreed to quit. Windows that close afterwards stay saved.
    var isTerminating = false

    init(profile: UserProfile) {
        guard profile.location != .memory else {
            store = nil
            owners = []
            return
        }
        let store = profile.store("session", default: [WindowSnapshot]())
        // A profile held by another instance, or saved by a newer build, is left exactly as it is.
        let isReadOnly = store.failure == .locked || store.failure == .newerVersion
        self.store = isReadOnly ? nil : store
        owners = Array(repeating: nil, count: isReadOnly ? 0 : store.value.count)
    }

    /// Why the saved session is not loading or saving normally.
    var failure: StoreFailure? { store?.failure }

    /// The windows saved by the last launch, until this one opens or restores a window.
    var saved: [WindowSnapshot] {
        owners.contains { $0 != nil } ? [] : store?.value ?? []
    }

    /// Opens every saved window with `open` and makes each the owner of its snapshot.
    /// - Returns: The restored windows in saved order, empty when nothing was saved.
    func restore(_ open: (WindowSnapshot) -> BrowserWindow) -> [BrowserWindow] {
        let snapshots = saved
        isRestoring = true
        let windows = snapshots.map(open)
        isRestoring = false
        owners = windows.map(ObjectIdentifier.init)
        // A repaired strip or a frame moved onto a screen is saved as it now is.
        for window in windows { record(window) }
        return windows
    }

    /// Saves the window as it is now.
    func record(_ window: BrowserWindow) {
        guard let store, !isRestoring else { return }
        let owner = ObjectIdentifier(window)
        if let index = owners.firstIndex(of: owner) {
            let snapshot = window.snapshot(after: store.value[index])
            store.update { $0[index] = snapshot }
            return
        }
        // Windows saved by a launch that restored none of them, or left by a quit that did not
        // happen, give way to the first window that opens.
        if !isTerminating {
            let kept = owners.indices.filter { owners[$0] != nil }
            owners = kept.map { owners[$0] }
            store.update { value in value = kept.map { value[$0] } }
        }
        let snapshot = window.snapshot(after: nil)
        owners.append(owner)
        store.update { $0.append(snapshot) }
    }

    /// Forgets a closing window when others stay open. The last window stays saved, because closing
    /// it quits the application, and so does every window that closes while the application quits.
    func windowWillClose(_ window: BrowserWindow) {
        guard let store, let index = owners.firstIndex(of: ObjectIdentifier(window)) else { return }
        let othersRemain = owners.indices.contains { $0 != index && owners[$0] != nil }
        if othersRemain, !isTerminating {
            owners.remove(at: index)
            store.update { $0.remove(at: index) }
        } else {
            owners[index] = nil
        }
    }

    /// Where a saved window goes on the screens now attached, or nil for a window that was never
    /// placed or whose saved frame is not four finite numbers with a positive size.
    ///
    /// The window goes to the screen holding most of it, else to the first. It shrinks to fit that
    /// screen, never below `minimum` where the screen allows, and moves until all of it is inside.
    /// - Parameter screens: The usable area of each screen, the main one first. With none, the
    ///   saved frame is returned as it is.
    nonisolated static func placement(of frame: [Double]?, on screens: [CGRect], minimum: CGSize) -> CGRect? {
        guard let frame, frame.count == 4, frame.allSatisfy(\.isFinite), frame[2] > 0, frame[3] > 0 else {
            return nil
        }
        var rect = CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
        func overlap(_ screen: CGRect) -> CGFloat {
            let shared = screen.intersection(rect)
            return shared.isNull ? 0 : shared.width * shared.height
        }
        guard var screen = screens.first else { return rect }
        for candidate in screens.dropFirst() where overlap(candidate) > overlap(screen) {
            screen = candidate
        }
        rect.size.width = min(max(rect.width, minimum.width), screen.width)
        rect.size.height = min(max(rect.height, minimum.height), screen.height)
        rect.origin.x = min(max(rect.minX, screen.minX), screen.maxX - rect.width)
        rect.origin.y = min(max(rect.minY, screen.minY), screen.maxY - rect.height)
        return rect
    }
}

extension BrowserWindow {
    /// The window as the session saves it: its strip, each tab's committed address and title, and
    /// its frame.
    ///
    /// A tab that is loading or failed to load shows a passing title, so it keeps the title saved in
    /// `previous`. A full-screen window keeps the frame saved there too.
    func snapshot(after previous: WindowSnapshot?) -> WindowSnapshot {
        let pages = strip.tabs.compactMap { entry -> SavedTab? in
            guard let tab = tabs[entry.id] else { return nil }
            let settled = previous?.pages.first { $0.id == entry.id }?.title ?? ""
            return SavedTab(id: entry.id, url: tab.current, title: tab.load == .idle ? tab.title : settled)
        }
        var frame = previous?.frame
        if let window, (window as? ChromeWindow)?.isFullScreen != true {
            frame = [window.frame.minX, window.frame.minY, window.frame.width, window.frame.height].map(
                Double.init
            )
        }
        return WindowSnapshot(strip: strip, pages: pages, frame: frame)
    }
}
