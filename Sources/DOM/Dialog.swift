struct WeakNode {
    weak var node: Node?
}

struct DialogState {
    var isModal = false
    /// Orders the open dialogs of a document. A dialog that the parser opened keeps zero.
    var openingIndex = 0
    var returnValue: DOMString = ""
    weak var previouslyFocused: Node?
}

extension Node {
    package var isHTMLDialog: Bool {
        namespace == .html && tag == "dialog"
    }

    package var isModalDialog: Bool {
        isHTMLDialog && dialogState?.isModal == true && self["open"] != nil
    }

    package var dialogReturnValue: DOMString {
        get { dialogState?.returnValue ?? "" }
        set {
            if dialogState == nil {
                guard newValue != "" else { return }
                dialogState = DialogState(returnValue: newValue)
            } else {
                dialogState?.returnValue = newValue
            }
        }
    }

    /// HTML §4.11.4 computed `closedby` state keyword.
    package var dialogClosedBy: String {
        switch self["closedby"]?.asciiLowercased {
        case "any": return "any"
        case "closerequest": return "closerequest"
        case "none": return "none"
        default: return isModalDialog ? "closerequest" : "none"
        }
    }

    package func setDialogPreviouslyFocused(_ node: Node?) {
        if dialogState == nil {
            guard node != nil else { return }
            dialogState = DialogState(previouslyFocused: node)
        } else {
            dialogState?.previouslyFocused = node
        }
    }

    package func takeDialogPreviouslyFocused() -> Node? {
        defer { dialogState?.previouslyFocused = nil }
        return dialogState?.previouslyFocused
    }

    package func setModalDialog(_ modal: Bool) {
        if modal {
            guard isHTMLDialog, self["open"] != nil,
                let document = nodeDocument, root(composed: true) === document
            else { return }
            if dialogState == nil {
                dialogState = DialogState(isModal: true)
            } else {
                dialogState?.isModal = true
            }
            document.pushModalDialog(self)
        } else {
            clearModalState()
        }
    }

    package func clearModalState() {
        guard dialogState?.isModal == true else { return }
        dialogState?.isModal = false
        nodeDocument?.removeModalDialog(self)
    }

    /// HTML §4.11.4 "dialog setup steps". An open dialog that a script inserts becomes the topmost one.
    package func recordDialogOpening() {
        guard let document = nodeDocument else { return }
        document.dialogOpenings += 1
        if dialogState == nil { dialogState = DialogState() }
        dialogState?.openingIndex = document.dialogOpenings
    }

    /// The open dialogs of this document, in the order in which they opened.
    private var openDialogs: [Node] {
        flatTreeDescendants.filter { $0.isHTMLDialog && $0["open"] != nil }.enumerated()
            .sorted {
                ($0.element.dialogState?.openingIndex ?? 0, $0.offset)
                    < ($1.element.dialogState?.openingIndex ?? 0, $1.offset)
            }
            .map(\.element)
    }

    /// The dialog that Escape asks to close. A modal dialog keeps the ones below it open.
    package var dialogForCloseRequest: Node? {
        guard let dialog = openDialogs.last(where: { $0.isModalDialog || $0.dialogClosedBy != "none" }),
            dialog.dialogClosedBy != "none"
        else { return nil }
        return dialog
    }

    /// HTML §4.11.4 "nearest clicked dialog". The target of a click on the backdrop is the dialog.
    private func clickedDialog(isInside: (Node) -> Bool) -> Node? {
        if isModalDialog, !isInside(self) { return nil }
        return flatTreeElementAncestors.first { $0.isHTMLDialog && $0["open"] != nil }
    }

    package func beginDialogDismissal(at target: Node?, isInside: (Node) -> Bool) {
        pressedDialog = target?.clickedDialog(isInside: isInside)
    }

    /// HTML §4.11.4 "light dismiss open dialogs". Returns the dialog that a press and release outside closes.
    package func finishDialogDismissal(at target: Node?, isInside: (Node) -> Bool) -> Node? {
        let pressed = pressedDialog
        pressedDialog = nil
        let clicked = target?.clickedDialog(isInside: isInside)
        guard clicked === pressed, let topmost = openDialogs.last, topmost !== clicked,
            topmost.dialogClosedBy == "any"
        else { return nil }
        return topmost
    }

    /// The topmost currently open modal dialog in this document, if any.
    package var topModalDialog: Node? {
        for entry in modalDialogs.reversed() {
            if let node = entry.node, node.isModalDialog, node.root(composed: true) === self {
                return node
            }
        }
        return nil
    }

    /// Currently open modal dialogs in activation order (bottom to top).
    package var openModalDialogs: [Node] {
        modalDialogs.compactMap { entry in
            guard let node = entry.node, node.isModalDialog, node.root(composed: true) === self else {
                return nil
            }
            return node
        }
    }

