/// DOM attributes retain their insertion order when a value is replaced.
package struct AttributeList {
    package private(set) var names: [String]
    private(set) var values: [String: String]

    package init(_ values: [String: String] = [:]) {
        self.values = values
        names = values.keys.sorted()
    }

    package subscript(name: String) -> String? {
        get { values[name] }
        set {
            if let newValue {
                if values.updateValue(newValue, forKey: name) == nil { names.append(name) }
            } else if values.removeValue(forKey: name) != nil {
                names.removeAll { $0 == name }
            }
        }
    }

    package mutating func mergeMissing(_ other: Self) {
        for name in other.names where values[name] == nil { self[name] = other[name] }
    }

    mutating func replace(with newValues: [String: String]) {
        names.removeAll { newValues[$0] == nil }
        names.append(contentsOf: newValues.keys.filter { values[$0] == nil }.sorted())
        values = newValues
    }
}
