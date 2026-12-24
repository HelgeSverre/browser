import CSS
import ContentBlocking
import Networking
import Synchronization

/// Turns the content blocker's hiding rules into styles for a document.
enum ElementHiding {
    private struct SharedIndex {
        weak var engine: FilterEngine?
        let index: Task<HidingIndex, Never>
    }

    /// One index for each set of rules in use. Profiles can differ, and new rules arrive with updates.
    private static let indexes = Mutex<[SharedIndex]>([])

    static func rules(for filter: FilterContext?, in session: BrowserSession) async -> (
        styles: UserStyles?, procedural: [String], scriptlets: [Scriptlet]
    )? {
        guard let filter, let blocker = session.contentBlocker.withLock({ $0 }),
            let engine = blocker.engine(for: filter.tab)
        else { return nil }
        let rules = engine.hidingRules(for: filter.document)
        guard !rules.hasNoStyles else { return (nil, rules.procedural, rules.scriptlets) }
        let styles = UserStyles(
            index: rules.usesGenericSelectors ? await index(for: engine) : nil,
            excluding: rules.excludedGenericSelectors,
            hidden: rules.selectors,
            styles: rules.styles.map { ($0.selector, $0.declarations) }
        )
        return (styles, rules.procedural, rules.scriptlets)
    }

    private static func index(for engine: FilterEngine) async -> HidingIndex {
        let task = indexes.withLock { indexes in
            indexes.removeAll { $0.engine == nil }
            if let known = indexes.first(where: { $0.engine === engine }) { return known.index }
            let task = Task.detached(priority: .userInitiated) { HidingIndex(engine.genericSelectors) }
            indexes.append(SharedIndex(engine: engine, index: task))
            return task
        }
        return await task.value
    }
}
