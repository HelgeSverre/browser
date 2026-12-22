/// The import occurrences that can affect the cascade, in cascade order.
package struct ImportSequence: Hashable, Sendable {
    enum Step: Hashable, Sendable {
        /// Opens the next numbered layer in an earlier one. An empty name is anonymous.
        case layer(String, parent: Int?)
        /// Applies a sheet in a numbered layer while every media condition matches.
        case sheet(Int, layer: Int?, conditions: [String])
    }

    fileprivate(set) var steps: [Step] = []
}

/// Sheets and the sheets they import.
///
/// Repeated imports would make a complete expansion grow exponentially. Of the
/// occurrences of one sheet under equal layers and conditions, only the last
/// can win for normal declarations. The first can also win for important ones,
/// because every anonymous layer is distinct, and it determines layer order.
/// The sequence therefore omits the occurrences between them.
package struct ImportGraph: Sendable {
    package struct Sheet: Sendable {
        let prelude: ImportPrelude
        /// The requested and final address. No sheet applies inside another with the same address.
        let addresses: Set<Int>
        /// The sheet for each import, or nil when it has none to apply.
        let targets: [Int?]

        package init(_ prelude: ImportPrelude, addresses: Set<Int>, targets: [Int?]) {
            self.prelude = prelude
            self.addresses = addresses
            self.targets = targets
        }
    }

    package let sheets: [Sheet]

    package init(_ sheets: [Sheet]) { self.sheets = sheets }

    /// Layers and conditions that enclose a sheet, without the identity of anonymous layers.
    private struct Context: Hashable {
        var layers: [Substring] = []
        /// Conditions all apply, so order and repetition have no effect.
        var conditions: [String] = []

        func entering(_ rule: StyleSheetImport) -> Self {
            var result = self
            if let name = rule.layer {
                result.layers += name.split(separator: ".", omittingEmptySubsequences: false)
            }
            let condition = String(
                CSSComponentScanner.strippingComments(rule.media).trimmingCSSWhitespace()
            )
            let position = conditions.firstIndex { $0 >= condition } ?? conditions.endIndex
            if !condition.isEmpty, position == conditions.endIndex || conditions[position] != condition {
                result.conditions.insert(condition, at: position)
            }
            return result
        }
    }

    private struct State: Hashable {
        let sheet: Int
        let context: Context
        var enclosing: Set<Int> = []
    }

    private struct Occurrence {
        let sheet: Int
        let context: Context
        var children: [Int: Int] = [:]
    }

    /// Returns the sequence for the imports of `root` and the sheets its steps number.
    package func sequence(of root: Int) throws -> (ImportSequence, sheets: [Int]) {
        var tree: [Occurrence] = []
        for exact in [false, true] {
            tree = [Occurrence(sheet: root, context: Context())]
            // The first traversal reaches first occurrences, the second last ones.
            if try visit(&tree, reversed: false, exact: exact),
                try visit(&tree, reversed: true, exact: exact)
            {
                break
            }
        }
        return try flatten(tree)
    }

    /// Adds the first occurrence of each state in traversal order to the tree.
    ///
    /// Visiting a state once is sufficient unless a cycle returns to an enclosing
    /// sheet in a context that was not visited. The contents of a state then depend
    /// on the sheets around it. An inexact traversal stops there and returns false.
    private func visit(_ tree: inout [Occurrence], reversed: Bool, exact: Bool) throws -> Bool {
        var visited: Set<State> = [State(sheet: tree[0].sheet, context: tree[0].context)]
        var reachable: [Int: Set<Int>] = [:]
        var enclosing = sheets[tree[0].sheet].addresses
        var stack = [(occurrence: 0, next: 0)]
        while let (index, next) = stack.last {
            try Task.checkCancellation()
            let occurrence = tree[index]
            let sheet = sheets[occurrence.sheet]
            guard next < sheet.targets.count else {
                enclosing.subtract(sheet.addresses)
                stack.removeLast()
                continue
            }
            stack[stack.count - 1].next += 1
            let position = reversed ? sheet.targets.count - 1 - next : next
            guard let target = sheet.targets[position] else { continue }
            let addresses = sheets[target].addresses
            var state = State(
                sheet: target,
                context: occurrence.context.entering(sheet.prelude.imports[position])
            )
            guard enclosing.isDisjoint(with: addresses) else {
                if exact || visited.contains(state) { continue }
                return false
            }
            if exact {
                let nested = reachable[target] ?? self.addresses(reachableFrom: target)
                reachable[target] = nested
                state.enclosing = nested.intersection(enclosing)
            }
            guard visited.insert(state).inserted else { continue }
            let child = tree[index].children[position] ?? tree.count
            if child == tree.count {
                tree.append(Occurrence(sheet: target, context: state.context))
                tree[index].children[position] = child
            }
            stack.append((child, 0))
            enclosing.formUnion(addresses)
        }
        return true
    }

    private func addresses(reachableFrom sheet: Int) -> Set<Int> {
        var visited: Set<Int> = [sheet]
        var pending = [sheet]
        var result: Set<Int> = []
        while let index = pending.popLast() {
            result.formUnion(sheets[index].addresses)
            for case let target? in sheets[index].targets where visited.insert(target).inserted {
                pending.append(target)
            }
        }
        return result
    }

    private func flatten(_ tree: [Occurrence]) throws -> (ImportSequence, sheets: [Int]) {
        var sequence = ImportSequence()
        var used: [Int] = []
        var numbers: [Int: Int] = [:]
        var layerCount = 0
        func open(_ name: String, in parent: Int?) -> Int {
            sequence.steps.append(.layer(name, parent: parent))
            layerCount += 1
            return layerCount - 1
        }
        var stack = [(occurrence: 0, layer: Int?.none, statement: 0, position: 0)]
        while let frame = stack.last {
            try Task.checkCancellation()
            let occurrence = tree[frame.occurrence]
            let statements = sheets[occurrence.sheet].prelude.statements
            guard frame.statement < statements.count else {
                stack.removeLast()
                // The owner applies its own rules after its imports.
                guard !stack.isEmpty else { break }
                let number = numbers[occurrence.sheet] ?? used.count
                if number == used.count {
                    numbers[occurrence.sheet] = number
                    used.append(occurrence.sheet)
                }
                sequence.steps.append(
                    .sheet(number, layer: frame.layer, conditions: occurrence.context.conditions)
                )
                continue
            }
            stack[stack.count - 1].statement += 1
            switch statements[frame.statement] {
            case .layers(let names):
                for name in names { _ = open(name, in: frame.layer) }
            case .sheet(let rule):
                stack[stack.count - 1].position += 1
                guard rule.isSupported else { continue }
                // A sheet that failed to load still establishes its layer.
                let layer = rule.layer.map { open($0, in: frame.layer) } ?? frame.layer
                if let child = occurrence.children[frame.position] {
                    stack.append((child, layer, 0, 0))
                }
            }
        }
        return (sequence, used)
    }
}
