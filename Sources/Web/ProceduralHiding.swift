import CSS
import ContentBlocking
import DOM
import Foundation
import Platform

/// Runs a page's procedural rules. The page does so before each new layout, because a rule can depend on
/// text and other content that no style sheet sees change.
final class ProceduralHiding {
    private let programs: [Program]
    /// What each program hides now. An element that stops matching shows again.
    private var hidden: [[ObjectIdentifier: Node]]

    /// Nil when no rule can run.
    init?(_ rules: [String]) {
        programs = rules.compactMap { ProceduralSelector($0).flatMap { Program($0, start: .document) } }
        guard !programs.isEmpty else { return nil }
        hidden = Array(repeating: [:], count: programs.count)
    }

    /// Returns whether the document changed.
    func run(in page: Page) -> Bool {
        let context = Context(page: page)
        var changed = false
        for (index, program) in programs.enumerated() {
            let found = program.elements(from: page.document, context)
            switch program.action {
            case .hide:
                var next: [ObjectIdentifier: Node] = [:]
                for node in found where !Self.isRoot(node) { next[ObjectIdentifier(node)] = node }
                if program.readsBox {
                    // Hiding changes the style that the rule read, so its result would alternate.
                    next.merge(hidden[index].filter { $0.value.root(composed: true) === page.document }) {
                        $1
                    }
                }
                hidden[index] = next
            case .remove:
                for node in found where !Self.isRoot(node) {
                    if page.removeFiltered(node) { changed = true }
                }
            case .removeAttributes(let test):
                for node in found {
                    for name in node.attributeList.names where test.matches(name) {
                        if node.removeAttribute(name) { changed = true }
                    }
                }
            case .removeClasses(let test):
                for node in found {
                    let classes = (node["class"] ?? "").split(whereSeparator: \.isWhitespace)
                    let kept = classes.filter { !test.matches(String($0)) }
                    guard kept.count < classes.count else { continue }
                    if node.setAttribute("class", value: kept.joined(separator: " ")) { changed = true }
                }
            }
        }
        return update(hidden.reduce(into: [:]) { $0.merge($1) { $1 } }) || changed
    }

    private var marked: [ObjectIdentifier: Node] = [:]

    private func update(_ next: [ObjectIdentifier: Node]) -> Bool {
        var changed = false
        for (id, node) in marked where next[id] == nil {
            node.hidingReasons.remove(.rule)
            changed = true
        }
        for (id, node) in next where marked[id] == nil {
            node.hidingReasons.insert(.rule)
            changed = true
        }
        marked = next
        return changed
    }

    /// A rule that climbs too far must not hide the whole page.
    private static func isRoot(_ node: Node) -> Bool {
        node.parent?.isElement != true || (node.tag == "body" && node.namespace == .html)
    }
}

extension ProceduralHiding {
    /// Values that every rule reads from the same state of the page.
    private final class Context {
        let page: Page
        private(set) lazy var elements = page.document.descendants.filter(\.isElement)
        private(set) lazy var path: String = {
            let parts = URLComponents(url: page.url, resolvingAgainstBaseURL: true)
            return (parts?.percentEncodedPath ?? "") + (parts?.percentEncodedQuery.map { "?" + $0 } ?? "")
        }()

        init(page: Page) { self.page = page }
    }

    /// A rule with its CSS parsed.
    private struct Program {
        /// Where the first selector looks for elements.
        enum Start { case document, descendants, element }

        private enum Step {
            case find(ElementSelector)
            /// Elements in relation to the current one, which is `:scope` in the selector.
            case relative(ElementSelector, amongSiblings: Bool)
            case matches(ElementSelector)
            case closest(ElementSelector)
            case nested(Program, expected: Bool)
            case test(ProceduralSelector.Step)
        }

        private var steps: [Step] = []
        let action: ProceduralSelector.Action
        /// Whether it reads a property whose computed value changes when the element has no box.
        private(set) var readsBox = false

        /// `display` itself, and those that `getComputedStyle()` resolves against the layout.
        private static func dependsOnBox(_ property: String) -> Bool {
            [
                "display", "width", "height", "block-size", "inline-size", "top", "right", "bottom", "left",
                "transform", "transform-origin", "perspective-origin", "line-height",
            ].contains(property)
                || ["margin", "padding", "inset", "grid-template"].contains { property.hasPrefix($0) }
        }

