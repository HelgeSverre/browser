import DOM
import Foundation
import JavaScript
import Layout

package enum FocusTraversal: Sendable {
    case forward, backward

    package func nextTarget(
        after current: ObjectIdentifier?,
        in targets: [FocusTarget],
        tree: [FocusTarget]
    ) -> FocusTarget? {
        guard let current, let index = targets.firstIndex(where: { $0.id == current }) else {
            // A script or pointer can focus a negative tabindex. Resume in
            // tree order from that point without making it a Tab stop.
            if let current, let start = tree.firstIndex(where: { $0.id == current }) {
                let eligible = Set(targets.map(\.id))
                if self == .forward {
                    return tree[(start + 1)...].first { eligible.contains($0.id) }
                }
                return tree[..<start].last { eligible.contains($0.id) }
            }
            return self == .forward ? targets.first : targets.last
        }
        let next = index + (self == .forward ? 1 : -1)
        return targets.indices.contains(next) ? targets[next] : nil
    }
}

package struct FocusChange: Sendable {
    package let id: ObjectIdentifier?
    package let visible: Bool
    package let preventScroll: Bool
}

/// The document's live focus target and the selector state derived from it.
final class DocumentFocus {
    private let document: Node
    private var generation = 0
    private var pendingChange: FocusChange?
    private var focusedPath: [Node] = []
    private var keyboardInput = true
    let textEditing = TextEditing()

    private(set) var focused: Node?
    private(set) var isVisible = false
    var isRendered: ((Node) -> Bool)?
    var didChange: (() -> Void)?
    /// A repeated focus call can move the focused area back into an embedded
    /// document even when its local active element has not changed.
    var didRequestFocus: (() -> Void)?

    init(document: Node) {
        self.document = document
        document.focusLabeledControl = { [weak self] in self?.focusFromPointer($0) }
        document.popoverFocus = PopoverFocus(
            focused: { [weak self] in self?.focused },
            open: { [weak self] in self?.focusPopover($0) },
            restore: { [weak self] in self?.focusFromScript($0, visible: nil, preventScroll: true) }
        )
    }

    // HTML, DocumentOrShadowRoot.activeElement. Keyboard input continues to
    // target the focused control, even where the caller sees its host.
    func activeElement(in tree: Node) -> Node? {
        let candidate = (focused ?? document).retargeted(against: tree)
        guard candidate.root(composed: false) === tree else { return nil }
        if candidate !== document { return candidate }
        let root = document.children.first { !$0.tag.hasPrefix("#") }
        return root?.children.first { $0.tag == "body" } ?? root
    }

    func keyboardDidPress() {
        keyboardInput = true
        if let focused, !isVisible { focus(focused, visible: true, preventScroll: true) }
    }

    func focusFromScript(_ target: Node, visible: Bool?, preventScroll: Bool) {
        let indicate = target.requiresKeyboardInputForFocus || (focused == nil ? keyboardInput : isVisible)
        focus(target, visible: visible ?? indicate, preventScroll: preventScroll)
    }

    func focus(_ target: Node?, visible: Bool, preventScroll: Bool = false) {
        let next = target.flatMap { accepts($0) ? $0 : nil }
        if target == nil || next != nil {
            transition(to: next, visible: visible, preventScroll: preventScroll)
        } else if let focused, !accepts(focused) {
            transition(to: nil, visible: false, preventScroll: preventScroll)
        }
    }

    /// Applies pointer focus without creating a visible focus indicator for controls
    /// that do not require keyboard input.
    func focusFromPointer(_ target: Node?) {
        keyboardInput = false
        focus(target, visible: target?.requiresKeyboardInputForFocus ?? false, preventScroll: true)
    }

    /// Removes focus when the target no longer participates in this document.
    func reconcile() {
        guard let focused else { return }
        guard accepts(focused) else {
            transition(to: nil, visible: false, preventScroll: false)
            return
        }
        textEditing.reconcileComposition(in: focused)
        guard self.focused === focused else { return }
        let currentPath = focused.flatTreeElementAncestors
        if focusedPath.elementsEqual(currentPath, by: { $0 === $1 }) { return }
        clearState(for: focusedPath)
        focusedPath = currentPath
        updateState(for: focused)
        recordChange(preventScroll: true)
    }

