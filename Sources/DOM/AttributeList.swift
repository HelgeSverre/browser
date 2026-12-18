/// A qualified name includes the original prefix. Attribute identity uses
/// only the namespace and local name, even when prefixes differ.
package struct QualifiedName: Hashable {
    package static let xml = "http://www.w3.org/XML/1998/namespace"
    package static let xmlns = "http://www.w3.org/2000/xmlns/"
    package static let xlink = "http://www.w3.org/1999/xlink"

    package let localName: String
    package let namespace: String?
    package let prefix: String?

    package init(_ localName: String, namespace: String? = nil, prefix: String? = nil) {
        self.localName = localName
        self.namespace = namespace == "" ? nil : namespace
        self.prefix = prefix
    }

    package var qualified: String { prefix.map { $0 + ":" + localName } ?? localName }
}

/// The ordered entries own the values. Index the common null namespace
/// separately so HTML reflection never falls through to a foreign attribute.
package struct AttributeList {
    package struct Entry {
        package let name: QualifiedName
        package let domValue: DOMString
        package var value: String { domValue.text }
    }

    package private(set) var entries: [Entry] = []
    /// CSP checks the parse error even though only the first attribute survives.
    package var hadDuplicateAttribute = false
    private var indices: [String: Int] = [:]

    package init(_ values: [String: String] = [:]) {
        for name in values.keys.sorted() { self[name] = values[name] }
    }

    package var names: [String] { entries.map { $0.name.qualified } }
    var values: [String: String] { indices.mapValues { entries[$0].value } }

    package subscript(name: String) -> String? {
        get { indices[name].map { entries[$0].value } }
        set { self[QualifiedName(name)] = newValue }
    }

    private func index(of name: QualifiedName) -> Int? {
        guard let namespace = name.namespace else { return indices[name.localName] }
        return entries.firstIndex {
            $0.name.namespace == namespace && $0.name.localName == name.localName
        }
    }

    package func entry(named name: QualifiedName) -> Entry? {
        index(of: name).map { entries[$0] }
    }

    package func first(qualified name: String) -> Entry? {
        if indices.count == entries.count { return indices[name].map { entries[$0] } }
        return entries.first { $0.name.qualified == name }
    }

    package subscript(name: QualifiedName) -> String? {
        get { entry(named: name)?.value }
        set { self[dom: name] = newValue.map(DOMString.unicode) }
    }

    package subscript(dom name: QualifiedName) -> DOMString? {
        get { entry(named: name)?.domValue }
        set {
            let index = index(of: name)
            if let newValue {
                let entry = Entry(name: name, domValue: newValue)
                if let index {
                    entries[index] = entry
                } else {
                    if name.namespace == nil { indices[name.localName] = entries.count }
                    entries.append(entry)
                }
            } else if let index {
                entries.remove(at: index)
                if name.namespace == nil { indices[name.localName] = nil }
                for i in index..<entries.count where entries[i].name.namespace == nil {
                    indices[entries[i].name.localName] = i
                }
            }
        }
    }

    package mutating func mergeMissing(_ other: Self) {
        for entry in other.entries where self[dom: entry.name] == nil {
            self[dom: entry.name] = entry.domValue
        }
    }

    mutating func replace(with newValues: [String: String]) {
        for key in indices.keys where newValues[key] == nil { self[key] = nil }
        for key in newValues.keys.sorted() { self[key] = newValues[key] }
    }
}
