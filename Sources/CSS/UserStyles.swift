import DOM

/// Selectors that hide elements on every page. All documents share one index, because its tens of
/// thousands of rules would slow each sheet that held them.
package final class HidingIndex: Sendable {
    /// Selectors of one class or one id, which are nearly all of them.
    fileprivate let classes: Set<String>
    fileprivate let ids: Set<String>
    /// `styleRule` numbers the selector's text.
    fileprivate let others: RuleBuckets
    fileprivate let numbers: [String: Int]
    let attributeNames: Set<String>
    let userActions: UserActionState

    package init(_ selectors: [String]) {
        var classes: Set<String> = []
        var ids: Set<String> = []
        var others = RuleBuckets()
        var numbers: [String: Int] = [:]
        var attributeNames: Set<String> = []
        var userActions: UserActionState = []
        for text in selectors {
            if Self.isOneName(text) {
                if text.first == "." {
                    classes.insert(String(text.dropFirst()))
                } else {
                    ids.insert(String(text.dropFirst()))
                }
                continue
            }
            let number = numbers.count
            for selector in Selector.list(text) where !selector.isUnsupported {
                numbers[text] = number
                attributeNames.formUnion(selector.attributeNames)
                userActions.formUnion(selector.userActions)
                others.append(
                    SelectorRule(
                        selector: selector,
                        declarations: [UserStyles.hiding],
                        layer: .unlayered,
                        media: nil,
                        containers: [],
                        origin: .user,
                        sourceOrder: 0,
                        styleRule: number,
                        setsContent: false
                    )
                )
            }
        }
        self.classes = classes
        self.ids = ids
        self.others = others
        self.numbers = numbers
        self.attributeNames = attributeNames
        self.userActions = userActions
    }

    /// Whether the text is a class or an id whose name has no escape. The parser takes the rest.
    private static func isOneName(_ text: String) -> Bool {
        func startsName(_ byte: UInt8) -> Bool {
            byte >= 0x80 || byte == UInt8(ascii: "_") || (0x61...0x7a).contains(byte | 0x20)
        }
        var bytes = text.utf8[...]
        guard let mark = bytes.popFirst(), mark == UInt8(ascii: ".") || mark == UInt8(ascii: "#"),
            let first = bytes.first
        else { return false }
        let hyphen = UInt8(ascii: "-")
        guard startsName(first) || (first == hyphen && bytes.dropFirst().first.map(startsName) == true)
        else { return false }
        return bytes.allSatisfy { startsName($0) || $0 == hyphen || (0x30...0x39).contains($0) }
    }
}

/// The styles that the user's side adds to one document, between the browser's and the page's own.
package struct UserStyles: Sendable {
    static let hiding = Declaration(name: "display", value: "none", important: true)

    let index: HidingIndex?
    let rules: [Rule]
    private let excludedNames: Set<String>
    private let excludedRules: Set<Int>

    /// `excluding` names selectors of the index that spare this document. A selector that does not
    /// parse is dropped without its neighbours.
    package init(
        index: HidingIndex?,
        excluding: Set<String> = [],
        hidden: [String] = [],
        styles: [(selector: String, declarations: String)] = []
    ) {
        self.index = index
        excludedNames = excluding
        excludedRules = Set(excluding.compactMap { index?.numbers[$0] })
        func rule(_ selector: String, _ declarations: [Declaration]) -> Rule? {
            let selectors = Selector.list(selector)
            guard !selectors.isEmpty, !declarations.isEmpty else { return nil }
            return Rule(
                selectors: selectors,
                declarations: declarations,
                layer: .unlayered,
                containers: [],
                origin: .user
            )
        }
        rules =
            hidden.compactMap { rule($0, [Self.hiding]) }
            + styles.compactMap { rule($0.selector, CSSParser.declarations($0.declarations)) }
    }

    func forEachCandidate(for node: Node, _ visit: (SelectorRule) -> Void) {
        index?.others.forEachCandidate(for: node) { rule in
            if !excludedRules.contains(rule.styleRule) { visit(rule) }
        }
    }

    func hides(_ node: Node, pseudoElement: String?) -> Bool {
        guard let index, node.isElement else { return false }
        // One name aims at a small element. On the root it would take the whole page away.
        if pseudoElement == nil, node.tag != "html", node.tag != "body" {
            if let id = node.attributeList["id"], index.ids.contains(id),
                !excludedNames.contains("#" + id)
            {
                return true
            }
            var isHidden = false
            if let names = node.attributeList["class"], !names.isEmpty {
                forEachSelectorToken(names) { token in
                    let name = String(token)
                    if !isHidden, index.classes.contains(name), !excludedNames.contains("." + name) {
                        isHidden = true
                    }
                }
            }
            if isHidden { return true }
        }
        var isHidden = false
        forEachCandidate(for: node) { rule in
            guard !isHidden, rule.selector.pseudoElement == pseudoElement else { return }
            isHidden = rule.selector.matchesOriginating(node, shadowHost: nil)
        }
        return isHidden
    }
}
