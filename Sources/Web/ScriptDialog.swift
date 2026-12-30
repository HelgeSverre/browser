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
            showDialog(dialog, modal: false)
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
            guard !dialog.isPopoverOpen else {
                throw JSHostException("InvalidStateError", "Dialog is already open as a popover")
            }
            showDialog(dialog, modal: true)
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

    func showDialog(_ dialog: Node, modal: Bool, source: Node? = nil) {
        let root = dialog.root(composed: true)
        let page = activeFramePage(for: root)
        performDialogShow(
            dialog,
            modal: modal,
            source: source,
            focus: root === document ? focus : page?.interaction.focus,
            setOpenAttribute: {
                changeAttribute(QualifiedName("open"), on: $0, to: "")
                needsLayout = true
                page?.scripts?.needsLayout = true
            },
            flushModalStyle: { node in
                if let page { _ = page.computedStyle(for: node) } else { _ = computedStyle(node, nil) }
            }
        )
    }

    func requestCloseDialog(_ dialog: Node, returnValue: DOMString?, source: Node? = nil) throws {
        try performDialogRequestClose(dialog) {
            closeDialog(dialog, returnValue: returnValue, source: source)
        }
    }

    func closeDialog(_ dialog: Node, returnValue: DOMString?, source: Node? = nil) {
        performDialogClose(
            dialog,
            returnValue: returnValue,
            source: source,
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

/// HTML §4.11.4. The common steps of show() and showModal(), after their checks.
func performDialogShow(
    _ dialog: Node,
    modal: Bool,
    source: Node?,
    focus: DocumentFocus?,
    setOpenAttribute: (Node) -> Void,
    flushModalStyle: (Node) -> Void
) {
    guard dialog.sendBeforeToggle(opening: true, source: source), dialog["open"] == nil else { return }
    // The listener may have removed the dialog or shown it as a popover.
    if modal, dialog.isPopoverOpen || dialog.root(composed: true).tag != "#document" { return }
    dialog.nodeDocument?.queueToggleEvent?(
        dialog,
        .dialog,
        ToggleEventDetails(oldState: "closed", newState: "open", source: source)
    )
    dialog.setDialogPreviouslyFocused(focus?.focused)
    setOpenAttribute(dialog)
    if modal { dialog.setModalDialog(true) }
    dialog.closePopoversForDialog()
    // Modal focusing establishes a before-change style even if there is
    // no focusable descendant and script immediately calls close().
    if modal { flushModalStyle(dialog) }
    focus?.focusDialog(dialog)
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
    source: Node?,
    removeOpenAttribute: (Node) -> Void,
    restoreFocus: (Node, Node?) -> Void,
    markLayoutDirty: () -> Void,
    dispatchClose: (@escaping () throws -> Void) -> Void
) {
    guard dialog.isHTMLDialog, dialog["open"] != nil else { return }
    dialog.sendBeforeToggle(opening: false, source: source)
    guard dialog["open"] != nil else { return }
    dialog.nodeDocument?.queueToggleEvent?(
        dialog,
        .dialog,
        ToggleEventDetails(oldState: "open", newState: "closed", source: source)
    )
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

extension Page {
    /// HTML §4.10.6. The built-in dialog commands of a button.
    func performDialogCommand(_ command: ButtonCommand, on dialog: Node, button: Node) {
        let value = button.attributeList[dom: QualifiedName("value")]
        switch command {
        case .showModal:
            guard dialog["open"] == nil, !dialog.isPopoverOpen else { return }
            if let scripts {
                scripts.showDialog(dialog, modal: true, source: button)
                return
            }
            performDialogShow(
                dialog,
                modal: true,
                source: button,
                focus: interaction.focus,
                setOpenAttribute: { $0.setAttribute("open", value: "") },
                flushModalStyle: { _ = computedStyle(for: $0) }
            )
        case .close: closeDialog(dialog, returnValue: value, source: button)
        case .requestClose: try? requestCloseDialog(dialog, returnValue: value, source: button)
        case .togglePopover, .showPopover, .hidePopover: break
        }
    }
}
