import CSS
import DOM
import Platform

/// The changes that an element makes to counters, in the order of CSS Lists 3 §4.6.
struct CounterChanges {
    let resets: [CounterChange]
    let increments: [CounterChange]
    let sets: [CounterChange]
    /// A list item also counts itself, unless it names `list-item` (CSS Lists 3 §4.8).
    let countsItem: Bool

    init?(style: ComputedStyle, isListItem: Bool) {
        guard style.hasCounterProperties || isListItem else { return nil }
        func changes(_ property: String) -> [CounterChange] {
            style[property].flatMap { CounterChange.list($0, for: property) } ?? []
        }
        if style.hasCounterProperties {
            resets = changes("counter-reset")
            increments = changes("counter-increment")
            sets = changes("counter-set")
        } else {
            resets = []
            increments = []
            sets = []
        }
        countsItem = isListItem && !increments.contains { $0.name == "list-item" }
        if resets.isEmpty, increments.isEmpty, sets.isEmpty, !countsItem { return nil }
    }
}

/// The counters that an element inherits from its ancestors and earlier siblings, from the outside in.
struct CounterScopes {
    fileprivate final class Counter {
        let isReversed: Bool
        private var isCounting: Bool
        private var total = 0
        private var lastStep = 0

        /// The start of a reversed counter that has none of its own (CSS Lists 3 §4.4.2). Without other
        /// changes the last item becomes 1. It is known once every element in scope has been counted.
        var start: Int { clamped(total + lastStep) }

        init(isReversed: Bool, findsStart: Bool) {
            self.isReversed = isReversed
            isCounting = findsStart
        }

        func count(step: Int, set value: Int?) {
            guard isCounting else { return }
            if step != 0 { lastStep = -step }
            total = clamped(total + (value ?? -step))
            if value != nil { isCounting = false }
        }
    }

    fileprivate struct Active {
        let counter: Counter
        /// The parent of the element that created the counter. The counter ends with it.
        let parent: ObjectIdentifier
        /// An offset from the counter's start while `isRelative`.
        var value: Int
        var isRelative = false

        var number: Int { isRelative ? clamped(counter.start + value) : value }
    }

    fileprivate var active: [String: [Active]] = [:]
}

/// Counters have the range of a 32-bit integer. Changes beyond it stop at its ends.
private func clamped(_ value: Int) -> Int { max(Int(Int32.min), min(value, Int(Int32.max))) }

/// Follows the counters through the box tree in tree order and writes the text that shows them.
///
/// Counters pass between siblings, so they cannot be resolved while a box is built on its own.
private struct CounterPass {
    var scopes: CounterScopes
    let customStyles: [String: CounterStyle]
    /// The number of counters with each name outside the innermost query container. Style containment
    /// lets its contents read these but not change them (CSS Containment 2 §3.4).
    var outer: [String: Int]
    var quoteDepth = 0
    var uses: [(box: Box, parts: [Part])] = []

    enum Part {
        case text(String)
        case counters([CounterScopes.Active], separator: String, style: GeneratedContent.CounterStyleRef)
    }

    init(scopes: CounterScopes, customStyles: [String: CounterStyle] = [:]) {
        self.scopes = scopes
        self.customStyles = customStyles
        outer = scopes.active.mapValues(\.count)
    }

    mutating func visitChildren(of box: Box) {
        guard NativeStackLimit().hasSpace else { return }
        var created: [String] = []
        let id = ObjectIdentifier(box)
        for child in box.styleChildren { visit(child, parent: id, created: &created) }
        for name in created {
            while scopes.active[name]?.last?.parent == id { scopes.active[name]?.removeLast() }
        }
    }

