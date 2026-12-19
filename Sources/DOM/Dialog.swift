struct WeakNode {
    weak var node: Node?
}

struct DialogState {
    var isModal = false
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

    func pushModalDialog(_ dialog: Node) {
        modalDialogs.removeAll { $0.node == nil || $0.node === dialog }
        modalDialogs.append(WeakNode(node: dialog))
        selectorRevision &+= 1
        selectorStateDidChange?(true)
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
            selectorRevision &+= 1
            selectorStateDidChange?(true)
        }
    }

    func reconcileModalDialogs() {
        guard !modalDialogs.isEmpty else { return }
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
