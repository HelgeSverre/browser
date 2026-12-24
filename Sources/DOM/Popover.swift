/// HTML §6.12. The states of the popover attribute.
package enum PopoverKind: String {
    case auto, hint, manual

    /// Any other keyword means manual, so that a page can feature-detect a
    /// newer state without an unexpected light dismissal.
    package init?(attribute: String?) {
        guard let attribute = attribute?.asciiLowercased else { return nil }
        self = attribute.isEmpty ? .auto : PopoverKind(rawValue: attribute) ?? .manual
    }
}

struct PopoverState {
    var isOpen = false
    /// The stack an open popover belongs to. A hint opened from an auto popover joins the auto stack.
    var stack: PopoverKind?
    var isChanging = false
    weak var previouslyFocused: Node?
}

package enum PopoverError: Error {
    case notSupported(String)
    case invalidState(String)
}

/// The live services of the page a popover needs. Without scripts no one
/// listens to events, but opening and focus still work.
package struct PopoverFocus {
    package var focused: () -> Node?
    package var open: (Node) -> Void
    package var restore: (Node) -> Void

    package init(
        focused: @escaping () -> Node?,
        open: @escaping (Node) -> Void,
        restore: @escaping (Node) -> Void
    ) {
        self.focused = focused
        self.open = open
        self.restore = restore
    }
}

package enum ButtonCommand: String {
    case togglePopover = "toggle-popover"
    case showPopover = "show-popover"
    case hidePopover = "hide-popover"
    case showModal = "show-modal"
    case close
    case requestClose = "request-close"

    var isDialogCommand: Bool {
        switch self {
        case .showModal, .close, .requestClose: true
        case .togglePopover, .showPopover, .hidePopover: false
        }
    }
}

extension Node {
    package var popoverKind: PopoverKind? {
        guard namespace == .html, isElement else { return nil }
        return PopoverKind(attribute: self["popover"])
    }

    package var isPopoverOpen: Bool { popoverState?.isOpen == true }

    // MARK: Stacks

    /// Open popovers of one stack, bottom to top. Unlike `topLayerElements`
    /// this includes popovers that are just being removed from the document.
    private func openPopovers(_ stack: PopoverKind) -> [Node] {
        topLayerNodes.compactMap(\.node).filter { $0.isPopoverOpen && $0.popoverState?.stack == stack }
    }

    /// The popover that light dismissal and Escape close first.
    package var topmostDismissiblePopover: Node? {
        openPopovers(.hint).last ?? openPopovers(.auto).last
    }

    private var nearestOpenPopover: Node? {
        flatTreeElementAncestors.first { $0.isPopoverOpen && $0.popoverState?.stack != .manual }
    }

    /// The nearest open popover that this node or an enclosing button controls.
    private var nearestTargetPopover: Node? {
        for node in flatTreeElementAncestors {
            guard let target = node.controlledPopover, target.isPopoverOpen,
                target.popoverState?.stack != .manual
            else { continue }
            return target
        }
        return nil
    }

    private var controlledPopover: Node? {
        if let target = commandTarget, target.popoverKind != nil { return target }
        return popoverTarget
    }

    /// The topmost open popover of `stack` that contains this node or `source`.
    private func popoverAncestor(in stack: [Node], source: Node?) -> Node? {
        func position(of candidate: Node?) -> Int? {
            guard let open = candidate?.nearestOpenPopover else { return nil }
            return stack.firstIndex { $0 === open }
        }
        return [position(of: flatTreeParent), position(of: source)].compactMap(\.self).max().map { stack[$0] }
    }

    // MARK: Opening

    /// Returns false when the popover is already open, which is not an error.
    private func canShowPopover(in document: Node? = nil) throws(PopoverError) -> Bool {
        guard popoverKind != nil else { throw .notSupported("The element is not a popover") }
        guard !isPopoverOpen else { return false }
        guard let current = nodeDocument, root(composed: true) === current, document ?? current === current
        else { throw .invalidState("The popover is not connected") }
        guard !isModalDialog else { throw .invalidState("The element is an open modal dialog") }
        guard !isFullscreenElement else { throw .invalidState("The element is fullscreen") }
        return true
    }

