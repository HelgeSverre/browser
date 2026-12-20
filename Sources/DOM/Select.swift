extension UserActionState {
    package static let listBoxCursor = Self(rawValue: 1 << 5)
}

/// HTML §4.10.7 and §4.10.10. Selection lives on each option, including when
/// detached. User choices and script assignments mark the chosen option dirty.
extension Node {
    package convenience init(optionText: String, value: String?, defaultSelected: Bool, selected: Bool) {
        self.init(tag: "option")
        if !optionText.isEmpty { textContent = optionText }
        if let value { attributeList["value"] = value }
        if defaultSelected { attributeList["selected"] = "" }
        self.selected = selected
    }

    package var optionSelected: Bool {
        get { selected }
        set {
            selected = newValue
            selectionDirty = true
            parent?.optionScope?.select.resetSelection(preferring: newValue ? self : nil)
        }
    }

    package var optionIndex: Int {
        parent?.optionScope?.select.options.firstIndex { $0 === self } ?? 0
    }

    package var optionValue: String { self["value"] ?? optionText }

    package var optionLabel: String {
        if let label = self["label"], !label.isEmpty { return label }
        return optionText
    }

    package var optionGroup: Node? { parent?.optionScope?.group }

    package func option(at index: Int) -> Node? {
        options.indices.contains(index) ? options[index] : nil
    }

    package var isDropDownSelect: Bool {
        namespace == .html && tag == "select" && self["multiple"] == nil && selectSize <= 1
    }

    package var isListBox: Bool {
        namespace == .html && tag == "select" && !isDropDownSelect
    }

    package var listBoxSize: Int {
        let size = selectSize
        return size > 0 ? size : 4
    }

    package var listBoxItems: [Node] {
        Self.collectOptions(children, group: nil, includingGroups: true)
    }

    package var optionText: String {
        var text = ""
        func collect(_ node: Node) {
            if node.tag == "#text" { text += node.data }
            if node.namespace == .html && node.tag == "img" { return }
            if node.tag == "script", node.namespace == .html || node.namespace == .svg { return }
            for child in node.children { collect(child) }
        }
        collect(self)
        return text.utf8.split(whereSeparator: isHTMLSpace).map { String(decoding: $0, as: UTF8.self) }
            .joined(separator: " ")
    }

    package var selectSize: Int {
        guard let raw = self["size"] else { return 0 }
        var bytes = raw.utf8.drop(while: isHTMLSpace)
        if bytes.first == 43 { bytes = bytes.dropFirst() }
        let digits = bytes.prefix { (48...57).contains($0) }
        return Int(Int32(String(decoding: digits, as: UTF8.self)) ?? 0)
    }

    package var selectedIndex: Int {
        get { options.firstIndex(where: \.selected) ?? -1 }
        set { selectOnly(option(at: newValue)) }
    }

    package var selectValue: String {
        get { options.first(where: \.selected)?.optionValue ?? "" }
        set { selectOnly(options.first { $0.optionValue.utf8.elementsEqual(newValue.utf8) }) }
    }

    /// Unlike direct option changes, these setters may leave even a drop-down empty.
    private func selectOnly(_ match: Node?) {
        for option in options { option.selected = option === match }
        match?.selectionDirty = true
    }

    func resetOptions() {
        for option in options {
            option.selected = option["selected"] != nil
            option.selectionDirty = false
        }
        resetSelection(preferring: options.last(where: \.selected))
    }

    private func resetSelection(preferring preferred: Node? = nil) {
        guard self["multiple"] == nil else { return }
        let winner = preferred ?? options.first(where: \.selected)
        if let winner {
            for option in options where option !== winner { option.selected = false }
        } else if selectSize <= 1 {
            options.first { !$0.optionDisabled }?.selected = true
        }
    }

    package var optionDisabled: Bool {
        self["disabled"] != nil || optionGroup?["disabled"] != nil
    }

