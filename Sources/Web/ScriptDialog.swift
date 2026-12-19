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
            if dialog.root(composed: true) === document {
                dialog.setDialogPreviouslyFocused(focus.focused)
            }
            changeAttribute(QualifiedName("open"), on: dialog, to: "")
            needsLayout = true
            if dialog.root(composed: true) === document {
                focus.focusDialog(dialog)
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
            guard dialog.root(composed: true).tag == "#document" else {
                throw JSHostException("InvalidStateError", "Dialog is not connected")
            }
            if dialog.root(composed: true) === document {
                dialog.setDialogPreviouslyFocused(focus.focused)
            }
            changeAttribute(QualifiedName("open"), on: dialog, to: "")
            dialog.setModalDialog(true)
            needsLayout = true
            if dialog.root(composed: true) === document {
                focus.focusDialog(dialog)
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

    private func optionalDialogReturnValue(from arguments: [JSValue]) throws -> DOMString? {
        guard let first = arguments.first else { return nil }
        if case .undefined = first { return nil }
        return try context.domString(first)
    }

    func requestCloseDialog(_ dialog: Node, returnValue: DOMString?) throws {
        guard dialog.isHTMLDialog, dialog["open"] != nil else { return }
        let cancelEvent = DOMEvent(type: "cancel", bubbles: false, cancelable: true)
        guard try dialog.dispatchEvent(cancelEvent), dialog["open"] != nil else { return }
        closeDialog(dialog, returnValue: returnValue)
    }

    func closeDialog(_ dialog: Node, returnValue: DOMString?) {
        guard dialog.isHTMLDialog, dialog["open"] != nil else { return }
        let previous = dialog.takeDialogPreviouslyFocused()
        changeAttribute(QualifiedName("open"), on: dialog, to: nil)
        dialog.clearModalState()
        if let returnValue {
            dialog.dialogReturnValue = returnValue
        }
        if dialog.root(composed: true) === document {
            focus.restoreFocusAfterClosingDialog(dialog, previouslyFocused: previous)
        }
        needsLayout = true
        timers.queueTask(for: document) { [weak self, dialog] _ in
            guard let self else { return }
            do {
                try dialog.dispatchEvent(DOMEvent(type: "close", bubbles: false, cancelable: false))
            } catch {
                self.reportException(error)
            }
        }
    }
}