    func takeChange() -> FocusChange? {
        defer { pendingChange = nil }
        return pendingChange
    }

    private func transition(to next: Node?, visible: Bool, preventScroll: Bool) {
        guard next !== focused else {
            guard let next else { return }
            didRequestFocus?()
            guard focused === next, isVisible != visible else { return }
            isVisible = visible
            updateState(for: next)
            recordChange(preventScroll: preventScroll)
            return
        }

        let previous = focused
        setFocused(nil, visible: false, preventScroll: preventScroll)
        let afterClear = generation
        if let previous {
            textEditing.commit(previous)
            guard focused == nil, generation == afterClear else { return }
            dispatch("blur", to: previous, relatedTarget: next)
            guard focused == nil, generation == afterClear else { return }
            dispatch("focusout", to: previous, relatedTarget: next, bubbles: true)
        }
        guard focused == nil, generation == afterClear else { return }

        guard let next, accepts(next) else { return }
        setFocused(next, visible: visible, preventScroll: preventScroll)
        let afterFocus = generation
        didRequestFocus?()
        guard focused === next, generation == afterFocus else { return }
        dispatch("focus", to: next, relatedTarget: previous)
        guard focused === next, generation == afterFocus else { return }
        dispatch("focusin", to: next, relatedTarget: previous, bubbles: true)
    }

    /// Listeners can move focus or make the target ineligible before the default action runs.
    func isFocusedAndEligible(_ node: Node) -> Bool {
        focused === node && accepts(node)
    }

    /// HTML §4.11.4.4 dialog focusing steps.
    func focusDialog(_ dialog: Node) {
        guard isConnected(dialog) else { return }
        if let target = dialogFocusTarget(in: dialog) {
            focusFromScript(target, visible: nil, preventScroll: false)
        } else if dialog.isModalDialog || focused.map({ !accepts($0) }) == true {
            focus(nil, visible: false, preventScroll: true)
        }
    }

    /// HTML §6.12 popover focusing steps. Without autofocus the focus stays where it is.
    private func focusPopover(_ popover: Node) {
        guard !popover.isHTMLDialog else { return focusDialog(popover) }
        guard isConnected(popover) else { return }
        var pending = [popover]
        while let node = pending.popLast() {
            guard node.isElement, node["inert"] == nil else { continue }
            if node["autofocus"] != nil, accepts(node) {
                focusFromScript(node, visible: nil, preventScroll: false)
                return
            }
            pending.append(contentsOf: node.flatTreeChildren.reversed())
        }
    }

    /// Restores focus after closing a dialog when focus is still inside the dialog
    /// or was cleared by opening it.
    func restoreFocusAfterClosingDialog(_ dialog: Node, previouslyFocused: Node?) {
        let shouldRestore =
            focused == nil
            || focused?.flatTreeElementAncestors.contains(where: { $0 === dialog }) == true
        if shouldRestore, let previouslyFocused, accepts(previouslyFocused) {
            focus(previouslyFocused, visible: false, preventScroll: true)
        } else {
            reconcile()
        }
    }

    private func dialogFocusTarget(in dialog: Node) -> Node? {
        if dialog["autofocus"] != nil, accepts(dialog) {
            return dialog
        }
        var firstFocusable: Node?
        var pending = Array(dialog.flatTreeChildren.reversed())
        while let node = pending.popLast() {
            guard node.isElement else { continue }
            if node["inert"] != nil { continue }
            if node.isHTMLDialog, node["open"] == nil { continue }
            if node["autofocus"] != nil, accepts(node) {
                return node
            }
            if firstFocusable == nil, accepts(node),
                (node.parsedTabIndex ?? (node.naturallyFocusable ? 0 : -1)) >= 0
            {
                firstFocusable = node
            }
            pending.append(contentsOf: node.flatTreeChildren.reversed())
        }
        if let firstFocusable { return firstFocusable }
        return accepts(dialog) ? dialog : nil
    }

    private func accepts(_ node: Node) -> Bool {
        node.canReceiveInteraction && !node.excludedFromInteraction && isConnected(node)
            && isRendered?(node) != false
    }