    func selectionAttributeChanged(_ key: String, presenceChanged: Bool) {
        guard namespace == .html else { return }
        if tag == "select", key == "size" || key == "multiple" && presenceChanged {
            resetSelection()
        }
        guard tag == "option", presenceChanged, key == "selected" || key == "disabled" else { return }
        if key == "selected", !selectionDirty { selected = self["selected"] != nil }
        parent?.optionScope?.select.resetSelection(preferring: selected ? self : nil)
    }

    /// Use the same boundaries while walking up to an owner and down into a
    /// changed subtree. Only one optgroup may occur between option and select.
    private func admitsOptions(group: inout Node?) -> Bool {
        guard namespace == .html else { return true }
        switch tag {
        case "optgroup":
            if group != nil { return false }
            group = self
            return true
        case "select", "hr", "option", "datalist", "selectedcontent": return false
        default: return true
        }
    }

    private var optionScope: (select: Node, group: Node?)? {
        var ancestor: Node? = self
        var group: Node?
        while let node = ancestor {
            if node.namespace == .html, node.tag == "select" { return (node, group) }
            guard node.admitsOptions(group: &group) else { return nil }
            ancestor = node.parent
        }
        return nil
    }

    /// Keep the live list in tree order. Appending a parser-created option is
    /// common and should not require walking the entire select again.
    func updateOptions(adding added: [Node], removing removed: [Node]) {
        func mayContainOption(_ node: Node) -> Bool {
            node.tag == "option" || node.children.contains { $0.isElement }
        }
        guard added.contains(where: mayContainOption) || removed.contains(where: mayContainOption),
            let (select, group) = optionScope
        else { return }
        let inserted = Self.collectOptions(added, group: group)
        guard !inserted.isEmpty || !Self.collectOptions(removed, group: group).isEmpty else { return }
        if self === select, removed.isEmpty, children.last === added.last {
            select.options.append(contentsOf: inserted)
        } else if added.isEmpty, removed.count == 1, removed[0] === select.options.last {
            // Truncating the options collection removes its tail one node at a time.
            select.options.removeLast()
        } else {
            select.options = Self.collectOptions(select.children, group: nil)
        }
        guard select["multiple"] == nil else { return }
        if let winner = inserted.last(where: \.selected) {
            select.resetSelection(preferring: winner)
        } else if !select.options.contains(where: \.selected) {
            select.resetSelection()
        }
    }

    static func updateOptionsForMove(_ node: Node, from oldParent: Node, to newParent: Node) {
        guard node.tag == "option" || !node.children.isEmpty else { return }
        let oldScope = oldParent.optionScope
        let newScope = newParent.optionScope
        guard oldScope != nil || newScope != nil else { return }
        let oldOptions = oldScope.map { Self.collectOptions([node], group: $0.group) } ?? []
        let newOptions = newScope.map { Self.collectOptions([node], group: $0.group) } ?? []
        guard !oldOptions.isEmpty || !newOptions.isEmpty else { return }

        if let oldSelect = oldScope?.select, oldSelect !== newScope?.select, !oldOptions.isEmpty {
            oldSelect.options = Self.collectOptions(oldSelect.children, group: nil)
            if oldSelect["multiple"] == nil && !oldSelect.options.contains(where: \.selected) {
                oldSelect.resetSelection()
            }
        }
        if let newSelect = newScope?.select {
            newSelect.options = Self.collectOptions(newSelect.children, group: nil)
            if newSelect["multiple"] == nil {
                if oldOptions.isEmpty || oldScope?.select !== newSelect,
                    let winner = newOptions.last(where: \.selected)
                {
                    newSelect.resetSelection(preferring: winner)
                } else if !newSelect.options.contains(where: \.selected) {
                    newSelect.resetSelection()
                }
            }
        }
    }

    private static func collectOptions(_ roots: [Node], group: Node?, includingGroups: Bool = false) -> [Node]
    {
        var result = [Node]()
        func visit(_ node: Node, group: Node?) {
            if node.namespace == .html, node.tag == "option" {
                result.append(node)
                return
            }
            var group = group
            guard node.admitsOptions(group: &group) else { return }
            if includingGroups, node === group { result.append(node) }
            for child in node.children { visit(child, group: group) }
        }
        for root in roots { visit(root, group: group) }
        return result
    }
}
