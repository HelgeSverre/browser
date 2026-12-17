import AppKit

/// What was entered at a prompt, oldest first, and the place the user has stepped back to.
public struct PromptHistory: Equatable, Sendable {
    public private(set) var entries: [String] = []
    /// When set, only the newest entries up to this count are kept.
    public var limit: Int?
    /// The entry shown while stepping through the history, counted from the oldest.
    private var cursor: Int?
    /// What was being typed when the stepping began. It comes back after the newest entry.
    private var draft = ""

    public init(limit: Int? = nil) {
        self.limit = limit
    }

    /// Whether the user has stepped back from what they were typing.
    public var isBrowsing: Bool { cursor != nil }

    mutating func discardDraft() {
        cursor = nil
        draft = ""
    }

    /// Adds an entry as the newest and ends any stepping. Blank text, and text equal to the newest
    /// entry, adds nothing.
    public mutating func record(_ text: String) {
        discardDraft()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text != entries.last else {
            return
        }
        entries.append(text)
        if let limit {
            let excess = entries.count - max(0, limit)
            if excess > 0 { entries.removeFirst(excess) }
        }
    }

    /// Steps to the entry before the one shown, keeping `current` as the draft on the first step.
    /// Nil when there is none before it.
    public mutating func previous(from current: String) -> String? {
        guard !entries.isEmpty else { return nil }
        guard let index = cursor else {
            draft = current
            cursor = entries.count - 1
            return entries[entries.count - 1]
        }
        guard index > 0 else { return nil }
        cursor = index - 1
        return entries[index - 1]
    }

    /// Steps to the entry after the one shown, and after the newest to the draft. Nil when the
    /// user is not stepping.
    public mutating func next() -> String? {
        guard let index = cursor else { return nil }
        if index + 1 < entries.count {
            cursor = index + 1
            return entries[index + 1]
        }
        cursor = nil
        return draft
    }
}
