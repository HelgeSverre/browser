/// What only few objects hold. An object gets this record when the first such value is set, so any
/// other object pays for a single reference.
///
/// The record is private to its object, which reports what the record holds as its own references.
final class JSObjectExtra {
    var hostProperties: JSObject.HostProperties?
    var hostState: AnyObject?
    var primitive: JSValue?
    var dateValue: Double?
    /// The values of `JSHostSlot` and the attributes of host exceptions, which scripts cannot reach
    /// through a private name.
    var hostSlots: [JSPrivateName: JSValue] = [:]
    var privateElements: [JSPrivateName: JSProperty] = [:]
    var parameterScope: JSScope?
    var mappedParameters: [Int: String] = [:]
    var homeObject: JSObject?
    /// The value of a lazy `name` property, if it is not the name in the source text.
    var functionName: JSString?
    var nativeError: JSObject.NativeError?

    /// Whether releasing the record can release no script value.
    var holdsNoReferences: Bool {
        if case .object = primitive { return false }
        return hostProperties == nil && hostState == nil && hostSlots.isEmpty && privateElements.isEmpty
            && parameterScope == nil && homeObject == nil
    }

    /// The record of an object that gives up its references: the class of an error and the time of a
    /// date stay.
    var withoutReferences: JSObjectExtra? {
        if holdsNoReferences { return self }
        guard dateValue != nil || nativeError != nil else { return nil }
        let kept = JSObjectExtra()
        kept.dateValue = dateValue
        kept.nativeError = nativeError
        return kept
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(homeObject)
        graph.visit(parameterScope)
        graph.visit(primitive)
        if !hostSlots.isEmpty {
            hostSlots.claimStorage()
            for value in hostSlots.values { graph.visit(value) }
        }
        if !privateElements.isEmpty {
            privateElements.claimStorage()
            for property in privateElements.values { graph.visit(property) }
        }
        if let hostState, let record = hostState as? any JSReferenceHolder { graph.visit(record: record) }
    }
}

/// The values in the extra record. Reading one, or clearing one that is not set, creates no record.
extension JSObject {
    var hostProperties: HostProperties? {
        @inline(__always) get { extra?.hostProperties }
        set {
            extra(toStore: newValue != nil)?.hostProperties = newValue
            refreshShapeID()
        }
    }

    /// Internal data for a native wrapper, independent of its mutable JavaScript prototype.
    package var hostState: AnyObject? {
        get { extra?.hostState }
        set { extra(toStore: newValue != nil)?.hostState = newValue }
    }

    /// The `[[BooleanData]]`, `[[NumberData]]` or `[[StringData]]` of a wrapper object.
    var primitive: JSValue? {
        get { extra?.primitive }
        set { extra(toStore: newValue != nil)?.primitive = newValue }
    }

    /// The time value of a `Date`.
    package internal(set) var dateValue: Double? {
        get { extra?.dateValue }
        set { extra(toStore: newValue != nil)?.dateValue = newValue }
    }

    /// Assigned by native constructors. A script can change both the prototype
    /// and the name of an error without changing its original class.
    var nativeError: NativeError? {
        get { extra?.nativeError }
        set { extra(toStore: newValue != nil)?.nativeError = newValue }
    }

    /// The `[[HomeObject]]` of a method, where its `super` references start their lookup. Set only for
    /// a function that `needsHomeObject`.
    var homeObject: JSObject? {
        get { extra?.homeObject }
        set { extra(toStore: newValue != nil)?.homeObject = newValue }
    }

    /// The function environment whose parameters a non-strict arguments object mirrors.
    var parameterScope: JSScope? {
        get { extra?.parameterScope }
        set { extra(toStore: newValue != nil)?.parameterScope = newValue }
    }

    /// Maps an index key of a non-strict arguments object to the parameter it mirrors.
    var mappedParameters: [Int: String] {
        _read {
            if let extra { yield extra.mappedParameters } else { yield Dictionary() }
        }
        _modify { yield &ensureExtra().mappedParameters }
    }

    /// Private fields, methods and accessors. Methods are data properties that are not writable.
    var privateElements: [JSPrivateName: JSProperty] {
        _read {
            if let extra { yield extra.privateElements } else { yield Dictionary() }
        }
        _modify { yield &ensureExtra().privateElements }
    }

    /// A value that the embedding application keeps for the object.
    func hostSlot(_ key: JSPrivateName) -> JSValue? { extra?.hostSlots[key] }

    func setHostSlot(_ key: JSPrivateName, _ value: JSValue?) {
        extra(toStore: value != nil)?.hostSlots[key] = value
    }

    /// The record to write a value to. Nil for a value that is absent, when there is no record either.
    @inline(__always)
    private func extra(toStore isPresent: Bool) -> JSObjectExtra? { isPresent ? ensureExtra() : extra }

    func ensureExtra() -> JSObjectExtra {
        if let extra { return extra }
        let created = JSObjectExtra()
        extra = created
        registerInRealm()
        return created
    }
}