    package var isInTopLayer: Bool {
        isModalDialog || isFullscreenElement || isPopoverOpen
    }

    /// CSS Positioned Layout 4 §3.2. Resolve pending removals against the new
    /// styles, retaining the original stacking order until the exit finishes.
    package func renderedTopLayerElements(retaining: (Node) -> Bool) -> [Node] {
        guard !topLayerNodes.isEmpty else { return [] }
        var rendered: [Node] = []
        topLayerNodes.removeAll { entry in
            guard let node = entry.node, node.root(composed: true) === self else { return true }
            guard node.isInTopLayer || retaining(node) else { return true }
            rendered.append(node)
            return false
        }
        return rendered
    }

    /// The currently active top-layer elements, in activation order.
    ///
    /// A node must still be connected to this document and retain a state
    /// which puts it in the top layer. Weak storage avoids retaining detached
    /// DOM subtrees through the document.
    package var topLayerElements: [Node] {
        topLayerNodes.compactMap { entry in
            guard let node = entry.node, node.root(composed: true) === self,
                node.isInTopLayer
            else { return nil }
            return node
        }
    }

    package var fullscreenElement: Node? {
        guard let element = storedFullscreenElement,
            element.isFullscreen && element.root(composed: true) === self
        else { return nil }
        return element
    }

    package var isFullscreenElement: Bool {
        isFullscreen && nodeDocument?.fullscreenElement === self
    }

    /// Mark one connected element as this document's fullscreen element and
    /// place it above existing top-layer entries. Passing nil exits fullscreen.
    package func setFullscreenElement(_ element: Node?) {
        guard tag == "#document" else { return }
        let next = element.flatMap { $0.root(composed: true) === self ? $0 : nil }
        let previous = storedFullscreenElement
        guard previous !== next else {
            if let next { pushTopLayer(next) }
            return
        }
        previous?.isFullscreen = false
        if let previous { removeTopLayer(previous) }
        storedFullscreenElement = next
        guard let next else {
            selectorRevision &+= 1
            selectorStateDidChange?(true)
            return
        }
        next.isFullscreen = true
        pushTopLayer(next)
    }

    func pushTopLayer(_ node: Node) {
        guard tag == "#document" else { return }
        topLayerNodes.removeAll { $0.node == nil || $0.node === node }
        topLayerNodes.append(WeakNode(node: node))
        selectorRevision &+= 1
        selectorStateDidChange?(true)
    }

    func removeTopLayer(_ node: Node) {
        guard tag == "#document" else { return }
        let count = topLayerNodes.count
        topLayerNodes.removeAll { $0.node == nil || $0.node === node }
        if count != topLayerNodes.count {
            selectorRevision &+= 1
            selectorStateDidChange?(true)
        }
    }

    func reconcileFullscreenElement() {
        guard tag == "#document", let expired = storedFullscreenElement else { return }
        guard expired.isFullscreen, expired.root(composed: true) === self else {
            expired.isFullscreen = false
            storedFullscreenElement = nil
            topLayerNodes.removeAll { $0.node == nil || $0.node === expired }
            selectorRevision &+= 1
            selectorStateDidChange?(true)
            return
        }
    }

    func pushModalDialog(_ dialog: Node) {
        modalDialogs.removeAll { $0.node == nil || $0.node === dialog }
        modalDialogs.append(WeakNode(node: dialog))
        pushTopLayer(dialog)
    }

    func removeModalDialog(_ dialog: Node) {
        var removed = false
        modalDialogs.removeAll { entry in
            guard let node = entry.node else { return true }
            if node === dialog {
                removed = true
                return true
            }
            return false
        }
        if removed {
            // The dialog ceases to be modal immediately. Leave its weak paint
            // entry in place until style resolution determines its overlay.
            selectorRevision &+= 1
            selectorStateDidChange?(true)
        }
    }

    func reconcileModalDialogs() {
        if !modalDialogs.isEmpty {
            var changed = false
            modalDialogs.removeAll { entry in
                guard let node = entry.node else { return true }
                if !node.isModalDialog || node.root(composed: true) !== self {
                    node.dialogState?.isModal = false
                    node.dialogState?.previouslyFocused = nil
                    changed = true
                    return true
                }
                return false
            }
            if changed {
                selectorRevision &+= 1
                selectorStateDidChange?(true)
            }
        }
        reconcileFullscreenElement()
        if !topLayerNodes.isEmpty { reconcilePopovers() }
    }

    /// HTML §4.11.4. A document's topmost modal dialog makes all nodes outside its
    /// flat-tree subtree inert.
    package var isBlockedByModalDialog: Bool {
        guard let document = nodeDocument, let top = document.topModalDialog else { return false }
        var current: Node? = self
        while let node = current {
            if node === top { return false }
            current = node.flatTreeParent
        }
        return root(composed: true) === document
    }
}
