/// A form value supplied by script. The binding layer owns its representation,
/// because an entry can contain files.
package protocol CustomFormValue {}

/// HTML §4.13. State that an autonomous custom element keeps through its
/// definition and its ElementInternals.
package final class CustomElementState {
    package var isFormAssociated = false
    package var hasInternals = false
    /// A shadow root that script attached before the upgrade stays private.
    package var hidesShadowRoot = false
    package var formValue: (any CustomFormValue)?
    package fileprivate(set) var failures: ConstraintFailures = []
    package fileprivate(set) var validationMessage: DOMString = ""
    package fileprivate(set) weak var validationAnchor: Node?
    package fileprivate(set) var states = CustomStates()
    package var ariaDefaults: [String: DOMString] = [:]
    fileprivate var ariaElementDefaults: [String: [WeakNode]] = [:]
}

/// The ordered set behind CustomStateSet. Entry numbers only grow, so an
/// iterator can resume after its last entry whatever was deleted meanwhile.
package struct CustomStates {
    private var entries: [(number: UInt64, name: DOMString)] = []
    private var numbers: [DOMString: UInt64] = [:]
    private var nextNumber: UInt64 = 1

    package var count: Int { entries.count }
    package func contains(_ name: DOMString) -> Bool { numbers[name] != nil }

    package func next(after number: UInt64) -> (number: UInt64, name: DOMString)? {
        var range = entries.startIndex..<entries.endIndex
        while !range.isEmpty {
            let middle = range.lowerBound + range.count / 2
            if entries[middle].number > number {
                range = range.lowerBound..<middle
            } else {
                range = (middle + 1)..<range.upperBound
            }
        }
        return entries.indices.contains(range.lowerBound) ? entries[range.lowerBound] : nil
    }

    fileprivate mutating func insert(_ name: DOMString) -> Bool {
        guard numbers[name] == nil else { return false }
        numbers[name] = nextNumber
        entries.append((nextNumber, name))
        nextNumber += 1
        return true
    }

    fileprivate mutating func remove(_ name: DOMString) -> Bool {
        guard let number = numbers.removeValue(forKey: name) else { return false }
        entries.removeAll { $0.number == number }
        return true
    }

    fileprivate mutating func removeAll() -> Bool {
        guard !entries.isEmpty else { return false }
        entries = []
        numbers = [:]
        return true
    }
}

extension Node {
    /// The state of an element that has or needs some, creating it on first use.
    package func requireCustomElementState() -> CustomElementState {
        if let customElementState { return customElementState }
        let state = CustomElementState()
        customElementState = state
        return state
    }

    package var isFormAssociatedCustomElement: Bool { customElementState?.isFormAssociated == true }

    package func setCustomValidity(_ failures: ConstraintFailures, message: DOMString, anchor: Node?) {
        let state = requireCustomElementState()
        state.failures = failures
        state.validationMessage = message
        state.validationAnchor = anchor
        formControlStateChanged()
    }

    package var customStates: CustomStates { customElementState?.states ?? CustomStates() }

    package func addCustomState(_ name: DOMString) { changeCustomStates { $0.insert(name) } }

    package func removeCustomState(_ name: DOMString) -> Bool { changeCustomStates { $0.remove(name) } }

    package func removeAllCustomStates() { changeCustomStates { $0.removeAll() } }

    @discardableResult
    private func changeCustomStates(_ change: (inout CustomStates) -> Bool) -> Bool {
        guard change(&requireCustomElementState().states) else { return false }
        formControlStateChanged()
        return true
    }

    package func setDefaultReferences(_ elements: [Node]?, for attribute: String) {
        requireCustomElementState().ariaElementDefaults[attribute] = elements?.map(WeakNode.init)
    }

    package func defaultReferences(for attribute: String) -> [Node]? {
        customElementState?.ariaElementDefaults[attribute]?.compactMap(\.node).filter(isInReferenceScope)
    }
}
