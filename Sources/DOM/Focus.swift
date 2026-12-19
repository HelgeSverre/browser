/// Live element state shared by selector matching and user input.
package struct UserActionState: OptionSet, Sendable {
    package let rawValue: UInt8

    package init(rawValue: UInt8) { self.rawValue = rawValue }

    package static let hover = Self(rawValue: 1 << 0)
    package static let active = Self(rawValue: 1 << 1)
    package static let focus = Self(rawValue: 1 << 2)
    package static let focusVisible = Self(rawValue: 1 << 3)
    package static let focusWithin = Self(rawValue: 1 << 4)
}

extension Node {
    /// Inclusive element ancestors in target-to-root order.
    package var elementAncestors: [Node] {
        elementAncestors(flattened: false)
    }

    package var flatTreeElementAncestors: [Node] {
        elementAncestors(flattened: true)
    }

    private func elementAncestors(flattened: Bool) -> [Node] {
        var path: [Node] = []
        var current: Node? = self
        while let node = current {
            if !node.tag.hasPrefix("#") { path.append(node) }
            current = flattened ? node.flatTreeParent : node.parent
        }
        return path
    }

    package var canReceiveInteraction: Bool {
        tag != "#text" && (self["tabindex"] != nil || naturallyFocusable)
    }

    package var naturallyFocusable: Bool {
        switch tag {
        case "a": return self["href"] != nil
        case "button", "input", "select", "textarea", "iframe": return true
        case "audio", "video": return self["controls"] != nil
        case "summary":
            return parent?.tag == "details" && parent?.children.first(where: { $0.tag == "summary" }) === self
        default:
            guard let editable = self["contenteditable"]?.lowercased() else { return false }
            return ["", "true", "plaintext-only"].contains(editable)
        }
    }

    /// HTML's integer parser consumes a signed decimal prefix after ASCII whitespace.
    package var parsedTabIndex: Int? {
        guard let raw = self["tabindex"] else { return nil }
        var input = raw.utf8.drop(while: { [9, 10, 12, 13, 32].contains($0) })
        let sign = input.first == 45 ? -1 : 1
        if input.first == 43 || input.first == 45 { input = input.dropFirst() }
        guard let first = input.first, (48...57).contains(first) else { return nil }
        var value = 0
        for digit in input {
            guard (48...57).contains(digit) else { break }
            value = min(Int(Int32.max), value * 10 + Int(digit - 48))
        }
        return sign * value
    }

    package var isDisabledFormControl: Bool {
        guard ["button", "input", "select", "textarea"].contains(tag) else { return false }
        if self["disabled"] != nil { return true }
        var child = self
        while let parent = child.parent {
            if parent.tag == "fieldset", parent["disabled"] != nil,
                parent.children.first(where: { $0.tag == "legend" }) !== child
            {
                return true
            }
            child = parent
        }
        return false
    }

    package var excludedFromInteraction: Bool {
        if tag == "input", self["type"]?.lowercased() == "hidden" { return true }
        if isDisabledFormControl { return true }
        if isBlockedByModalDialog { return true }
        var current: Node? = self
        var previous: Node?
        while let ancestor = current {
            if ancestor["inert"] != nil || ancestor["hidden"] != nil { return true }
            if ancestor !== self, ancestor.tag == "details", ancestor["open"] == nil,
                ancestor.children.first(where: { $0.tag == "summary" }) !== previous
            {
                return true
            }
            previous = ancestor
            current = ancestor.flatTreeParent
        }
        return false
    }
}
