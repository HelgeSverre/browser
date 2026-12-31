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
    // Small elements avoid allocating a dictionary; linear scans over a handful
    // of contiguous entries beat SipHash and table probing in L1 cache.
    private static let dictionaryThreshold = 8
    private var indices: [String: Int] = [:]

    package init(_ values: [String: String] = [:]) {
        guard !values.isEmpty else { return }
        for name in values.keys.sorted() { self[name] = values[name] }
    }

    package var names: [String] { entries.map { $0.name.qualified } }
    var values: [String: String] {
        if indices.isEmpty {
            var result: [String: String] = [:]
            result.reserveCapacity(entries.count)
            for entry in entries where entry.name.namespace == nil {
                result[entry.name.localName] = entry.value
            }
            return result
        }
        return indices.mapValues { entries[$0].value }
    }

    private func unqualifiedIndex(_ name: String) -> Int? {
        if !indices.isEmpty { return indices[name] }
        let target = name.utf8
        for i in entries.indices {
            let entryName = entries[i].name
            if entryName.namespace == nil && entryName.localName.utf8.elementsEqual(target) {
                return i
            }
        }
        return nil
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
        if !indices.isEmpty && indices.count == entries.count { return indices[name].map { entries[$0] } }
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
                let newIndex = entries.count
                entries.append(entry)
                if !indices.isEmpty {
                    if name.namespace == nil { indices[name.localName] = newIndex }
                } else if entries.count >= Self.dictionaryThreshold {
                    indices.reserveCapacity(entries.count)
                    for i in entries.indices where entries[i].name.namespace == nil {
                        indices[entries[i].name.localName] = i
                    }
                }
            }
            return (true, oldValue)
        } else if let index {
            entries.remove(at: index)
            if indices.isEmpty { return (true, oldValue) }
            if entries.count < Self.dictionaryThreshold / 2 {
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
