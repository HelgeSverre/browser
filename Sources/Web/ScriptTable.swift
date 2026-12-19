import DOM
import JavaScript

/// Tree queries behind the HTML table interfaces (HTML §4.9).
extension Node {
    fileprivate func isHTML(_ name: String) -> Bool { namespace == .html && tag == name }

    fileprivate func firstChild(_ name: String) -> Node? { children.first { $0.isHTML(name) } }

    fileprivate func childElements(_ name: String) -> [Node] { children.filter { $0.isHTML(name) } }

    fileprivate var isTableSection: Bool { isHTML("thead") || isHTML("tbody") || isHTML("tfoot") }

    /// The rows of a table: `thead` rows, then direct and `tbody` rows in tree
    /// order, then `tfoot` rows.
    var tableRows: [Node] {
        var head: [Node] = []
        var body: [Node] = []
        var foot: [Node] = []
        for child in children where child.namespace == .html {
            switch child.tag {
            case "thead": head += child.childElements("tr")
            case "tbody": body += child.childElements("tr")
            case "tfoot": foot += child.childElements("tr")
            case "tr": body.append(child)
            default: break
            }
        }
        return head + body + foot
    }

    /// The rows of a section, or of a table when the receiver is one.
    fileprivate var ownRows: [Node] { isHTML("table") ? tableRows : childElements("tr") }

    fileprivate var tableCells: [Node] { children.filter { $0.isHTML("td") || $0.isHTML("th") } }
}

extension ScriptBridge {
    private func tableIndex(_ arguments: [JSValue], default fallback: Int? = nil) throws -> Int {
        switch arguments.first {
        case nil, .undefined?:
            guard let fallback else { throw JSError.type("Missing index") }
            return fallback
        case let value?: return Int(try context.int32(value))
        }
    }

    private func indexSizeError() -> JSHostException {
        JSHostException("IndexSizeError", "The index is not in the allowed range")
    }

    /// Create an HTML element in the node document of `owner`.
    private func tablePart(_ name: String, for owner: Node) throws -> Node {
        guard let document = owner.nodeDocument else { throw JSError.type("Missing node document") }
        let node = try document.createElement(named: name, namespace: .html)
        _ = wrapNewNode(node)
        return node
    }

    private func insert(_ child: Node, into parent: Node, before reference: Node?) throws {
        try insertChildren([child], into: parent, at: .before(reference))
    }

    private func liveCollection(
        _ slot: JSHostSlot,
        on receiver: JSValue,
        nodes: @escaping () -> [Node]
    ) throws -> JSValue {
        guard case .object(let object) = receiver else { throw JSError.type("Expected an element") }
        if let cached = slot[object] { return cached }
        let collection = makeCollection(owner: object, nodes: nodes)
        slot[object] = collection
        return collection
    }

    /// Insert a new `tr` before the row at `index`. The end index appends to
    /// the last row's parent, or to `parent()` when there are no rows.
    private func insertRow(
        at index: Int,
        rows: [Node],
        owner: Node,
        appendTo parent: () throws -> Node
    ) throws -> JSValue {
        guard index >= -1, index <= rows.count else { throw indexSizeError() }
        let row = try tablePart("tr", for: owner)
        if index == -1 || index == rows.count {
            let container = try rows.last?.parent ?? parent()
            try insert(row, into: container, before: nil)
        } else if let parent = rows[index].parent {
            try insert(row, into: parent, before: rows[index])
        }
        return wrap(row)
    }

    private func deleteItem(at index: Int, in items: [Node]) throws {
        if index == -1 {
            if let last = items.last { try removeNode(last) }
            return
        }
        guard index >= 0, index < items.count else { throw indexSizeError() }
        try removeNode(items[index])
    }

    func installTablePrototype(_ prototype: JSHostInterface) {
        let kind = WebInterface.webHTMLTableElement
        func table(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            try bridge.wrappedElement(receiver, as: kind)
        }

        prototype.accessor(
            "caption",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return wrap(try table(self, receiver).firstChild("caption"))
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let owner = try table(self, receiver)
                let caption = try optionalElement(value, as: .webHTMLTableCaptionElement)
                if let old = owner.firstChild("caption") { try removeNode(old) }
                if let caption { try insert(caption, into: owner, before: owner.children.first) }
            }
        )
        prototype.method("createCaption", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let owner = try table(self, receiver)
            if let caption = owner.firstChild("caption") { return wrap(caption) }
            let caption = try tablePart("caption", for: owner)
            try insert(caption, into: owner, before: owner.children.first)
            return wrap(caption)
        }
        prototype.method("deleteCaption", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            if let caption = try table(self, receiver).firstChild("caption") { try removeNode(caption) }
            return .undefined
        }

