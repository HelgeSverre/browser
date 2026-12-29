import AppKit
import Web
import Workspace

/// A tab the user closed, as Reopen Closed Tab brings it back: what it showed and where it was.
@MainActor
struct ClosedTab {
    /// The split the tab was one page of.
    struct Split: Equatable {
        /// The other page, which stayed open.
        var partner: TabID
        var axis: TabSplit.Axis
        /// Whether the closed page was the left or top one.
        var isLeading: Bool
        /// The first page's share.
        var fraction: Double
    }

    /// The tab's identity, committed address and title. No address means the start page.
    var page: SavedTab
    /// Its back and forward list, with each entry's scroll position and state.
    var history: NavigationHistory
    /// The window it was closed in.
    weak var window: BrowserWindow?
    /// Its place in that window's strip.
    var index: Int
    var group: GroupID?
    var isPinned: Bool
    var split: Split?
}

/// The tabs closed in this run of the browser, the last one last. Nothing is dropped from it: an
/// entry is a title and a history list, without the page itself, and the list ends with the run.
@MainActor
struct ClosedTabs {
    private(set) var entries: [ClosedTab] = []

    var isEmpty: Bool { entries.isEmpty }

    /// Notes a tab that is about to be closed in a window, with its place in that window's strip.
    mutating func record(_ tab: BrowserTab, in window: BrowserWindow) {
        let strip = window.strip
        guard let index = strip.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let split = strip.split(containing: tab.id).flatMap { split in
            split.partner(of: tab.id).map {
                ClosedTab.Split(
                    partner: $0,
                    axis: split.axis,
                    isLeading: split.first == tab.id,
                    fraction: split.fraction
                )
            }
        }
        entries.append(
            ClosedTab(
                page: SavedTab(id: tab.id, url: tab.savedAddress, title: tab.committedTitle),
                history: tab.navigationHistory,
                window: window,
                index: index,
                group: strip.tabs[index].group,
                isPinned: strip.tabs[index].isPinned,
                split: split
            )
        )
    }

    /// Takes the tab closed last off the list.
    mutating func takeLast() -> ClosedTab? { entries.popLast() }
}
