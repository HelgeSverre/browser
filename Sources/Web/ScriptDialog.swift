import DOM
import JavaScript

extension ScriptBridge {
    func installDialogPrototype(_ prototype: JSHostInterface) {
        prototype.accessor(
            "open",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .boolean(try wrappedElement(receiver, as: .webHTMLDialogElement)["open"] != nil)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let dialog = try wrappedElement(receiver, as: .webHTMLDialogElement)
                if value.isTruthy {
                    changeAttribute(QualifiedName("open"), on: dialog, to: "")
                } else {
                    changeAttribute(QualifiedName("open"), on: dialog, to: nil)
                }
            }
        )
        prototype.accessor(
            "returnValue",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let dialog = try wrappedElement(receiver, as: .webHTMLDialogElement)
                return .domString(dialog.dialogReturnValue)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let dialog = try wrappedElement(receiver, as: .webHTMLDialogElement)
                dialog.dialogReturnValue = try context.domString(value)
            }
        )
        prototype.accessor(
            "closedBy",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let dialog = try wrappedElement(receiver, as: .webHTMLDialogElement)
                return .string(dialog.dialogClosedBy)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let dialog = try wrappedElement(receiver, as: .webHTMLDialogElement)
                changeAttribute(QualifiedName("closedby"), on: dialog, to: try context.domString(value))
            }
        )
        prototype.method("show", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let dialog = try wrappedElement(receiver, as: .webHTMLDialogElement)
            guard dialog["open"] == nil else { return .undefined }
            let root = dialog.root(composed: true)
            if root === document {
                dialog.setDialogPreviouslyFocused(focus.focused)
            } else if let page = activeFramePage(for: root) {
                dialog.setDialogPreviouslyFocused(page.interaction.focus.focused)
            }
            changeAttribute(QualifiedName("open"), on: dialog, to: "")
            needsLayout = true
            if root === document {
                focus.focusDialog(dialog)
            } else if let page = activeFramePage(for: root) {
                page.scripts?.needsLayout = true
                page.interaction.focus.focusDialog(dialog)
            }
            return .undefined
        }
        prototype.method("showModal", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let dialog = try wrappedElement(receiver, as: .webHTMLDialogElement)
            if dialog["open"] != nil {
                if dialog.isModalDialog { return .undefined }
                throw JSHostException(
                    "InvalidStateError",
                    "Dialog is already open as a non-modal dialog"
                )
            }
            let root = dialog.root(composed: true)
            guard root.tag == "#document" else {
                throw JSHostException("InvalidStateError", "Dialog is not connected")
            }
            guard isActiveDocument(root) else {
                throw JSHostException("InvalidStateError", "Dialog document is not active")
            }
            if root === document {
                dialog.setDialogPreviouslyFocused(focus.focused)
            } else if let page = activeFramePage(for: root) {
                dialog.setDialogPreviouslyFocused(page.interaction.focus.focused)
            }
            changeAttribute(QualifiedName("open"), on: dialog, to: "")
            dialog.setModalDialog(true)
            needsLayout = true
            if root === document {
                focus.focusDialog(dialog)
            } else if let page = activeFramePage(for: root) {
                page.scripts?.needsLayout = true
                page.interaction.focus.focusDialog(dialog)
            }
            return .undefined
        }
        prototype.method("close", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let dialog = try wrappedElement(receiver, as: .webHTMLDialogElement)
            let returnValue = try optionalDialogReturnValue(from: arguments)
            closeDialog(dialog, returnValue: returnValue)
            return .undefined
        }
        prototype.method("requestClose", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let dialog = try wrappedElement(receiver, as: .webHTMLDialogElement)
            let returnValue = try optionalDialogReturnValue(from: arguments)
            try requestCloseDialog(dialog, returnValue: returnValue)
            return .undefined
        }
    }

    private func isActiveDocument(_ root: Node) -> Bool {
        if root === document { return !windowDocument.window.isClosed }
        return activeFramePage(for: root) != nil
    }

    private func activeFramePage(for root: Node) -> Page? {
        guard root !== document, let page = frames?.owner(of: root),
            frames?.resolve(page.windowDocument) === page
        else { return nil }
        return page
    }

    private func optionalDialogReturnValue(from arguments: [JSValue]) throws -> DOMString? {
        guard let first = arguments.first else { return nil }
        if case .undefined = first { return nil }
        return try context.domString(first)
    }

    func requestCloseDialog(_ dialog: Node, returnValue: DOMString?) throws {
        try performDialogRequestClose(dialog) {
            closeDialog(dialog, returnValue: returnValue)
        }
    }

    func closeDialog(_ dialog: Node, returnValue: DOMString?) {
        performDialogClose(
            dialog,
            returnValue: returnValue,
            removeOpenAttribute: { changeAttribute(QualifiedName("open"), on: $0, to: nil) },
            restoreFocus: { dialog, previous in
                let root = dialog.root(composed: true)
                if root === document {
                    focus.restoreFocusAfterClosingDialog(dialog, previouslyFocused: previous)
                } else if let page = activeFramePage(for: root) {
                    page.scripts?.needsLayout = true
                    page.interaction.focus.restoreFocusAfterClosingDialog(dialog, previouslyFocused: previous)
                }
            },
            markLayoutDirty: { needsLayout = true },
            dispatchClose: { dispatch in
                timers.queueTask(for: document) { [weak self] _ in
                    guard let self else { return }
                    do {
                        try dispatch()
                    } catch {
                        self.reportException(error)
                    }
                }
            }
        )
    }
}

func performDialogRequestClose(_ dialog: Node, close: () -> Void) throws {
    guard dialog.isHTMLDialog, dialog["open"] != nil else { return }
    let cancelEvent = DOMEvent(type: "cancel", bubbles: false, cancelable: true)
    guard try dialog.dispatchEvent(cancelEvent), dialog["open"] != nil else { return }
    close()
}

func performDialogClose(
    _ dialog: Node,
    returnValue: DOMString?,
    removeOpenAttribute: (Node) -> Void,
    restoreFocus: (Node, Node?) -> Void,
    markLayoutDirty: () -> Void,
    dispatchClose: (@escaping () throws -> Void) -> Void
) {
    guard dialog.isHTMLDialog, dialog["open"] != nil else { return }
    let previous = dialog.takeDialogPreviouslyFocused()
    // Removing `open` via `Node.updateAttribute` also clears modal state.
    removeOpenAttribute(dialog)
    if let returnValue { dialog.dialogReturnValue = returnValue }
    restoreFocus(dialog, previous)
    markLayoutDirty()
    dispatchClose {
        _ = try dialog.dispatchEvent(DOMEvent(type: "close", bubbles: false, cancelable: false))
    }
}