        for section in ["thead", "tfoot"] {
            let property = section == "thead" ? "tHead" : "tFoot"
            let creator = section == "thead" ? "createTHead" : "createTFoot"
            let deleter = section == "thead" ? "deleteTHead" : "deleteTFoot"
            /// A header goes before the first element that is neither a
            /// caption nor a colgroup; a footer goes at the end.
            func reference(in owner: Node) -> Node? {
                guard section == "thead" else { return nil }
                return owner.children.first {
                    $0.isElement && !$0.isHTML("caption") && !$0.isHTML("colgroup")
                }
            }
            prototype.accessor(
                property,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    return wrap(try table(self, receiver).firstChild(section))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let owner = try table(self, receiver)
                    let element = try optionalElement(value, as: .webHTMLTableSectionElement)
                    if let element, !element.isHTML(section) {
                        throw JSHostException("HierarchyRequestError", "Expected a \(section) element")
                    }
                    let old = owner.firstChild(section)
                    if let element, element === old { return }
                    if let old { try removeNode(old) }
                    if let element { try insert(element, into: owner, before: reference(in: owner)) }
                }
            )
            prototype.method(creator, length: 0) { [weak self] receiver, _ in
                guard let self else { return .undefined }
                let owner = try table(self, receiver)
                if let existing = owner.firstChild(section) { return wrap(existing) }
                let element = try tablePart(section, for: owner)
                try insert(element, into: owner, before: reference(in: owner))
                return wrap(element)
            }
            prototype.method(deleter, length: 0) { [weak self] receiver, _ in
                guard let self else { return .undefined }
                if let existing = try table(self, receiver).firstChild(section) { try removeNode(existing) }
                return .undefined
            }
        }

        let bodies = JSHostSlot("tBodies")
        prototype.getter("tBodies") { [weak self] receiver in
            guard let self else { return .undefined }
            let owner = try table(self, receiver)
            return try liveCollection(bodies, on: receiver) { owner.childElements("tbody") }
        }
        prototype.method("createTBody", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let owner = try table(self, receiver)
            let body = try tablePart("tbody", for: owner)
            let next = owner.childElements("tbody").last?.nextSibling
            try insert(body, into: owner, before: next)
            return wrap(body)
        }
        installRowMembers(on: prototype, kind: kind)
    }

    func installTableSectionPrototype(_ prototype: JSHostInterface) {
        installRowMembers(on: prototype, kind: .webHTMLTableSectionElement)
    }

    /// `rows`, `insertRow()` and `deleteRow()` shared by tables and sections.
    private func installRowMembers(on prototype: JSHostInterface, kind: WebInterface) {
        let rows = JSHostSlot("rows")
        prototype.getter("rows") { [weak self] receiver in
            guard let self else { return .undefined }
            let owner = try wrappedElement(receiver, as: kind)
            return try liveCollection(rows, on: receiver) { owner.ownRows }
        }
        prototype.method("insertRow", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedElement(receiver, as: kind)
            let index = try tableIndex(arguments, default: -1)
            let current = owner.ownRows
            return try insertRow(at: index, rows: current, owner: owner) {
                guard kind == .webHTMLTableElement else { return owner }
                if let body = owner.childElements("tbody").last { return body }
                let body = try tablePart("tbody", for: owner)
                try insert(body, into: owner, before: nil)
                return body
            }
        }
        prototype.method("deleteRow", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedElement(receiver, as: kind)
            try deleteItem(at: tableIndex(arguments), in: owner.ownRows)
            return .undefined
        }
    }

    func installTableRowPrototype(_ prototype: JSHostInterface) {
        let kind = WebInterface.webHTMLTableRowElement
        prototype.getter("rowIndex") { [weak self] receiver in
            guard let self else { return .undefined }
            let row = try wrappedElement(receiver, as: kind)
            var table = row.parent
            if let parent = table, parent.isTableSection { table = parent.parent }
            guard let table, table.isHTML("table") else { return .number(-1) }
            return .number(Double(table.tableRows.firstIndex { $0 === row } ?? -1))
        }
        prototype.getter("sectionRowIndex") { [weak self] receiver in
            guard let self else { return .undefined }
            let row = try wrappedElement(receiver, as: kind)
            guard let parent = row.parent, parent.isHTML("table") || parent.isTableSection else {
                return .number(-1)
            }
            return .number(Double(parent.ownRows.firstIndex { $0 === row } ?? -1))
        }
        let cells = JSHostSlot("cells")
        prototype.getter("cells") { [weak self] receiver in
            guard let self else { return .undefined }
            let row = try wrappedElement(receiver, as: kind)
            return try liveCollection(cells, on: receiver) { row.tableCells }
        }
        prototype.method("insertCell", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let row = try wrappedElement(receiver, as: kind)
            let index = try tableIndex(arguments, default: -1)
            let current = row.tableCells
            guard index >= -1, index <= current.count else { throw indexSizeError() }
            let cell = try tablePart("td", for: row)
            let reference = index == -1 || index == current.count ? nil : current[index]
            try insert(cell, into: row, before: reference)
            return wrap(cell)
        }
        prototype.method("deleteCell", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let row = try wrappedElement(receiver, as: kind)
            try deleteItem(at: tableIndex(arguments), in: row.tableCells)
            return .undefined
        }
    }

    func installTableCellPrototype(_ prototype: JSHostInterface) {
        prototype.getter("cellIndex") { [weak self] receiver in
            guard let self else { return .undefined }
            let cell = try wrappedElement(receiver, as: .webHTMLTableCellElement)
            guard let row = cell.parent, row.isHTML("tr") else { return .number(-1) }
            return .number(Double(row.tableCells.firstIndex { $0 === cell } ?? -1))
        }
    }

    /// Convert a nullable element argument of the given interface.
    func optionalElement(_ value: JSValue, as kind: WebInterface) throws -> Node? {
        switch value {
        case .null, .undefined: return nil
        default: return try wrappedElement(value, as: kind)
        }
    }
}