    private mutating func visit(_ box: Box, parent: ObjectIdentifier, created: inout [String]) {
        if box.node.tag == "#text" { return }
        // An anonymous box is not a parent in the element tree.
        if box.isAnonymousBox {
            for child in box.styleChildren { visit(child, parent: parent, created: &created) }
            return
        }
        // An element without a box of its own leaves counters alone (CSS Lists 3 §4.5).
        if let changes = box.counterChanges, !box.displayKind.isContents {
            apply(changes, parent: parent, created: &created)
        }
        if box.showsCounter || box.showsQuote {
            uses.append((box, parts(of: box.generatedContent, parent: parent, created: &created, for: box)))
        }
        guard box.isQueryContainer else { return visitChildren(of: box) }
        box.outerCounters = scopes
        let saved = (scopes, outer)
        outer = scopes.active.mapValues(\.count)
        visitChildren(of: box)
        (scopes, outer) = saved
    }

    private mutating func create(
        _ name: String,
        _ counter: CounterScopes.Active,
        created: inout [String]
    ) {
        // A sibling's counter ends here, but an ancestor's stays in scope around the new one.
        if scopes.active[name]?.last?.parent == counter.parent {
            scopes.active[name]?.removeLast()
        } else {
            created.append(name)
        }
        scopes.active[name, default: []].append(counter)
    }

    /// Finds the innermost counter, or creates one that starts at 0.
    private mutating func index(
        of name: String,
        parent: ObjectIdentifier,
        created: inout [String],
        changing: Bool
    ) -> Int {
        let count = scopes.active[name]?.count ?? 0
        if count > (changing ? outer[name] ?? 0 : 0) { return count - 1 }
        let counter = CounterScopes.Counter(isReversed: false, findsStart: false)
        create(name, .init(counter: counter, parent: parent, value: 0), created: &created)
        return count
    }

    private mutating func apply(
        _ changes: CounterChanges,
        parent: ObjectIdentifier,
        created: inout [String]
    ) {
        for (index, reset) in changes.resets.enumerated()
        where !changes.resets[(index + 1)...].contains(where: { $0.name == reset.name }) {
            create(
                reset.name,
                .init(
                    counter: .init(isReversed: reset.isReversed, findsStart: reset.value == nil),
                    parent: parent,
                    value: reset.value ?? 0,
                    isRelative: reset.value == nil
                ),
                created: &created
            )
        }
        var steps: [(name: String, value: Int)] = changes.increments.map { ($0.name, $0.value ?? 1) }
        if changes.countsItem {
            let index = index(of: "list-item", parent: parent, created: &created, changing: true)
            let isReversed = scopes.active["list-item"]?[index].counter.isReversed == true
            steps.append(("list-item", isReversed ? -1 : 1))
        }
        let sets = Dictionary(changes.sets.map { ($0.name, $0.value ?? 0) }) { $1 }
        for (name, value) in steps {
            let index = index(of: name, parent: parent, created: &created, changing: true)
            let changed = clamped((scopes.active[name]?[index].value ?? 0) + value)
            scopes.active[name]?[index].value = changed
            scopes.active[name]?[index].counter.count(step: value, set: sets[name])
        }
        for (name, value) in sets {
            let index = index(of: name, parent: parent, created: &created, changing: true)
            scopes.active[name]?[index].value = value
            scopes.active[name]?[index].isRelative = false
            scopes.active[name]?[index].counter.count(step: 0, set: value)
        }
    }

    private static let defaultQuotes: [(open: String, close: String)] = [
        ("\u{201C}", "\u{201D}"),
        ("\u{2018}", "\u{2019}"),
    ]

    private static func quotePairs(for box: Box) -> [(open: String, close: String)]? {
        let raw = box["quotes"].trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        if lower == "none" { return nil }
        if raw.isEmpty || lower == "auto" { return defaultQuotes }
        let strings = cssStrings(in: raw)
        guard !strings.isEmpty, strings.count.isMultiple(of: 2) else { return defaultQuotes }
        return stride(from: 0, to: strings.count, by: 2).map { (strings[$0], strings[$0 + 1]) }
    }

