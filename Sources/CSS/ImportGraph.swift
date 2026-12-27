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
/// A complete expansion of repeated imports grows exponentially. Of the
/// occurrences of one sheet in the same layer under equal conditions, only the
/// last can win, and the first determines the order of the layers inside it.
///
/// Every anonymous layer is distinct. Of those with equal contents, the sequence
/// keeps the first, which normally decides important declarations, and the last,
/// which normally decides normal ones. When an occurrence that can win important
/// declarations may contain `revert-layer`, the reverse pass starts a new epoch
/// so the last occurrence before it is kept as well.
///
/// A layer that is not reopened with different sheets, conditions, or nested
/// sublayers is disjoint from its siblings, so its descendants reset the layer
/// path used for deduplication.
package struct ImportGraph: Sendable {
    package struct Sheet: Sendable {
        fileprivate(set) var prelude: ImportPrelude
        /// The requested and final address. No sheet applies inside another with the same address.
        package let addresses: Set<Int>
        /// The sheet for each import, or nil when it has none to apply.
        package fileprivate(set) var targets: [Int?]

        package init(_ prelude: ImportPrelude, addresses: Set<Int>, targets: [Int?]) {
            self.prelude = prelude
            self.addresses = addresses
            self.targets = targets
        }
    }

    package private(set) var sheets: [Sheet]

    package init(_ sheets: [Sheet]) { self.sheets = sheets }

    /// Adds a copy of a sheet at the same address and returns its number.
    package mutating func duplicate(_ sheet: Int) -> Int {
        sheets.append(sheets[sheet])
        return sheets.count - 1
    }

    /// Changes the imports of a sheet, and its statements if there is new text.
    package mutating func update(_ sheet: Int, css: String?, targets: [Int?]) {
        if let css { sheets[sheet].prelude = ImportPrelude(css: css) }
        sheets[sheet].targets = targets
    }

    /// Layers and conditions that enclose a sheet, without the identity of isolated layers.
    private struct Context: Hashable {
        var layers: [Substring] = []
        /// Conditions all apply, so order and repetition have no effect.
        var conditions: [String] = []

        func entering(_ rule: StyleSheetImport, isIsolated: Bool) -> Self {
            var result = self
            if let name = rule.layer {
                if isIsolated {
                    result.layers = []
                } else {
                    result.layers += name.split(separator: ".", omittingEmptySubsequences: false)
                }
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

    private struct NamedImportKey: Equatable {
        let target: Int
        let media: String
        let layer: String
    }

    private struct State: Hashable {
        let sheet: Int
        let context: Context
        /// The scope of the occurrence, or nil when it enters an isolated layer.
        let scope: Int?
        var enclosing: Set<Int> = []
        /// Separates reverse-pass duplicates across an earlier occurrence that may `revert-layer !important`.
        var epoch: Int = 0
    }

    private struct Occurrence {
        let sheet: Int
        let context: Context
        let parent: Int?
        /// The occurrence that opened the innermost isolated layer, or the root.
        let scope: Int
        var children: [Int: Int] = [:]
    }

    /// Returns the sequence for the imports of `root` and the sheets its steps number.
    package func sequence(of root: Int) throws -> (ImportSequence, sheets: [Int]) {
        let reverts = transitiveReverts()
        var tree: [Occurrence] = []
        for exact in [false, true] {
            tree = [Occurrence(sheet: root, context: Context(), parent: nil, scope: 0)]
            if try expand(&tree, exact: exact, reverts: reverts) { break }
        }
        return try flatten(tree)
    }

    /// Top-level layer names in the scope owned by `rootSheet` that cannot be
    /// treated as isolated: any name declared by `@layer` statements, or targeted
    /// by imports with different targets, media, or layer paths across `rootSheet`
    /// and its unlayered imports.
    private func sharedNames(for rootSheet: Int, cache: inout [Int: Set<Substring>]) -> Set<Substring> {
        if let cached = cache[rootSheet] { return cached }
        var first: [Substring: NamedImportKey] = [:]
        var shared: Set<Substring> = []
        var visited: Set<Int> = [rootSheet]
        var pending = [rootSheet]
        while let index = pending.popLast() {
            let sheet = sheets[index]
            for statement in sheet.prelude.statements {
                guard case .layers(let names) = statement else { continue }
                for name in names {
                    shared.insert(name.prefix { $0 != "." })
                }
            }
            for (position, rule) in sheet.prelude.imports.enumerated() {
                guard rule.isSupported, let target = sheet.targets[position] else { continue }
                guard let name = rule.layer else {
                    if visited.insert(target).inserted { pending.append(target) }
                    continue
                }
                guard !name.isEmpty else { continue }
                let root = name.prefix { $0 != "." }
                let condition = String(
                    CSSComponentScanner.strippingComments(rule.media).trimmingCSSWhitespace()
                )
                let key = NamedImportKey(target: target, media: condition, layer: name)
                if let previous = first[root], previous != key {
                    shared.insert(root)
                } else {
                    first[root] = key
                }
            }
        }
        cache[rootSheet] = shared
        return shared
    }

    /// Marks every sheet that can reach a `mayRevertLayer` sheet, including itself.
    private func transitiveReverts() -> [Bool] {
        var reverts = sheets.map(\.prelude.mayRevertLayer)
        var parents = Array(repeating: [Int](), count: sheets.count)
        for (index, sheet) in sheets.enumerated() {
            for case let target? in sheet.targets {
                parents[target].append(index)
            }
        }
        var pending = sheets.indices.filter { reverts[$0] }
        while let index = pending.popLast() {
            for parent in parents[index] where !reverts[parent] {
                reverts[parent] = true
                pending.append(parent)
            }
        }
        return reverts
    }

    /// Traverses the root, then what its traversals left out of each isolated layer.
    private func expand(
        _ tree: inout [Occurrence],
        exact: Bool,
        reverts: [Bool]
    ) throws -> Bool {
        var first: Set<State> = []
        var last: Set<State> = []
        var canRollback: Set<Int> = []
        var sharedCache: [Int: Set<Substring>] = [:]
        var index = 0
        while index < tree.count {
            if tree[index].scope == index {
                guard
                    try visit(
                        &tree,
                        from: index,
                        reversed: false,
                        exact: exact,
                        visited: &first,
                        canRollback: &canRollback,
                        reverts: reverts,
                        sharedCache: &sharedCache
                    ),
                    try visit(
                        &tree,
                        from: index,
                        reversed: true,
                        exact: exact,
                        visited: &last,
                        canRollback: &canRollback,
                        reverts: reverts,
                        sharedCache: &sharedCache
                    )
                else { return false }
            }
            index += 1
        }
        return true
    }

    /// Adds the first occurrence of each state in traversal order to the tree.
    ///
    /// Visiting a state once is sufficient unless a cycle returns to an enclosing
    /// sheet in a context that was not visited. The contents of a state then depend
    /// on the sheets around it. An inexact traversal stops there and returns false.
    private func visit(
        _ tree: inout [Occurrence],
        from start: Int,
        reversed: Bool,
        exact: Bool,
        visited: inout Set<State>,
        canRollback: inout Set<Int>,
        reverts: [Bool],
        sharedCache: inout [Int: Set<Substring>]
    ) throws -> Bool {
        var reachable: [Int: Set<Int>] = [:]
        var enclosing: Set<Int> = []
        var ancestor = Optional(start)
        while let index = ancestor {
            enclosing.formUnion(sheets[tree[index].sheet].addresses)
            ancestor = tree[index].parent
        }
        var epoch = 0
        var stack = [(occurrence: start, next: 0)]
        while let (index, next) = stack.last {
            try Task.checkCancellation()
            let occurrence = tree[index]
            let sheet = sheets[occurrence.sheet]
            if next == 0, occurrence.scope == index {
                visited.insert(State(sheet: occurrence.sheet, context: occurrence.context, scope: index))
            }
            guard next < sheet.targets.count else {
                enclosing.subtract(sheet.addresses)
                stack.removeLast()
                if reversed, canRollback.contains(index),
                    let parent = stack.last,
                    parent.next < sheets[tree[parent.occurrence].sheet].targets.count || stack.count > 1
                {
                    epoch += 1
                }
                continue
            }
            stack[stack.count - 1].next += 1
            let position = reversed ? sheet.targets.count - 1 - next : next
            guard let target = sheet.targets[position] else { continue }
            let addresses = sheets[target].addresses
            let rule = sheet.prelude.imports[position]
            let isIsolated: Bool
            if let name = rule.layer {
                if name.isEmpty {
                    isIsolated = true
                } else if occurrence.context.layers.isEmpty {
                    let root = name.prefix { $0 != "." }
                    let scopeSheet = tree[occurrence.scope].sheet
                    isIsolated = !sharedNames(for: scopeSheet, cache: &sharedCache).contains(root)
                } else {
                    isIsolated = false
                }
            } else {
                isIsolated = false
            }
            var state = State(
                sheet: target,
                context: occurrence.context.entering(rule, isIsolated: isIsolated),
                scope: isIsolated ? nil : occurrence.scope,
                epoch: reversed ? epoch : 0
            )
            guard enclosing.isDisjoint(with: addresses) else {
                if exact || (!isIsolated && visited.contains(state)) { continue }
                return false
            }
            if exact {
                let nested = reachable[target] ?? self.addresses(reachableFrom: target)
                reachable[target] = nested
                state.enclosing = nested.intersection(enclosing)
            }
            guard visited.insert(state).inserted else {
                if reversed, next + 1 < sheet.targets.count || stack.count > 1,
                    let existing = tree[index].children[position], canRollback.contains(existing)
                {
                    epoch += 1
                }
                continue
            }
            let child = tree[index].children[position] ?? tree.count
            if child == tree.count {
                tree.append(
                    Occurrence(
                        sheet: target,
                        context: state.context,
                        parent: index,
                        scope: isIsolated ? child : occurrence.scope
                    )
                )
                tree[index].children[position] = child
            }
            if !reversed, reverts[target] {
                canRollback.insert(child)
            }
            if reversed, canRollback.contains(child), sheets[target].prelude.mayRevertLayer {
                epoch += 1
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