    private func isConnected(_ node: Node) -> Bool {
        var current: Node? = node
        while let ancestor = current {
            if ancestor === document { return true }
            current = ancestor.flatTreeParent
        }
        return false
    }

    private func setFocused(_ target: Node?, visible: Bool, preventScroll: Bool) {
        clearState(for: focusedPath)
        focusedPath.removeAll(keepingCapacity: true)
        if focused !== target { textEditing.spelling.reset() }
        focused = target
        isVisible = target != nil && visible
        if let target {
            focusedPath = target.flatTreeElementAncestors
            updateState(for: target)
        }
        generation += 1
        didChange?()
        recordChange(preventScroll: preventScroll)
    }

    private func clearState(for path: [Node]) {
        for node in path {
            node.userActionState.remove([.focus, .focusVisible, .focusWithin])
        }
    }

    private func updateState(for target: Node) {
        for node in focusedPath {
            node.userActionState.insert(.focusWithin)
            guard node === target || (node.shadowRoot != nil && target.retargeted(against: node) === node)
            else { continue }
            node.userActionState.insert(.focus)
            if isVisible {
                node.userActionState.insert(.focusVisible)
            } else {
                node.userActionState.remove(.focusVisible)
            }
        }
    }

    private func recordChange(preventScroll: Bool) {
        pendingChange = FocusChange(
            id: focused.map(ObjectIdentifier.init),
            visible: isVisible,
            preventScroll: preventScroll
        )
    }

    private func dispatch(
        _ type: String,
        to target: Node,
        relatedTarget: Node?,
        bubbles: Bool = false
    ) {
        let event = DOMEvent(type: type, bubbles: bubbles)
        event.composed = true
        event.isFocusEvent = true
        event.relatedTarget = relatedTarget
        _ = try? target.dispatchEvent(event)
    }
}

extension Node {
    fileprivate var requiresKeyboardInputForFocus: Bool {
        if tag == "textarea" || (isEditable && naturallyFocusable) { return true }
        guard tag == "input" else { return false }
        switch self["type"]?.lowercased() {
        case "button", "checkbox", "color", "file", "hidden", "image", "radio", "range", "reset", "submit":
            return false
        default:
            return true
        }
    }
}

extension ScriptBridge {
    func installElementFocus(on prototype: JSHostInterface, namespace: NodeNamespace) {
        func element(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            let node = try bridge.wrappedElement(from: receiver)
            guard node.namespace == namespace else { throw JSError.type("Invalid focus receiver") }
            return node
        }
        func owner(of node: Node, in bridge: ScriptBridge) throws -> ScriptBridge? {
            guard node.nodeDocument !== bridge.document else { return bridge }
            guard let frames = bridge.frames, let page = frames.owner(of: node) else { return nil }
            return try frames.realm(for: page.windowDocument)
        }
        prototype.accessor(
            "tabIndex",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try element(self, receiver)
                return .number(Double(node.parsedTabIndex ?? (node.naturallyFocusable ? 0 : -1)))
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try element(self, receiver)
                let text = String(try context.int32(value))
                guard node["tabindex"] != text else { return }
                guard node.setAttribute("tabindex", value: text) else { return }
                focus.reconcile()
                invalidateLayout(rendering: node)
            }
        )
        prototype.method("focus", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try element(self, receiver)
            guard let owner = try owner(of: node, in: self) else { return .undefined }
            let options = arguments.first.flatMap(FocusOptions.init)
            owner.focus.focusFromScript(
                node,
                visible: options?.visible,
                preventScroll: options?.preventScroll ?? false
            )
            return .undefined
        }
        prototype.method("blur", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let node = try element(self, receiver)
            guard let owner = try owner(of: node, in: self) else { return .undefined }
            guard owner.focus.focused === node else { return .undefined }
            owner.focus.focus(nil, visible: false)
            return .undefined
        }
    }
}

private struct FocusOptions {
    let visible: Bool?
    let preventScroll: Bool

    init?(_ value: JSValue) {
        guard case .object(let options) = value else { return nil }
        visible = options["focusVisible"]?.isTruthy
        preventScroll = options["preventScroll"]?.isTruthy ?? false
    }
}
