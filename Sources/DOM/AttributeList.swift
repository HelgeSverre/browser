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
    // A lone attribute already has a known position. Allocate the index
    // only when a second entry arrives, including namespaced entries.
    private var indices: [String: Int] = [:]

    package init(_ values: [String: String] = [:]) {
        guard !values.isEmpty else { return }
        for name in values.keys.sorted() { self[name] = values[name] }
    }

    package var names: [String] { entries.map { $0.name.qualified } }
    var values: [String: String] {
        if entries.count == 1, entries[0].name.namespace == nil {
            return [entries[0].name.localName: entries[0].value]
        }
        return indices.mapValues { entries[$0].value }
    }

    private func unqualifiedIndex(_ name: String) -> Int? {
        guard entries.count > 1 else {
            guard let first = entries.first, first.name.namespace == nil, first.name.localName == name
            else { return nil }
            return 0
        }
        return indices[name]
    }

    package subscript(name: String) -> String? {
        get { unqualifiedIndex(name).map { entries[$0].value } }
        set { self[QualifiedName(name)] = newValue }
    }

    private func index(of name: QualifiedName) -> Int? {
        guard let namespace = name.namespace else { return unqualifiedIndex(name.localName) }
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
        set { _ = update(dom: name, to: newValue) }
    }

    @discardableResult
    package mutating func update(dom name: QualifiedName, to newValue: DOMString?)
        -> (changed: Bool, oldValue: DOMString?)
    {
        let index = index(of: name)
        let oldValue = index.map { entries[$0].domValue }
        if let newValue {
            let entry = Entry(name: name, domValue: newValue)
            if let index {
                entries[index] = entry
            } else {
                if entries.count == 1, entries[0].name.namespace == nil {
                    indices[entries[0].name.localName] = 0
                }
                if !entries.isEmpty, name.namespace == nil { indices[name.localName] = entries.count }
                entries.append(entry)
            }
            return (true, oldValue)
        } else if let index {
            entries.remove(at: index)
            if entries.count < 2 {
                indices = [:]
                return (true, oldValue)
            }
            if name.namespace == nil { indices[name.localName] = nil }
            for i in index..<entries.count where entries[i].name.namespace == nil {
                indices[entries[i].name.localName] = i
            }
            return (true, oldValue)
        }
        return (false, nil)
    }

    package mutating func mergeMissing(_ other: Self) {
        for entry in other.entries where self[dom: entry.name] == nil {
            self[dom: entry.name] = entry.domValue
        }
    }

    mutating func replace(with newValues: [String: String]) {
        for key in values.keys where newValues[key] == nil { self[key] = nil }
        for key in newValues.keys.sorted() { self[key] = newValues[key] }
    }
}
