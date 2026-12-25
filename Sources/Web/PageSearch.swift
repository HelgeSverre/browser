import Foundation
import Layout

/// A request travels with the frame it belongs to. Consecutive next/previous actions
/// accumulate even if layout has not yet reported how many matches there are.
public struct PageSearch: Sendable, Equatable {
    public let query: String
    private var position = 0

    public init(query: String) {
        self.query = query
    }

    public func moving(by amount: Int) -> Self {
        var next = self
        next.position &+= amount
        return next
    }

    public struct Results: Sendable {
        public let matches: [TextMatch]
        public let currentIndex: Int?
        public var current: TextMatch? { currentIndex.map { matches[$0] } }
    }

    public func results(in layout: LayoutEngine, scroll: Double = 0) -> Results {
        let matches = layout.matches(for: query, scroll: scroll)
        guard !matches.isEmpty else { return Results(matches: [], currentIndex: nil) }
        let index = position % matches.count
        return Results(matches: matches, currentIndex: index < 0 ? index + matches.count : index)
    }
}