        init?(_ source: ProceduralSelector, start: Start) {
            guard NativeStackLimit().hasSpace else { return nil }
            action = source.action
            if start == .document {
                switch source.steps.first {
                case .css, .matchesPath: break
                default: steps.append(.find(ElementSelector("*")))
                }
            }
            for (index, step) in source.steps.enumerated() {
                switch step {
                case .css(let text):
                    // Nothing but tests of the address can come before the first selector.
                    let isFirst = source.steps[..<index].allSatisfy {
                        if case .matchesPath = $0 { true } else { false }
                    }
                    let trimmed = text.trimmingCharacters(in: .whitespaces)
                    let combinator = trimmed.first.map { ">+~".contains($0) } == true
                    if isFirst, start != .descendants, !combinator {
                        guard let selector = ElementSelector(validating: trimmed) else { return nil }
                        steps.append(start == .document ? .find(selector) : .matches(selector))
                    } else {
                        let space = isFirst && !combinator ? " " : ""
                        guard let selector = ElementSelector(validating: ":scope" + space + text) else {
                            return nil
                        }
                        let amongSiblings = combinator && trimmed.first != ">"
                        steps.append(.relative(selector, amongSiblings: amongSiblings))
                    }
                case .closestAncestor(let text):
                    guard let selector = ElementSelector(validating: text) else { return nil }
                    steps.append(.closest(selector))
                case .contains(let inner), .excludes(let inner):
                    let isWanted = if case .contains = step { true } else { false }
                    guard let program = Program(inner, start: isWanted ? .descendants : .element) else {
                        return nil
                    }
                    readsBox = readsBox || program.readsBox
                    steps.append(.nested(program, expected: isWanted))
                case .matchesStyle(let property, _, _):
                    readsBox = readsBox || Self.dependsOnBox(property)
                    steps.append(.test(step))
                default: steps.append(.test(step))
                }
            }
        }

        func elements(from start: Node, _ context: Context) -> [Node] {
            var current = [start]
            for step in steps {
                var seen: Set<ObjectIdentifier> = []
                current = current.flatMap { apply(step, to: $0, context) }
                    .filter { seen.insert(ObjectIdentifier($0)).inserted }
                if current.isEmpty { break }
            }
            return current
        }

        private func apply(_ step: Step, to node: Node, _ context: Context) -> [Node] {
            switch step {
            case .find(let selector): return context.elements.filter { selector.matches($0) }
            case .relative(let selector, let amongSiblings):
                let root = amongSiblings ? node.parent : node
                guard let root else { return [] }
                return ([root] + root.descendants).filter { selector.matches($0, scope: node) }
            case .matches(let selector): return selector.matches(node) ? [node] : []
            case .closest(let selector):
                var ancestor = node.parent
                while let candidate = ancestor, !selector.matches(candidate) { ancestor = candidate.parent }
                return ancestor.map { [$0] } ?? []
            case .nested(let program, let expected):
                guard NativeStackLimit().hasSpace else { return [] }
                return program.elements(from: node, context).isEmpty != expected ? [node] : []
            case .test(.ancestor(let count)):
                var ancestor: Node? = node
                for _ in 0..<count {
                    ancestor = ancestor?.parent
                    if ancestor == nil { return [] }
                }
                return ancestor.map { $0.isElement ? [$0] : [] } ?? []
            case .test(let test): return passes(test, node, context) ? [node] : []
            }
        }

        private func passes(_ test: ProceduralSelector.Step, _ node: Node, _ context: Context) -> Bool {
            switch test {
            case .hasText(let text): text.matches(node.textContent)
            case .minimumTextLength(let length): node.textContent.utf16.count >= length
            case .matchesPath(let text): text.matches(context.path)
            case .matchesAttribute(let name, let value):
                node.attributeList.entries.contains {
                    name.matches($0.name.qualified) && value.matches($0.value)
                }
            case .matchesStyle(let property, let value, let pseudoElement):
                context.page.computedStyle(for: node, pseudoElement: pseudoElement)[property]
                    .map(value.matches) == true
            case .css, .ancestor, .closestAncestor, .contains, .excludes: false
            }
        }
    }
}
