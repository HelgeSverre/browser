import Foundation

/// What a restored tab shows before it loads: its last committed address and title.
public struct SavedTab: Codable, Sendable, Equatable {
    public var id: TabID
    /// Nil for a tab that never committed a web page.
    public var url: URL?
    public var title: String

    public init(id: TabID, url: URL?, title: String) {
        self.id = id
        self.url = url
        self.title = title
    }
}

/// One window as the session store saves it.
///
/// `pages` is an array rather than a dictionary keyed by tab, because a dictionary with non-string
/// keys encodes as an alternating array in hash order, which is not diff-stable.
public struct WindowSnapshot: Codable, Sendable, Equatable {
    public var strip: TabStrip
    public var pages: [SavedTab]
    /// The window frame as x, y, width and height, or nil when it was never placed.
    public var frame: [Double]?

    public init(strip: TabStrip, pages: [SavedTab], frame: [Double]? = nil) {
        self.strip = strip
        self.pages = pages
        self.frame = frame
    }
}