    package func showPopover(source: Node? = nil) throws(PopoverError) {
        guard try canShowPopover(), let document = nodeDocument else { return }
        var state = popoverState ?? PopoverState()
        let nested = state.isChanging
        state.isChanging = true
        popoverState = state
        defer { if !nested { popoverState?.isChanging = false } }
        guard sendBeforeToggle(opening: true, source: source), try canShowPopover(in: document) else {
            return
        }

        let kind = popoverKind
        var stack = kind
        switch kind {
        case .auto:
            document.closePopovers(.hint, above: nil, restoringFocus: false, events: !nested)
            let ancestor = popoverAncestor(in: document.openPopovers(.auto), source: source)
            document.closePopovers(.auto, above: ancestor, restoringFocus: false, events: !nested)
        case .hint:
            if let ancestor = popoverAncestor(in: document.openPopovers(.hint), source: source) {
                document.closePopovers(.hint, above: ancestor, restoringFocus: false, events: !nested)
            } else {
                document.closePopovers(.hint, above: nil, restoringFocus: false, events: !nested)
                if let ancestor = popoverAncestor(in: document.openPopovers(.auto), source: source) {
                    document.closePopovers(.auto, above: ancestor, restoringFocus: false, events: !nested)
                    stack = .auto
                }
            }
        case .manual, nil: break
        }
        // Closing the others ran listeners, which can change this element again.
        guard popoverKind == kind else { throw .invalidState("The popover state changed while opening") }
        guard try canShowPopover(in: document) else { return }

        let restoresFocus = kind != .manual && document.topmostDismissiblePopover == nil
        let focused = document.popoverFocus?.focused()
        popoverState?.isOpen = true
        popoverState?.stack = stack
        popoverState?.previouslyFocused = nil
        document.pushTopLayer(self)
        document.popoverFocus?.open(self)
        if restoresFocus, popoverKind != nil { popoverState?.previouslyFocused = focused }
        document.queueToggleEvent?(
            self,
            .popover,
            ToggleEventDetails(oldState: "closed", newState: "open", source: source)
        )
    }

    // MARK: Closing

    /// Close this popover and every popover nested in it. Without events the
    /// popover leaves the page silently, as when it is removed.
    package func hidePopover(restoringFocus: Bool = true, events: Bool = true, source: Node? = nil) {
        guard isPopoverOpen, let document = popoverDocument else { return }
        let nested = popoverState?.isChanging == true
        popoverState?.isChanging = true
        defer { if !nested { popoverState?.isChanging = false } }
        let events = events && !nested
        document.closePopovers(upTo: self, restoringFocus: restoringFocus, events: events)
        guard isPopoverOpen else { return }
        if events {
            sendBeforeToggle(opening: false, source: source)
            guard isPopoverOpen else { return }
            // A listener may have opened another popover above this one.
            document.closePopovers(upTo: self, restoringFocus: restoringFocus, events: false)
            guard isPopoverOpen else { return }
        }
        let previous = popoverState?.previouslyFocused
        popoverState?.isOpen = false
        popoverState?.stack = nil
        popoverState?.previouslyFocused = nil
        document.removeTopLayer(self)
        if events {
            document.queueToggleEvent?(
                self,
                .popover,
                ToggleEventDetails(oldState: "open", newState: "closed", source: source)
            )
        }
        if restoringFocus, let previous, let focused = document.popoverFocus?.focused(),
            isHostIncludingInclusiveAncestor(of: focused)
        {
            document.popoverFocus?.restore(previous)
        }
    }

    /// The document whose top layer holds this popover. Adoption can already
    /// have changed the node document.
    private var popoverDocument: Node? {
        if let document = nodeDocument, document.topLayerNodes.contains(where: { $0.node === self }) {
            return document
        }
        return nil
    }

    /// HTML "hide all popovers until". Nil closes both stacks completely.
    package func closePopovers(upTo endpoint: Node?, restoringFocus: Bool, events: Bool) {
        let stack = endpoint?.popoverState?.stack
        guard endpoint == nil || stack == .auto || stack == .hint else { return }
        closePopovers(
            .hint,
            above: stack == .hint ? endpoint : nil,
            restoringFocus: restoringFocus,
            events: events
        )
        guard stack != .hint else { return }
        closePopovers(.auto, above: endpoint, restoringFocus: restoringFocus, events: events)
    }

    private func closePopovers(
        _ stack: PopoverKind,
        above endpoint: Node?,
        restoringFocus: Bool,
        events: Bool
    ) {
        var events = events
        while true {
            let open = openPopovers(stack)
            var above = open[...]
            if let endpoint {
                guard let index = open.firstIndex(where: { $0 === endpoint }) else { return }
                above = open[(index + 1)...]
            }
            guard let last = above.last else { return }
            last.hidePopover(restoringFocus: restoringFocus, events: events)
            // A popover that is already closing further up the call stack stays
            // until that call finishes it.
            if last.isPopoverOpen { return }
            // Listeners which keep opening popovers do not get another event.
            if let next = openPopovers(stack).last, !open.contains(where: { $0 === next }) { events = false }
        }
    }

    /// HTML dialog show steps close the popovers that do not contain the dialog.
    package func closePopoversForDialog() {
        guard let document = nodeDocument, !document.topLayerNodes.isEmpty else { return }
        let ancestor =
            popoverAncestor(in: document.openPopovers(.hint), source: nil)
            ?? popoverAncestor(in: document.openPopovers(.auto), source: nil)
        document.closePopovers(upTo: ancestor, restoringFocus: false, events: true)
    }

    /// Popovers that left this document close without events.
    func reconcilePopovers() {
        for popover in topLayerNodes.compactMap(\.node)
        where popover.isPopoverOpen && popover.root(composed: true) !== self {
            closePopovers(upTo: popover, restoringFocus: false, events: false)
            popover.popoverState = nil
            removeTopLayer(popover)
        }
    }

