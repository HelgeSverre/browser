import AppKit
import Interface

/// A named gallery page, built once for each scheme.
struct Board: Sendable {
    let name: String
    let build: @MainActor (Canvas) -> Void

    static let halfWidth: CGFloat = 640
    static let all: [Board] = [
        Board(name: "tokens", build: tokens),
        Board(name: "buttons", build: buttons),
        Board(name: "tabs", build: tabs),
        Board(name: "controls", build: controls),
        Board(name: "menus", build: menus),
        Board(name: "settings", build: settings),
        Board(name: "start", build: start),
        Board(name: "bookmarks", build: bookmarks),
        Board(name: "console", build: console),
        Board(name: "network", build: network),
        Board(name: "permissions", build: permissions),
    ]
}
