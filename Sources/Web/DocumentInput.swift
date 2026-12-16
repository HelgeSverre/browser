import DOM

/// Only identities and input data cross the window/document actor boundary.
package struct DocumentInput: Sendable {
    package enum PointerPhase: Sendable {
        case move, boundary, down, up, cancel
    }

    package enum Action: Sendable {
        case pointer(PointerPhase, target: ObjectIdentifier?, focus: ObjectIdentifier?, mouse: MouseEventDetails)
        case focus(ObjectIdentifier?)
        case key(KeyboardEventDetails, down: Bool)
    }

    let documentID: ObjectIdentifier
    package let action: Action

    package init(documentID: ObjectIdentifier, action: Action) {
        self.documentID = documentID
        self.action = action
    }
}

/// Owns the pointer paths, including the original press while dragging. A
/// snapshot of each path lets us clear state even after a script moves a node.
final class DocumentInteraction {
    private let document: Node
    let focus: DocumentFocus
    private var elements: [ObjectIdentifier: Node]?
    private var hovered: [Node] = []
    private var press: (path: [Node], button: Int)?
    private var keyboardPress: Node?
    private var pendingChanges: UserActionState = []

    init(document: Node) {
        self.document = document
        focus = DocumentFocus(document: document)
        focus.didChange = { [weak self] in self?.focusDidChange() }
    }

    struct Result {
        var changes: UserActionState = []
        var link: (href: String, target: String?)?
        var canceled = false
        var handledKeyboardActivation = false
    }

    private func element(_ id: ObjectIdentifier?) -> Node? {
        guard let id else { return nil }
        if elements == nil {
            elements = document.descendants.reduce(into: [:]) { nodes, node in
                if !node.tag.hasPrefix("#") { nodes[ObjectIdentifier(node)] = node }
            }
        }
        return elements?[id]
    }

    func reconcile() {
        elements = nil
        focus.reconcile()
        if let node = hovered.first {
            let path = node.elementAncestors
            let current = path.last?.parent === document ? path : []
            set(.hover, from: hovered, to: current)
            hovered = current
        }
        if let press, press.path.first?.elementAncestors.last?.parent !== document { releasePress() }
        focusDidChange()
    }

    func handle(_ action: DocumentInput.Action) throws -> Result {
        var result = Result()
        switch action {
        case .focus(let id):
            releaseKeyboardPress(into: &result)
            if let id {
                focus.keyboardDidPress()
                if let target = element(id) { focus.focus(target, visible: true) }
            } else {
                focus.focus(nil, visible: false)
            }
        case .key(let details, let down):
            if down, !details.modifiers.metaKey, !details.modifiers.ctrlKey, !details.modifiers.altKey {
                focus.keyboardDidPress()
            }
            let focused = focus.focused
            let target = focused ?? focus.activeElement ?? document
            let event = DOMEvent(type: down ? "keydown" : "keyup", bubbles: true, cancelable: true)
            event.keyboard = details
            result.canceled = try !target.dispatchEvent(event)
            let pressed = keyboardPress
            if !down, details.code == "Space" { releaseKeyboardPress(into: &result) }
            guard !result.canceled else { break }
            try activateFromKeyboard(details, down: down, target: focused, pressed: pressed, into: &result)
        case let .pointer(phase, id, focusID, mouse):
            let target = element(id)
            let path = target?.elementAncestors ?? []
            if !hovered.elementsEqual(path, by: { $0 === $1 }) {
                try transition(to: path, mouse: mouse)
                result.changes.insert(.hover)
            }
            switch phase {
            case .move:
                if let target { try send("mousemove", to: target, mouse: mouse) }
            case .boundary:
                break
            case .down:
                releaseKeyboardPress(into: &result)
                releasePress()
                press = (path, mouse.button)
                if mouse.button == 0 {
                    set(.active, from: [], to: path)
                    result.changes.insert(.active)
                }
                let allowed = try target.map { try send("mousedown", to: $0, mouse: mouse) } ?? true
                if allowed, mouse.button == 0 {
                    focus.focusFromPointer(element(focusID))
                }
            case .up:
                let original = press
                releasePress()
                if original?.button == 0 { result.changes.insert(.active) }
                guard let target else { break }
                try send("mouseup", to: target, mouse: mouse)
                // When down and up hit different descendants, click their
                // nearest common inclusive ancestor, never an unrelated link.
                if let original, original.button == mouse.button,
                   let common = commonAncestor(of: original.path, and: path),
                   !common.excludedFromInteraction, common.elementAncestors.last?.parent === document {
                    result.link = try activate(common, mouse: mouse)
                }
            case .cancel:
                if press?.button == 0 { result.changes.insert(.active) }
                releasePress()
            }
        }
        result.changes.formUnion(takePendingChanges())
        return result
    }

