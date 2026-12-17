import AppKit

/// Finds the title that typed text starts. Keys typed close together spell the start of one title;
/// the same key typed again goes to the next title that starts with it.
public struct MenuTypeSelect: Sendable {
    public private(set) var typed = ""
    private var lastKey = -TimeInterval.infinity

    public init() {}

    /// The index of the title to select after `text` is typed at `time`, among `titles` in order.
    /// A nil title cannot be selected. `current` is the index selected now.
    public mutating func select(
        _ text: String,
        at time: TimeInterval,
        among titles: [String?],
        current: Int?
    ) -> Int? {
        if time - lastKey > MenuStyle.typingPause { typed = "" }
        lastKey = time
        let repeatsOneKey = typed.count == 1 && typed.caseInsensitiveCompare(text) == .orderedSame
        if !repeatsOneKey { typed += text }
        func matches(_ index: Int) -> Bool {
            titles[index]?.range(of: typed, options: [.anchored, .caseInsensitive, .diacriticInsensitive])
                != nil
        }
        let count = titles.count
        guard count > 0 else { return nil }
        // A longer start keeps the current title while it still fits; a repeated key moves on.
        let start = (current ?? -1) + (repeatsOneKey || current == nil ? 1 : 0)
        return (0..<count).lazy.map { (start + $0 + count) % count }.first(where: matches)
    }
}
