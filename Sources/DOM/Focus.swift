/// Live element state shared by selector matching and user input. Selectors record the states
/// they depend on, so a change restyles only the elements whose matches can differ.
package struct UserActionState: OptionSet, Sendable {
    package let rawValue: UInt16

    package init(rawValue: UInt16) { self.rawValue = rawValue }

    package static let hover = Self(rawValue: 1 << 0)
    package static let active = Self(rawValue: 1 << 1)
    package static let focus = Self(rawValue: 1 << 2)
    package static let focusVisible = Self(rawValue: 1 << 3)
    package static let focusWithin = Self(rawValue: 1 << 4)
    /// The user committed a change to a control or tried to submit it.
    package static let interacted = Self(rawValue: 1 << 6)
    package static let pickerOpen = Self(rawValue: 1 << 7)
    /// Only a dependency: the text of a field lives in its value.
    package static let controlValue = Self(rawValue: 1 << 8)
    /// Only a dependency: the document holds its target element.
    package static let target = Self(rawValue: 1 << 9)
    /// The user edited a field and has not committed the edit. No selector depends on it.
    package static let edited = Self(rawValue: 1 << 10)
    /// Only a dependency: playback and audio state live on HTML media elements.
    package static let mediaState = Self(rawValue: 1 << 11)
}

/// Playback and audio pseudo-class state mirrored from HTML media elements.
package struct MediaPlaybackPseudoState: OptionSet, Sendable {
    package let rawValue: UInt8

    package init(rawValue: UInt8) { self.rawValue = rawValue }

    package static let playing = Self(rawValue: 1 << 0)
    package static let paused = Self(rawValue: 1 << 1)
    package static let seeking = Self(rawValue: 1 << 2)
    package static let buffering = Self(rawValue: 1 << 3)
    package static let stalled = Self(rawValue: 1 << 4)
    package static let muted = Self(rawValue: 1 << 5)
    package static let volumeLocked = Self(rawValue: 1 << 6)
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
            if namespace == .html, isElement, nodeDocument?.designMode == true { return true }
            guard let editable = self["contenteditable"]?.asciiLowercased else { return false }
            switch editable {
            case "", "true", "plaintext-only": return true
            default: return false
            }
        }
    }

    /// HTML's integer parser consumes a signed decimal prefix after ASCII whitespace.
    package var parsedTabIndex: Int? {
        htmlInteger("tabindex").flatMap { Int32(exactly: $0).map(Int.init) }
    }

    package var isDisabledFormControl: Bool {
        switch tag {
        case "button", "input", "select", "textarea": break
        default:
            if !isFormAssociatedCustomElement { return false }
        }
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
        if tag == "input", self["type"]?.asciiLowercased == "hidden" { return true }
        if isDisabledFormControl { return true }
        if isBlockedByModalDialog { return true }
        var current: Node? = self
        var previous: Node?
        while let ancestor = current {
            if ancestor["inert"] != nil { return true }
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