    func takePendingChanges() -> UserActionState {
        defer { pendingChanges = [] }
        return pendingChanges
    }

    private func activate(_ node: Node, mouse: MouseEventDetails) throws -> (href: String, target: String?)? {
        let link = node.elementAncestors.first { $0.tag == "a" && $0["href"] != nil }
        guard try send(mouse.button == 0 ? "click" : "auxclick", to: node, mouse: mouse),
              let link, let href = link["href"], !link.excludedFromInteraction,
              link.elementAncestors.last?.parent === document else { return nil }
        return (href, link["target"])
    }

    private func releasePress() {
        if let press, press.button == 0 { set(.active, from: press.path, to: []) }
        press = nil
    }

    private func releaseKeyboardPress(into result: inout Result) {
        guard let keyboardPress else { return }
        set(.active, from: keyboardPress.elementAncestors, to: [])
        self.keyboardPress = nil
        result.changes.insert(.active)
    }

    private func focusDidChange() {
        guard let keyboardPress, focus.focused !== keyboardPress else { return }
        set(.active, from: keyboardPress.elementAncestors, to: [])
        self.keyboardPress = nil
        pendingChanges.insert(.active)
    }

    private func activateFromKeyboard(
        _ details: KeyboardEventDetails, down: Bool, target: Node?, pressed: Node?, into result: inout Result
    ) throws {
        guard !details.modifiers.metaKey, !details.modifiers.ctrlKey, !details.modifiers.altKey else { return }
        switch details.code {
        case "Enter", "NumpadEnter":
            guard down, !details.isRepeat, let target, focus.focused === target,
                  keyboardActivation(for: target, key: .enter) != nil
            else { return }
            result.handledKeyboardActivation = true
            result.link = try activate(target, mouse: keyboardMouse(for: details))
        case "Space":
            if down {
                guard !details.isRepeat, let target, focus.focused === target,
                      keyboardActivation(for: target, key: .space) != nil
                else { return }
                result.handledKeyboardActivation = true
                keyboardPress = target
                set(.active, from: [], to: target.elementAncestors)
                result.changes.insert(.active)
            } else if let target, pressed === target, focus.focused === target,
                      keyboardActivation(for: target, key: .space) != nil {
                result.handledKeyboardActivation = true
                result.link = try activate(target, mouse: keyboardMouse(for: details))
            }
        default:
            return
        }
    }

    private func keyboardMouse(for details: KeyboardEventDetails) -> MouseEventDetails {
        var mouse = MouseEventDetails()
        mouse.modifiers = details.modifiers
        return mouse
    }

    private enum KeyboardActivation: Equatable { case enter, space }

    private func keyboardActivation(for node: Node, key: KeyboardActivation) -> KeyboardActivation? {
        guard !node.excludedFromInteraction, node.elementAncestors.last?.parent === document else { return nil }
        switch node.tag {
        case "a": return node["href"] == nil || key != .enter ? nil : key
        case "button": return key
        case "input":
            switch node["type"]?.lowercased() ?? "text" {
            case "button", "submit", "reset", "image": return key
            case "checkbox", "radio": return key == .space ? key : nil
            default: return nil
            }
        default: return nil
        }
    }

    private func set(_ state: UserActionState, from old: [Node], to new: [Node]) {
        for node in old { node.userActionState.remove(state) }
        for node in new { node.userActionState.insert(state) }
    }

    private func commonAncestor(of old: [Node], and new: [Node]) -> Node? {
        var common: Node?
        for (a, b) in zip(old.reversed(), new.reversed()) {
            guard a === b else { break }
            common = a
        }
        return common
    }

    private func transition(to path: [Node], mouse: MouseEventDetails) throws {
        let previous = hovered
        let common = commonAncestor(of: previous, and: path)
        hovered = path
        set(.hover, from: previous, to: path)
        var boundary = mouse
        boundary.detail = 0
        boundary.button = 0
        if let old = previous.first {
            try send("mouseout", to: old, mouse: boundary, related: path.first)
            for node in previous.prefix(while: { $0 !== common }) {
                try send("mouseleave", to: node, mouse: boundary, related: path.first, bubbles: false)
            }
        }
        if let new = path.first {
            try send("mouseover", to: new, mouse: boundary, related: previous.first)
            for node in path.prefix(while: { $0 !== common }).reversed() {
                try send("mouseenter", to: node, mouse: boundary, related: previous.first, bubbles: false)
            }
        }
    }

    @discardableResult
    private func send(
        _ type: String, to target: Node, mouse: MouseEventDetails,
        related: Node? = nil, bubbles: Bool = true
    ) throws -> Bool {
        let event = DOMEvent(type: type, bubbles: bubbles, cancelable: bubbles)
        event.mouse = mouse
        event.relatedTarget = related
        return try target.dispatchEvent(event)
    }
}
