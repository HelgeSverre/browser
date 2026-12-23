import DOM
import JavaScript

/// HTML §6.12. The popover members of HTMLElement and of the buttons that
/// control a popover. Node owns the behavior, which also works without scripts.
extension ScriptBridge {
    func installPopover(on interface: JSHostInterface) {
        interface.accessor(
            "popover",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let kind = try wrappedElement(receiver, as: .webHTMLElement).popoverKind
                return kind.map { .string($0.rawValue) } ?? .null
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: .webHTMLElement)
                let text: DOMString?
                switch value {
                case .null, .undefined: text = nil
                default: text = try context.domString(value)
                }
                changeAttribute(QualifiedName("popover"), on: node, to: text)
            }
        )
        interface.method("showPopover", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try wrappedElement(receiver, as: .webHTMLElement)
            try showPopover(node, source: popoverSource(arguments.first ?? .undefined))
            return .undefined
        }
        interface.method("hidePopover", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let node = try wrappedElement(receiver, as: .webHTMLElement)
            try requirePopover(node)
            node.hidePopover()
            needsLayout = true
            return .undefined
        }
        interface.method("togglePopover", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let node = try wrappedElement(receiver, as: .webHTMLElement)
            var force: Bool?
            var source: Node?
            switch arguments.first ?? .undefined {
            case .undefined, .null: break
            case .object(let options):
                let value = try context.property("force", of: .object(options))
                if case .undefined = value {} else { force = value.isTruthy }
                source = try popoverSource(.object(options))
            case let value: force = value.isTruthy
            }
            if node.isPopoverOpen, force != true {
                node.hidePopover(source: source)
                needsLayout = true
            } else if !node.isPopoverOpen, force != false {
                try showPopover(node, source: source)
            } else {
                try requirePopover(node)
            }
            return .boolean(node.isPopoverOpen)
        }
    }

    private func popoverSource(_ options: JSValue) throws -> Node? {
        switch options {
        case .undefined, .null: return nil
        case .object:
            let source = try context.property("source", of: options)
            if case .undefined = source { return nil }
            return try wrappedElement(source, as: .webHTMLElement)
        default: throw JSError.type("Expected a popover options dictionary")
        }
    }

    private func requirePopover(_ node: Node) throws {
        guard node.popoverKind != nil else {
            throw JSHostException("NotSupportedError", "The element is not a popover")
        }
    }

    private func showPopover(_ node: Node, source: Node?) throws {
        needsLayout = true
        do {
            try node.showPopover(source: source)
        } catch {
            switch error {
            case .notSupported(let message): throw JSHostException("NotSupportedError", message)
            case .invalidState(let message): throw JSHostException("InvalidStateError", message)
            }
        }
    }

    func installPopoverTarget(on interface: JSHostInterface, kind: WebInterface) {
        reflectReference("popoverTargetElement", attribute: "popovertarget", on: interface, kind: kind)
        reflectKeywords(
            "popoverTargetAction",
            ["toggle", "show", "hide"],
            missing: "toggle",
            on: interface,
            kind: kind
        )
    }

    func installCommandButton(_ interface: JSHostInterface) {
        let kind = WebInterface.webHTMLButtonElement
        reflectReference("commandForElement", attribute: "commandfor", on: interface, kind: kind)
        interface.accessor(
            "command",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .domString(try wrappedElement(receiver, as: kind).buttonCommand)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let button = try wrappedElement(receiver, as: kind)
                changeAttribute(QualifiedName("command"), on: button, to: try context.domString(value))
            }
        )
    }

    private func reflectReference(
        _ name: String,
        attribute: String,
        on interface: JSHostInterface,
        kind: WebInterface
    ) {
        interface.accessor(
            name,
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return wrap(try wrappedElement(receiver, as: kind).referencedElement(attribute))
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                changeReferences(
                    QualifiedName(attribute),
                    on: node,
                    to: try nullableElement(value).map { [$0] }
                )
            }
        )
    }

    /// HTML's toggle task trackers. Several changes in one turn produce one
    /// event, which reports the state before the first change.
    func queueToggleEvent(on node: Node, kind: ToggleKind, details: ToggleEventDetails) {
        needsLayout = true
        let key = PendingToggle.Key(node: ObjectIdentifier(node), kind: kind)
        var details = details
        if let earlier = pendingToggles[key] { details.oldState = earlier.details.oldState }
        let pending = PendingToggle(node: node, details: details)
        pendingToggles[key] = pending
        timers.queueTask(for: document) { [weak self] _ in
            // A later change replaced this task.
            guard let self, pendingToggles[key] === pending else { return }
            pendingToggles[key] = nil
            let event = DOMEvent(type: "toggle")
            event.toggle = pending.details
            do {
                try pending.node.dispatchEvent(event)
            } catch {
                reportException(error)
            }
        }
    }
}

final class PendingToggle {
    struct Key: Hashable {
        let node: ObjectIdentifier
        let kind: ToggleKind
    }

    let node: Node
    let details: ToggleEventDetails

    init(node: Node, details: ToggleEventDetails) {
        self.node = node
        self.details = details
    }
}