    private mutating func parts(
        of items: [GeneratedContent.Item],
        parent: ObjectIdentifier,
        created: inout [String],
        for box: Box
    ) -> [Part] {
        items.map { item in
            switch item {
            case .text(let text): return .text(text)
            case .counter(let name, let separator, let style):
                _ = index(of: name, parent: parent, created: &created, changing: false)
                let counters = scopes.active[name] ?? []
                return .counters(
                    separator == nil ? Array(counters.suffix(1)) : counters,
                    separator: separator ?? "",
                    style: style
                )
            case .quote(let kind):
                let pairs = Self.quotePairs(for: box)
                switch kind {
                case .open:
                    let mark = pairs.map { $0[min(quoteDepth, $0.count - 1)].open } ?? ""
                    quoteDepth += 1
                    return .text(mark)
                case .noOpen:
                    quoteDepth += 1
                    return .text("")
                case .close:
                    guard quoteDepth > 0 else { return .text("") }
                    quoteDepth -= 1
                    let mark = pairs.map { $0[min(quoteDepth, $0.count - 1)].close } ?? ""
                    return .text(mark)
                case .noClose:
                    if quoteDepth > 0 { quoteDepth -= 1 }
                    return .text("")
                }
            case .image:
                return .text("")
            }
        }
    }

    private func format(
        _ counters: [CounterScopes.Active],
        separator: String,
        style: GeneratedContent.CounterStyleRef
    ) -> String {
        switch style {
        case .none:
            return ""
        case .named(let name):
            return counters.map {
                CounterStyle.text(for: $0.number, in: name, custom: customStyles)
            }
            .joined(separator: separator)
        case .symbols(let symbols):
            let counterStyle = symbols.counterStyle
            return counters.map {
                counterStyle.text(for: $0.number, custom: customStyles)
            }
            .joined(separator: separator)
        }
    }

    /// Reversed counters know their start only now.
    func finish() {
        for (box, parts) in uses {
            let hasImage = box.generatedContent.contains {
                if case .image = $0 { return true }
                return false
            }
            if !hasImage {
                let text = parts.map { part in
                    switch part {
                    case .text(let text): return text
                    case .counters(let counters, let separator, let style):
                        return format(counters, separator: separator, style: style)
                    }
                }.joined()
                guard let node = box.children.last?.node, node.data != text else { continue }
                node.data = text
                continue
            }
            // Write each contiguous non-image run to its corresponding `#text` child.
            let textChildren = box.children.filter { $0.node.tag == "#text" }
            var childIndex = 0
            var segment = ""
            var segmentHasDynamic = false
            func flush() {
                defer {
                    segment = ""
                    segmentHasDynamic = false
                }
                guard segmentHasDynamic || !segment.isEmpty, childIndex < textChildren.count else { return }
                let node = textChildren[childIndex].node
                if node.data != segment { node.data = segment }
                childIndex += 1
            }
            for (item, part) in zip(box.generatedContent, parts) {
                switch item {
                case .image:
                    flush()
                case .counter, .quote:
                    segmentHasDynamic = true
                    switch part {
                    case .text(let text): segment += text
                    case .counters(let counters, let separator, let style):
                        segment += format(counters, separator: separator, style: style)
                    }
                case .text:
                    if case .text(let text) = part { segment += text }
                }
            }
            flush()
        }
    }
}

extension Engine {
    /// Resolves the counters in a whole document.
    func resolveCounters(in root: Box) {
        counterRoot = root
        guard usesCounters else { return }
        var pass = CounterPass(scopes: CounterScopes(), customStyles: sheet.counterStyles)
        pass.visitChildren(of: root)
        pass.finish()
    }

    /// Resolves the counters in a query container whose contents changed during layout.
    func resolveCounters(inContainer box: Box) {
        guard usesCounters else { return }
        guard let scopes = box.outerCounters else {
            // Nothing showed a counter until now, so the ones around the container are unknown.
            if let counterRoot { resolveCounters(in: counterRoot) }
            return
        }
        var pass = CounterPass(scopes: scopes, customStyles: sheet.counterStyles)
        pass.visitChildren(of: box)
        pass.finish()
    }
}

extension Box {
    var showsCounter: Bool {
        generatedContent.contains {
            if case .counter = $0 { return true }
            return false
        }
    }

    var showsQuote: Bool {
        generatedContent.contains {
            if case .quote = $0 { return true }
            return false
        }
    }
}
