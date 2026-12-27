import DOM
import Foundation

extension StyleSheet {
    /// Captures the dynamic selectors that can apply to this tree. The result
    /// can cheaply reject unrelated interaction updates without recascading.
    package func userActionMatcher(in document: Node) -> UserActionMatcher {
        guard !userActions.isEmpty else { return UserActionMatcher([]) }
        var candidates: [UserActionMatcher.Candidate] = []
        var roots = [(document, self)]
        while let (root, sheet) = roots.popLast() {
            let host = root.documentFragmentHost
            func collect(_ element: Node) {
                var ancestors = AncestorCheck(element, shadowHost: host)
                sheet.forEachCandidateIncludingPseudoElements(for: element) { rule in
                    guard !rule.selector.userActions.isEmpty,
                        rule.mediaMatches(viewportWidth, height: viewportHeight),
                        ancestors.mayMatch(rule.selector)
                    else { return }
                    candidates.append(.init(node: element, selector: rule.selector, host: host))
                }
                sheet.userStyles?.forEachCandidate(for: element) { rule in
                    guard !rule.selector.userActions.isEmpty else { return }
                    candidates.append(.init(node: element, selector: rule.selector, host: nil))
                }
                if element.isElement {
                    var slot = element.assignedSlot
                    while let currentSlot = slot {
                        let slotRoot = currentSlot.root(composed: false)
                        if let slotSheet = shadowSheets[ObjectIdentifier(slotRoot)] {
                            slotSheet.forEachSlottedCandidateIncludingPseudoElements(for: element) { rule in
                                guard !rule.selector.userActions.isEmpty,
                                    rule.mediaMatches(viewportWidth, height: viewportHeight)
                                else { return }
                                candidates.append(
                                    .init(
                                        slottedNode: element,
                                        slot: currentSlot,
                                        selector: rule.selector,
                                        host: slotRoot.documentFragmentHost
                                    )
                                )
                            }
                        }
                        slot = currentSlot.assignedSlot
                    }
                    if root.shadowOptions != nil, let partAttr = element.attributeList["part"],
                        !partAttr.isEmpty
                    {
                        var exposed = Set<String>()
                        forEachSelectorToken(partAttr) { exposed.insert(String($0)) }
                        var currentShadowRoot: Node? = root
                        while !exposed.isEmpty, let shadowRoot = currentShadowRoot,
                            let shadowHost = shadowRoot.documentFragmentHost
                        {
                            let outerRoot = shadowHost.root(composed: false)
                            let outerInShadow = outerRoot.shadowOptions != nil
                            let outerSheet = outerInShadow ? shadowSheets[ObjectIdentifier(outerRoot)] : self
                            outerSheet?.forEachPartCandidateIncludingPseudoElements(for: exposed) { rule in
                                guard !rule.selector.userActions.isEmpty,
                                    rule.mediaMatches(viewportWidth, height: viewportHeight)
                                else { return }
                                candidates.append(
                                    .init(
                                        partElement: element,
                                        partHost: shadowHost,
                                        exposedParts: exposed,
                                        selector: rule.selector,
                                        outerShadowHost: outerInShadow ? outerRoot.documentFragmentHost : nil
                                    )
                                )
                            }
                            if outerInShadow, let exportAttr = shadowHost.attributeList["exportparts"],
                                !exportAttr.isEmpty
                            {
                                exposed = Self.mappedExportParts(exposed, exportAttr: exportAttr)
                                currentShadowRoot = outerRoot
                            } else {
                                break
                            }
                        }
                    }
                }
            }
            if let host { collect(host) }
            for element in root.descendants where element.isElement {
                collect(element)
                if let shadow = element.shadowRoot, let inner = shadowSheets[ObjectIdentifier(shadow)] {
                    roots.append((shadow, inner))
                }
            }
        }
        return UserActionMatcher(candidates)
    }
}

package struct UserActionMatcher {
    fileprivate struct Candidate {
        enum Kind {
            case originating(host: Node?)
            case slotted(slot: Node, host: Node?)
            case part(partHost: Node, exposedParts: Set<String>, outerShadowHost: Node?)
        }

        let node: Node
        let selector: Selector
        let kind: Kind
        let actions: UserActionState
        var matches: Bool

        init(node: Node, selector: Selector, host: Node?) {
            self.node = node
            self.selector = selector
            self.kind = .originating(host: host)
            actions = selector.userActions
            matches = selector.matchesOriginating(node, shadowHost: host)
        }

        init(slottedNode: Node, slot: Node, selector: Selector, host: Node?) {
            self.node = slottedNode
            self.selector = selector
            self.kind = .slotted(slot: slot, host: host)
            actions = selector.userActions
            matches = selector.matchesSlotted(slottedNode, slot: slot, shadowHost: host)
        }

        init(
            partElement: Node,
            partHost: Node,
            exposedParts: Set<String>,
            selector: Selector,
            outerShadowHost: Node?
        ) {
            self.node = partElement
            self.selector = selector
            self.kind = .part(
                partHost: partHost,
                exposedParts: exposedParts,
                outerShadowHost: outerShadowHost
            )
            actions = selector.userActions
            matches = selector.matchesPart(
                partElement,
                host: partHost,
                exposedParts: exposedParts,
                outerShadowHost: outerShadowHost
            )
        }

        func evaluate() -> Bool {
            switch kind {
            case .originating(let host):
                selector.matchesOriginating(node, shadowHost: host)
            case .slotted(let slot, let host):
                selector.matchesSlotted(node, slot: slot, shadowHost: host)
            case .part(let partHost, let exposedParts, let outerShadowHost):
                selector.matchesPart(
                    node,
                    host: partHost,
                    exposedParts: exposedParts,
                    outerShadowHost: outerShadowHost
                )
            }
        }
    }

    private var candidates: [Candidate]
    private let actions: UserActionState

    fileprivate init(_ candidates: [Candidate]) {
        self.candidates = candidates
        actions = candidates.reduce(into: []) { $0.formUnion($1.actions) }
    }

    /// Report the elements whose selector matches changed, including those without layout boxes.
    package mutating func changedElements(for changes: UserActionState) -> [Node] {
        guard !actions.isDisjoint(with: changes) else { return [] }
        var changed: [Node] = []
        for index in candidates.indices where !candidates[index].actions.isDisjoint(with: changes) {
            let matches = candidates[index].evaluate()
            if matches != candidates[index].matches { changed.append(candidates[index].node) }
            candidates[index].matches = matches
        }
        return changed
    }
}