    func popoverAttributeChanged(from old: String?) {
        guard isPopoverOpen, PopoverKind(attribute: old) != popoverKind else { return }
        hidePopover()
    }

    // MARK: Events

    @discardableResult
    package func sendBeforeToggle(opening: Bool, source: Node? = nil) -> Bool {
        let event = DOMEvent(type: "beforetoggle", cancelable: opening)
        event.toggle = ToggleEventDetails(
            oldState: opening ? "closed" : "open",
            newState: opening ? "open" : "closed",
            source: source
        )
        return (try? dispatchEvent(event)) ?? true
    }

    // MARK: Light dismissal

    /// HTML "topmost clicked popover". A press on the button that controls an
    /// open popover belongs to that popover.
    private func clickedPopover(in document: Node) -> Node? {
        let stacks = document.openPopovers(.auto) + document.openPopovers(.hint)
        let positions = [nearestOpenPopover, nearestTargetPopover].compactMap { popover in
            popover.flatMap { popover in stacks.firstIndex { $0 === popover } }
        }
        return positions.max().map { stacks[$0] }
    }

    package func beginLightDismissal(at target: Node?) {
        pressedPopover = topmostDismissiblePopover == nil ? nil : target?.clickedPopover(in: self)
    }

    package func finishLightDismissal(at target: Node?) {
        let pressed = pressedPopover
        pressedPopover = nil
        guard topmostDismissiblePopover != nil else { return }
        let popover = target?.clickedPopover(in: self)
        guard popover === pressed else { return }
        closePopovers(upTo: popover, restoringFocus: false, events: true)
    }

    /// Whether Escape addresses a popover before the topmost modal dialog.
    package var popoverForCloseRequest: Node? {
        guard let popover = topmostDismissiblePopover else { return nil }
        guard let dialog = topModalDialog else { return popover }
        let order = topLayerElements
        guard let popoverIndex = order.firstIndex(where: { $0 === popover }),
            let dialogIndex = order.firstIndex(where: { $0 === dialog })
        else { return popover }
        return popoverIndex > dialogIndex ? popover : nil
    }

    // MARK: Buttons

    private var canTargetPopover: Bool {
        guard namespace == .html else { return false }
        return tag == "button"
            || (tag == "input" && ["button", "submit", "image", "reset"].contains(inputType))
    }

    /// The popover that the popovertarget attribute gives to an enabled button.
    package var popoverTarget: Node? {
        guard canTargetPopover, !isDisabledFormControl, !(isFormSubmitter && formOwner != nil),
            let target = referencedElement("popovertarget"), target.popoverKind != nil
        else { return nil }
        return target
    }

    /// The element that the commandfor attribute gives to a button.
    package var commandTarget: Node? {
        guard namespace == .html, tag == "button" else { return nil }
        return referencedElement("commandfor")
    }

    /// The value of the command property. Custom commands keep their case.
    package var buttonCommand: DOMString {
        guard let value = attributeList[dom: QualifiedName("command")] else { return "" }
        if value.text.hasPrefix("--") { return value }
        return ButtonCommand(rawValue: value.text.asciiLowercased).map { .unicode($0.rawValue) } ?? ""
    }

    func activatePopoverTarget(from target: Node?) {
        guard let popover = popoverTarget else { return }
        // A click inside a popover that is nested in its own button belongs to the popover.
        if let target, popover.isHostIncludingInclusiveAncestor(of: target),
            isHostIncludingInclusiveAncestor(of: popover)
        {
            return
        }
        let action = self["popovertargetaction"]?.asciiLowercased
        if popover.isPopoverOpen {
            if action != "show" { popover.hidePopover(source: self) }
        } else if action != "hide" {
            try? popover.showPopover(source: self)
        }
    }

    /// Returns false when the button has no command target, so that its
    /// popovertarget attribute applies.
    func activateCommand() -> Bool {
        guard let target = commandTarget else { return false }
        let name = buttonCommand
        guard name != "" else { return true }
        let command = ButtonCommand(rawValue: name.text)
        if let command {
            guard command.isDialogCommand ? target.isHTMLDialog : target.popoverKind != nil else {
                return true
            }
        }
        let event = DOMEvent(type: "command", cancelable: true)
        event.command = CommandEventDetails(command: name, source: self)
        guard (try? target.dispatchEvent(event)) != false, let command,
            target.root(composed: true).tag == "#document"
        else { return true }
        switch command {
        case .showPopover: try? target.showPopover(source: self)
        case .hidePopover: target.hidePopover(source: self)
        case .togglePopover:
            if target.isPopoverOpen {
                target.hidePopover(source: self)
            } else {
                try? target.showPopover(source: self)
            }
        case .showModal, .close, .requestClose:
            target.nodeDocument?.performDialogCommand?(target, command, self)
        }
        return true
    }
}
