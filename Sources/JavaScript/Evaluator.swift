import Foundation

/// The completion record of a statement. A JavaScript `throw` travels as a Swift error instead.
enum JSCompletion {
    case normal(JSValue?)
    case breakTo(JSString?, JSValue?)
    case continueTo(JSString?, JSValue?)
    case returned(JSValue)
}

/// Raised inside an optional chain when its base is `undefined` or `null`.
struct JSOptionalChainExit: Error {}

private enum JSLoopStep {
    case proceed
    case exit(JSCompletion)
}

/// Case tests run in order. A default is only a fallback, even when it precedes another case.
struct JSSwitchSearch {
    private let cases: [JSSwitchCase]
    private var index = 0
    private(set) var start: Int?

    init(_ cases: [JSSwitchCase]) { self.cases = cases }

    mutating func nextTest() -> JSExpression? {
        while index < cases.count {
            defer { index += 1 }
            if let test = cases[index].test { return test }
            start = index
        }
        return nil
    }

    mutating func matches(_ value: JSValue, subject: JSValue) -> Bool {
        guard JSInterpreter.isStrictlyEqual(subject, value) else { return false }
        start = index - 1
        return true
    }
}

/// What `for`-`in` loops have found out about shapes.
final class JSEnumerationCache {
    private struct Names {
        var shape: JSShape?
        var names: [JSString] = []
    }

    /// The names of the last shapes, each at the place that its identity chooses.
    private var names = [Names](repeating: Names(), count: 16)
    /// Identities of shapes without an enumerable name.
    private var quiet: [UInt32] = Array(repeating: 0, count: 4)
    private var nextQuiet = 0

    /// The names of a shape without symbols that never changes.
    fileprivate func names(of shape: JSShape) -> [JSString] {
        let place = Int(shape.id & 15)
        if names[place].shape === shape { return names[place].names }
        var list: [JSString] = []
        list.reserveCapacity(Int(shape.count))
        shape.forEachProperty { key, _ in
            if case .string(let name) = key { list.append(name) }
        }
        if shape.id != 0 { names[place] = Names(shape: shape, names: list) }
        return list
    }

    /// Whether the object has no enumerable name.
    fileprivate func hasNoEnumerableName(_ object: JSObject) -> Bool {
        if object.shapeID != 0, quiet.contains(object.shapeID) { return true }
        var hasEnumerable = false
        object.shape.forEachProperty { key, property in
            if case .string = key, property.attributes.contains(.enumerable) { hasEnumerable = true }
        }
        if !hasEnumerable, let id = object.observedShapeID(absence: true) {
            quiet[nextQuiet] = id
            nextQuiet = (nextQuiet + 1) & 3
        }
        return !hasEnumerable
    }

    /// The object that stood for a loop which has ended, for the next loop.
    var spare: JSObject?

    /// Lets go of the shapes and the object.
    func release() {
        names = [Names](repeating: Names(), count: 16)
        spare = nil
    }
}

/// A for-in loop enumerates one prototype at a time. Snapshot each holder's keys
/// when it is reached, then check existence and enumerability at each step.
///
/// Most loops run over an object whose properties are all plain data and whose prototypes have no
/// enumerable name. Those take no lookup for a key while the object keeps its shape, and none for the
/// names of a prototype.
final class JSPropertyEnumeration: JSReferenceHolder {
    private var holder: JSObject?
    private var keys: [JSString] = []
    /// The index of the next key.
    private var index = 0
    /// The shape that the first holder had when its keys were listed, if each of them is an enumerable
    /// property for as long as the holder has that shape (and matching `plainVersion` for dictionaries).
    private var plainShape: JSShape?
    private var plainVersion: UInt32 = 0
    /// All keys of the first holder, and how many of them the loop reached while it had that shape.
    private var plainKeys: [JSString] = []
    private var plainCount = 0
    /// The other keys of earlier holders that were properties when the loop reached them. They hide the
    /// same names of the holders that follow.
    private var seen: [JSString] = []
    /// The same as a set, once a search through many of them was needed.
    private var seenIndex: Set<JSString>?
    private var isFirst = true

    init(_ subject: JSValue, using interpreter: JSInterpreter) throws {
        try start(subject, using: interpreter)
    }

    /// Begins to enumerate a value. Nothing is left of an earlier one that has come to its end.
    func start(_ subject: JSValue, using interpreter: JSInterpreter) throws {
        guard !JSInterpreter.isNullish(subject) else { return }
        let object = try interpreter.toObject(subject)
        holder = object
        try list(object, using: interpreter)
    }

    func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(holder) }

    /// Forgets the value that has come to its end.
    private func finish() {
        keys = []
        plainKeys = []
        plainCount = 0
        if !seen.isEmpty { seen = [] }
        seenIndex = nil
        isFirst = true
    }

    /// Lists the keys of a holder that the loop has reached.
    private func list(_ object: JSObject, using interpreter: JSInterpreter) throws {
        index = 0
        let shape = object.shape
        guard object.storesAllNames else {
            keys = try interpreter.ownStringKeys(object)
            return
        }
        if isFirst {
            let flags = shape.flags
            guard flags.contains(.allPlain), !flags.contains(.mayHoldIndexKeys) else {
                keys = object.ownStringKeys()
                return
            }
            if flags.contains(.dictionary) {
                keys = object.ownStringKeys()
                plainKeys = keys
                plainShape = shape
                plainVersion = shape.mutationVersion
                return
            }
            keys = interpreter.enumerationCache.names(of: shape)
            plainKeys = keys
            plainShape = shape
            plainVersion = 0
            return
        }
        guard interpreter.enumerationCache.hasNoEnumerableName(object) else {
            keys = object.ownStringKeys()
            return
        }
        // None of the names is visited. They only matter if there is a holder behind this one.
        keys = []
        guard object.prototypeRef != nil else { return }
        shape.forEachProperty { key, _ in
            if case .string(let name) = key { note(name) }
        }
    }

    private func note(_ key: JSString) {
        seen.append(key)
        seenIndex?.insert(key)
    }

    private func hasSeen(_ key: JSString) -> Bool {
        if plainKeys[..<plainCount].contains(key) { return true }
        if seenIndex == nil, seen.count > 16 { seenIndex = Set(seen) }
        return seenIndex?.contains(key) ?? seen.contains(key)
    }

    func next(using interpreter: JSInterpreter) throws -> JSValue? {
        while let current = holder {
            while index < keys.count {
                let key = keys[index]
                index += 1
                try interpreter.step()
                if let plainShape {
                    if current.shape === plainShape,
                        !plainShape.isDictionary || plainShape.mutationVersion == plainVersion
                    {
                        plainCount += 1
                        return .string(key)
                    }
                    self.plainShape = nil
                }
                guard let property = try interpreter.getOwnProperty(current, .string(key)) else { continue }
                if isFirst {
                    note(key)
                    if property.enumerable { return .string(key) }
                } else if !property.enumerable {
                    note(key)
                } else if !hasSeen(key) {
                    note(key)
                    return .string(key)
                }
            }
            holder = try interpreter.getPrototypeOf(current)
            isFirst = false
            plainShape = nil
            if let holder { try list(holder, using: interpreter) }
        }
        finish()
        return nil
    }
}

extension JSObject {
    /// Whether the string keys of the object are the names in its shape: it has no elements, no
    /// characters and no `length` of an array, and neither the host nor a proxy answers for it.
    fileprivate var storesAllNames: Bool {
        !isProxy && hostProperties == nil && elements.length == 0 && kind != .string && kind != .typedArray
            && kind != .array && !shape.flags.contains(.hasLazy)
    }
}

enum JSIterationSource {
    case keys(JSPropertyEnumeration)
    case values(JSIteratorRecord)

    init(_ subject: JSValue, isOf: Bool, using interpreter: JSInterpreter) throws {
        if isOf {
            self = .values(try interpreter.getIterator(subject))
        } else {
            self = .keys(try JSPropertyEnumeration(subject, using: interpreter))
        }
    }

    func next(using interpreter: JSInterpreter) throws -> JSValue? {
        switch self {
        case .keys(let keys): return try keys.next(using: interpreter)
        case .values(let record): return try interpreter.iteratorStep(record)
        }
    }
}

/// The right-hand side of a for-in/of loop sees uninitialized lexical names.
/// Each iteration binds the same pattern in a fresh environment.
struct JSIterationBinding {
    let target: JSPattern
    let mode: JSBindingMode
    let resource: JSVariableKind?
    let layout: JSLayoutToken
    private let names: [String]

    init(_ kind: JSVariableKind?, _ target: JSPattern, layout: JSLayoutToken) {
        self.target = target
        mode = JSBindingMode(kind)
        resource = kind?.isResource == true ? kind : nil
        self.layout = layout
        names = kind == .let || kind?.isConstant == true ? target.boundNames : []
    }

    func makeScope(_ interpreter: JSInterpreter, in parent: JSScope) -> JSScope {
        guard case .lexical = mode else { return parent }
        let scope = interpreter.makeScope(parent: parent)
        interpreter.setStaticLayout(scope, layout)
        layout.declareNames(in: scope) {
            for name in names {
                scope.bindings[name] = JSScope.Binding(value: .undefined, initialized: false, lexical: true)
            }
        }
        return scope
    }

    func bind(_ item: JSValue, using interpreter: JSInterpreter, in parent: JSScope) throws -> JSScope {
        let scope = makeScope(interpreter, in: parent)
        if let resource { try interpreter.addDisposableResource(item, kind: resource, in: scope) }
        try interpreter.bind(target, to: item, mode: mode, in: scope)
        return scope
    }
}

extension JSInterpreter {
    // MARK: Statements

    func executeList(_ statements: [JSStatement], in scope: JSScope) throws -> JSCompletion {
        // Most blocks and function bodies declare no disposable resources.
        do {
            let completion = try executeStatements(statements, in: scope)
            if scope.resources.isEmpty { return completion }
            return try disposeResources(in: scope, after: .success(completion))
        } catch {
            if scope.resources.isEmpty { throw error }
            return try disposeResources(in: scope, after: .failure(error))
        }
    }

    private func executeStatements(_ statements: [JSStatement], in scope: JSScope) throws -> JSCompletion {
        let count = statements.count
        if count == 1 { return try execute(statements[0], in: scope) }
        if count == 0 { return .normal(nil) }
        var value: JSValue?
        for index in 0..<count {
            switch try execute(statements[index], in: scope) {
            case .normal(let result): value = result ?? value
            case .breakTo(let label, let result): return .breakTo(label, result ?? value)
            case .continueTo(let label, let result): return .continueTo(label, result ?? value)
            case .returned(let result): return .returned(result)
            }
        }
        return .normal(value)
    }

    func execute(_ statement: JSStatement, in scope: JSScope, labels: [JSString] = []) throws -> JSCompletion
    {
        // Keep the source wrapper out of the large statement dispatch frame.
        // A location is metadata and must not consume another evaluation level.
        if case .located(let position, let body) = statement {
            return try at(position) { try executeStatement(body, in: scope, labels: labels) }
        }
        return try executeStatement(statement, in: scope, labels: labels)
    }

    private func executeStatement(
        _ statement: JSStatement,
        in scope: JSScope,
        labels: [JSString]
    ) throws -> JSCompletion {
        try step()

        switch statement {
        case .located: preconditionFailure("location already handled")
        case .empty, .debugger, .function: break
        case .moduleDefault, .classDeclaration, .variable: try executeDeclaration(statement, in: scope)
        case .expression(let expression): return .normal(try evaluate(expression, in: scope))
        case .block(let block): return try executeBlock(block, in: scope)
        case .return(let expression):
            guard let expression else { return .returned(.undefined) }
            return .returned(try evaluate(expression, in: scope))
        case .throw(let expression): throw JSThrow(value: try evaluate(expression, in: scope))
        case .if: return try executeIf(statement, in: scope)
        case .while, .doWhile, .for, .forIn, .break, .continue, .try, .switch, .labeled, .with:
            return try executeControlFlow(statement, in: scope, labels: labels)
        }
        return .normal(nil)
    }

    private func executeDeclaration(_ statement: JSStatement, in scope: JSScope) throws {
        switch statement {
        case .moduleDefault(let expression):
            scope.bindings["*default*"] = JSScope.Binding(value: try evaluate(expression, in: scope))
        case .classDeclaration(let node):
            guard let name = node.name else { return }
            scope.bindings[name] = JSScope.Binding(value: try evaluateClass(node, in: scope), lexical: true)
        case .variable(let kind, let declarators):
            let count = declarators.count
            for index in 0..<count {
                if declarators[index].pattern == nil {
                    try executeSimpleDeclaration(kind, declarators[index], in: scope)
                } else {
                    let pattern = declarators[index].pattern!
                    let initial =
                        try declarators[index].initializer.map { try evaluate($0, in: scope) } ?? .undefined
                    if try !bindFast(pattern, to: initial, mode: JSBindingMode(kind), in: scope) {
                        try bind(pattern, to: initial, mode: JSBindingMode(kind), in: scope)
                    }
                }
            }
        default: preconditionFailure("statement classification changed")
        }
    }

    /// Keep the larger loop and switch dispatch frame off the stack while executing a branch.
    private func executeIf(_ statement: JSStatement, in scope: JSScope) throws -> JSCompletion {
        // An `else if` chain runs as a loop so that its length does not consume statement depth.
        var current = statement
        while case .if(let condition, let consequent, let alternative) = current {
            if JSInterpreter.toBoolean(try evaluate(condition, in: scope)) {
                return completionValue(try execute(consequent, in: scope))
            }
            guard let alternative else { return .normal(.undefined) }
            current = alternative
            if case .if = current { try step() }
        }
        return completionValue(try execute(current, in: scope))
    }

    private func executeControlFlow(
        _ statement: JSStatement,
        in scope: JSScope,
        labels: [JSString]
    ) throws -> JSCompletion {
        switch statement {
        case .while(let condition, let body):
            var value: JSValue = .undefined
            while JSInterpreter.toBoolean(try evaluate(condition, in: scope)) {
                if case .exit(let completion) = loopStep(try execute(body, in: scope), labels, &value) {
                    return completion
                }
            }
            return .normal(value)
        case .doWhile(let body, let condition):
            var value: JSValue = .undefined
            repeat {
                if case .exit(let completion) = loopStep(try execute(body, in: scope), labels, &value) {
                    return completion
                }
            } while JSInterpreter.toBoolean(try evaluate(condition, in: scope))
            return .normal(value)
        case .for(let initializer, let test, let update, let body, let perIteration, let captures):
            return try executeFor(
                initializer,
                test,
                update,
                body,
                perIteration,
                captures: captures,
                in: scope,
                labels: labels
            )
        case .forIn(let kind, let target, let object, let body, let iteration, let layout):
            guard iteration != .awaitOf else { throw JSError.syntax("for-await-of requires async execution") }
            return try executeForIn(
                kind,
                target,
                object,
                body,
                isOf: iteration == .of,
                layout: layout,
                in: scope,
                labels: labels
            )
        case .break(let label): return .breakTo(label, nil)
        case .continue(let label): return .continueTo(label, nil)
        case .try(let block, let parameter, let handler, let finalizer):
            return try executeTry(block, parameter, handler, finalizer, in: scope)
        case .switch(let discriminant, let cases, let declarations, let cache):
            return try executeSwitch(discriminant, cases, declarations, cache: cache, in: scope)
        case .labeled(let label, let body):
            let completion = try execute(body, in: scope, labels: labels + [label])
            if case .breakTo(let target, let value) = completion, target == label {
                return .normal(value)
            }
            return completion
        case .with(let object, let body):
            let inner = try withScope(evaluate(object, in: scope), in: scope)
            return completionValue(try execute(body, in: inner))
        default: preconditionFailure("statement classification changed")
        }
    }

    func withScope(_ value: JSValue, in scope: JSScope) throws -> JSScope {
        let inner = makeScope(parent: scope)
        inner.object = try toObject(value)
        inner.isWith = true
        inner.hasWith = true
        return inner
    }

    /// `UpdateEmpty(completion, undefined)`.
    private func completionValue(_ completion: JSCompletion) -> JSCompletion {
        switch completion {
        case .normal(let value): return .normal(value ?? .undefined)
        case .breakTo(let label, let value): return .breakTo(label, value ?? .undefined)
        case .continueTo(let label, let value): return .continueTo(label, value ?? .undefined)
        case .returned: return completion
        }
    }

    /// Applies the completion of a loop body. `value` is the completion value of the loop so far.
    private func loopStep(_ completion: JSCompletion, _ labels: [JSString], _ value: inout JSValue)
        -> JSLoopStep
    {
        switch completion {
        case .normal(let result):
            if let result { value = result }
            return .proceed
        case .continueTo(let label, let result):
            if let result { value = result }
            if let label, !labels.contains(label) { return .exit(.continueTo(label, value)) }
            return .proceed
        case .breakTo(let label, let result):
            if let result { value = result }
            return .exit(label == nil ? .normal(value) : .breakTo(label, value))
        case .returned: return .exit(completion)
        }
    }

    /// Async function and generator bodies discard normal statement values but honor loop labels.
    func loopExit(_ result: Result<JSCompletion, Error>, labels: [JSString]) -> Result<JSCompletion, Error>? {
        guard case .success(let completion) = result else { return result }
        var value: JSValue = .undefined
        guard case .exit(let exit) = loopStep(completion, labels, &value) else { return nil }
        return .success(exit)
    }

    private func executeBlock(_ block: JSBlockNode, in scope: JSScope) throws -> JSCompletion {
        if block.declarations.isEmpty { return try executeStatements(block.statements, in: scope) }
        let inner = try blockScope(block, parent: scope)
        defer { recycleScopeIfUnregistered(inner) }
        return try executeList(block.statements, in: inner)
    }

    func lexicalScope(_ declarations: JSDeclarations, in scope: JSScope) -> JSScope {
        guard !declarations.isEmpty else { return scope }
        let inner = makeScope(parent: scope)
        setStaticLayout(inner, declarations.layout)
        declarations.layout.declareNames(in: inner) { instantiate(declarations, in: inner) }
        return inner
    }

    private func blockScope(_ block: JSBlockNode, parent scope: JSScope) throws -> JSScope {
        let inner = lexicalScope(block.declarations, in: scope)
        for node in block.declarations.functions where node.hoistsToVarScope {
            try hoist(node, from: inner, parent: scope)
        }
        return inner
    }

    /// Annex B.3.3: a function of a block also becomes the value of the enclosing `var`.
    private func hoist(_ node: JSFunctionNode, from inner: JSScope, parent scope: JSScope) throws {
        guard let name = node.name, let value = inner.bindings[name]?.value else { return }
        let variables = varScope(of: scope)
        if let object = variables.object {
            _ = try set(object, name, value, receiver: .object(object))
        } else {
            variables.declare(name, value)
        }
    }

    /// Runs the statements of a clause of a `switch` in which a function declares a variable too. The
    /// variable gets the function when its declaration is reached.
    private func executeHoisting(_ statements: [JSStatement], in inner: JSScope, parent scope: JSScope) throws
        -> JSCompletion
    {
        var value: JSValue?
        for statement in statements {
            var declaration = statement
            while case .located(_, let body) = declaration { declaration = body }
            if case .function(let node) = declaration, node.hoistsToVarScope {
                try hoist(node, from: inner, parent: scope)
                continue
            }
            switch try execute(statement, in: inner) {
            case .normal(let result): value = result ?? value
            case .breakTo(let label, let result): return .breakTo(label, result ?? value)
            case .continueTo(let label, let result): return .continueTo(label, result ?? value)
            case .returned(let result): return .returned(result)
            }
        }
        return .normal(value)
    }

    @inline(__always)
    private func executeSimpleDeclaration(
        _ kind: JSVariableKind,
        _ declarator: JSVariableDeclarator,
        in scope: JSScope
    ) throws {
        let name = declarator.name
        let packed = declarator.packed
        if kind == .var {
            guard let initializer = declarator.initializer else { return }
            if scope.isVarScope, scope.objectRaw == nil {
                var initial = try evaluate(initializer, in: scope)
                scope.bindValue(packed: packed, name: name, &initial)
                return
            }
            let identifier = JSIdentifier(name)
            let holder = try lookupRaw(identifier, in: scope)
            let initial = try evaluate(initializer, in: scope)
            try writeBinding(identifier, initial, inRaw: holder)
            return
        }
        var initialValue = try declarator.initializer.map { try evaluate($0, in: scope) } ?? .undefined
        if kind.isResource { try addDisposableResource(initialValue, kind: kind, in: scope) }
        scope.bindLexical(packed: packed, name: name, mutable: kind == .let, &initialValue)
    }

    /// A simple var resolves its binding before evaluating the initializer.
    /// A pattern instead consumes the initializer's value before resolving its targets.
    func declare(
        _ kind: JSVariableKind,
        _ declarator: JSVariableDeclarator,
        in scope: JSScope,
        value: () throws -> JSValue
    ) throws {
        if let pattern = declarator.pattern {
            try bind(
                pattern,
                to: value(),
                mode: JSBindingMode(kind),
                in: scope
            )
        } else if kind == .var {
            guard declarator.initializer != nil else { return }
            if scope.isVarScope, scope.objectRaw == nil {
                let initial = try value()
                if !scope.withBinding(
                    packed: declarator.packed,
                    name: declarator.name,
                    { $0.value = initial }
                ) {
                    scope.setBinding(
                        packed: declarator.packed,
                        name: declarator.name,
                        JSScope.Binding(value: initial)
                    )
                }
                return
            }
            let identifier = JSIdentifier(declarator.name)
            let holder = try lookupRaw(identifier, in: scope)
            try writeBinding(identifier, value(), inRaw: holder)
        } else {
            let initialValue = try value()
            if kind.isResource { try addDisposableResource(initialValue, kind: kind, in: scope) }
            scope.setBinding(
                packed: declarator.packed,
                name: declarator.name,
                JSScope.Binding(
                    value: initialValue,
                    mutable: kind == .let,
                    lexical: true
                )
            )
        }
    }

    func copyBindings(of scope: JSScope) -> JSScope {
        let copy = makeScope(parent: scope.parent)
        copy.layoutID = scope.layoutID
        copy.hasDynamicLayout = scope.hasDynamicLayout
        copy.copyBindings(of: scope)
        return copy
    }

    /// Fast-paths simple object (`const {x, y, z} = v`) and dense array (`const [a, b] = arr`)
    /// destructuring without allocating `JSDestructuring`, iterators, or `JSIdentifier` objects.
    /// Out of line so nested assignments do not reserve its stack space.
    @inline(never)
    private func bindFast(
        _ pattern: JSPattern,
        to value: JSValue,
        mode: JSBindingMode,
        in scope: JSScope
    ) throws -> Bool {
        let isLexical: Bool
        let mutable: Bool
        switch mode {
        case .lexical(let isMutable):
            isLexical = true
            mutable = isMutable
        case .parameter:
            isLexical = false
            mutable = true
        case .variable:
            guard scope.isVarScope, scope.objectRaw == nil else { return false }
            isLexical = false
            mutable = true
        case .assign:
            return false
        }
        switch pattern {
        case .object(let properties, rest: nil):
            for index in 0..<properties.count {
                guard case .fixed = properties[index].key,
                    properties[index].element.initializer == nil,
                    case .target(.identifier) = properties[index].element.pattern
                else { return false }
            }
            if JSInterpreter.isNullish(value) {
                throw JSError.type("cannot destructure \(value.description)")
            }
            for index in 0..<properties.count {
                guard case .fixed(let name) = properties[index].key,
                    case .target(.identifier(let identifier)) = properties[index].element.pattern
                else { preconditionFailure() }
                let packed = name.packedASCII
                var propertyValue = try getNamed(value, name, packed: packed)
                if isLexical {
                    scope.bindLexical(
                        packed: identifier.packed,
                        name: identifier.name,
                        mutable: mutable,
                        &propertyValue
                    )
                } else {
                    scope.bindValue(packed: identifier.packed, name: identifier.name, &propertyValue)
                }
            }
            return true
        case .array(let elements, rest: nil):
            guard let array = pristineArray(value, reading: elements.count) else { return false }
            let denseCount = array.elements.count
            for index in 0..<elements.count {
                guard let element = elements[index] else { continue }
                guard element.initializer == nil,
                    case .target(.identifier) = element.pattern
                else { return false }
            }
            for index in 0..<elements.count {
                guard let element = elements[index],
                    case .target(.identifier(let identifier)) = element.pattern
                else { continue }
                var item = index < denseCount ? array.elements[index] : .undefined
                if isLexical {
                    scope.bindLexical(
                        packed: identifier.packed,
                        name: identifier.name,
                        mutable: mutable,
                        &item
                    )
                } else {
                    scope.bindValue(packed: identifier.packed, name: identifier.name, &item)
                }
            }
            return true
        default:
            return false
        }
    }

    /// The array whose first `count` values its unmodified iterator would produce from
    /// dense storage, or nil when iteration could run other code.
    func pristineArray(_ value: JSValue, reading count: Int) -> JSObject? {
        guard case .object(let array) = value,
            array.kind == .array,
            !array.isProxy,
            array.prototype === arrayPrototype,
            !array.hasStoredSymbols,
            let arrayValues,
            case .object(let iteratorMethod)? = data(
                of: arrayPrototype,
                .symbol(symbols.iterator),
                &executionState.pointee.arrayIterator
            ),
            iteratorMethod === arrayValues,
            originalArrayIteratorNext != nil,
            count <= array.elements.count || array.elements.isComplete
        else { return nil }
        return array
    }

    private func executeFor(
        _ initializer: JSStatement?,
        _ test: JSExpression?,
        _ update: JSExpression?,
        _ body: JSStatement,
        _ perIteration: [JSLexicalName],
        captures: Bool,
        in scope: JSScope,
        labels: [JSString]
    ) throws -> JSCompletion {
        var loopScope = scope
        let ownsLoopScope = !perIteration.isEmpty
        if ownsLoopScope {
            loopScope = makeScope(parent: scope)
            let layout = perIteration[0].layout
            setStaticLayout(loopScope, layout)
            layout.declareNames(in: loopScope) {
                for lexical in perIteration {
                    loopScope.setBinding(
                        named: lexical.name,
                        JSScope.Binding(
                            value: .undefined,
                            initialized: false,
                            mutable: !lexical.isConstant,
                            lexical: true
                        )
                    )
                }
            }
        }
        defer {
            if ownsLoopScope { recycleScopeIfUnregistered(loopScope) }
        }
        if let initializer, initializer.isResourceDeclaration {
            let result = Result {
                _ = try execute(initializer, in: loopScope)
                return try executeFor(
                    nil,
                    test,
                    update,
                    body,
                    [],
                    captures: false,
                    in: loopScope,
                    labels: labels
                )
            }
            return try disposeResources(in: loopScope, after: result)
        }
        if let initializer { _ = try execute(initializer, in: loopScope) }
        // Each iteration gets a fresh copy of the loop's lexical bindings for closures to capture.
        if captures {
            let copy = copyBindings(of: loopScope)
            recycleScopeIfUnregistered(loopScope)
            loopScope = copy
        } else if let test, let update,
            let completion = try executeNumericFor(
                test,
                update,
                body,
                in: loopScope,
                labels: labels
            )
        {
            return completion
        }
        var value: JSValue = .undefined
        while true {
            if let test, !JSInterpreter.toBoolean(try evaluate(test, in: loopScope)) { break }
            if case .exit(let completion) = loopStep(try execute(body, in: loopScope), labels, &value) {
                return completion
            }
            if captures {
                let copy = copyBindings(of: loopScope)
                recycleScopeIfUnregistered(loopScope)
                loopScope = copy
            }
            if let update { _ = try evaluate(update, in: loopScope) }
        }
        return .normal(value)
    }

    /// Fast-paths simple numeric loops (`for (let i = 0; i < n; i++)`) by checking
    /// and updating the counter directly in its cached declarative binding slot.
    /// Returns nil when the loop shape is not eligible or falls back mid-loop.
    private func executeNumericFor(
        _ test: JSExpression,
        _ update: JSExpression,
        _ body: JSStatement,
        in loopScope: JSScope,
        labels: [JSString]
    ) throws -> JSCompletion? {
        guard case .binary(.identifier(let loopId), let operation, let limitExpr) = test,
            case .update(.identifier(let updateId), let delta, _) = update,
            loopId.name == updateId.name,
            loopId.packed != nil
        else { return nil }
        switch operation {
        case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual,
            .strictlyNotEqual, .looselyNotEqual:
            break
        default:
            return nil
        }
        let constLimit: Double?
        let limitId: JSIdentifier?
        switch limitExpr {
        case .literal(.number(let number)):
            constLimit = number
            limitId = nil
        case .identifier(let identifier) where identifier.packed != nil:
            constLimit = nil
            limitId = identifier
        default:
            return nil
        }
        guard let holderRaw = try lookupRaw(loopId, in: loopScope) else { return nil }
        let holder = Unmanaged<JSScope>.fromOpaque(holderRaw).takeUnretainedValue()
        guard holder.objectRaw == nil, !holder.hasWith, !loopScope.hasWith,
            loopId.cachedScopeRaw == holderRaw, loopId.cachedSlot >= 0
        else { return nil }
        let counterSlot = loopId.cachedSlot
        let epoch = bindingEpoch
        var value: JSValue = .undefined
        while true {
            guard bindingEpoch == epoch,
                case .number(let current)? = holder.cachedBindingValue(
                    slot: counterSlot,
                    identifier: loopId
                )
            else {
                return try continueForLoop(
                    value: value,
                    test: test,
                    update: update,
                    body: body,
                    in: loopScope,
                    labels: labels
                )
            }
            let limit: Double
            if let constLimit {
                limit = constLimit
            } else if let limitId, let dynamicLimit = cachedNumber(limitId, in: loopScope) {
                limit = dynamicLimit
            } else {
                return try continueForLoop(
                    value: value,
                    test: test,
                    update: update,
                    body: body,
                    in: loopScope,
                    labels: labels
                )
            }
            try step()
            let keepGoing: Bool
            switch operation {
            case .lessThan: keepGoing = current < limit
            case .lessThanOrEqual: keepGoing = current <= limit
            case .greaterThan: keepGoing = current > limit
            case .greaterThanOrEqual: keepGoing = current >= limit
            case .strictlyNotEqual, .looselyNotEqual: keepGoing = current != limit
            default: keepGoing = false
            }
            if !keepGoing { return .normal(value) }
            if case .exit(let completion) = loopStep(try execute(body, in: loopScope), labels, &value) {
                return completion
            }
            try step()
            if bindingEpoch != epoch
                || holder.incrementCachedBinding(
                    slot: counterSlot,
                    identifier: loopId,
                    delta: delta,
                    prefix: true
                ) == nil
            {
                _ = try evaluate(update, in: loopScope)
                return try continueForLoop(
                    value: value,
                    test: test,
                    update: update,
                    body: body,
                    in: loopScope,
                    labels: labels
                )
            }
        }
    }

    private func continueForLoop(
        value initialValue: JSValue,
        test: JSExpression,
        update: JSExpression,
        body: JSStatement,
        in loopScope: JSScope,
        labels: [JSString]
    ) throws -> JSCompletion {
        var value = initialValue
        while JSInterpreter.toBoolean(try evaluate(test, in: loopScope)) {
            if case .exit(let completion) = loopStep(try execute(body, in: loopScope), labels, &value) {
                return completion
            }
            _ = try evaluate(update, in: loopScope)
        }
        return .normal(value)
    }

    private func executeForIn(
        _ kind: JSVariableKind?,
        _ target: JSPattern,
        _ objectExpression: JSExpression,
        _ body: JSStatement,
        isOf: Bool,
        layout: JSLayoutToken,
        in scope: JSScope,
        labels: [JSString]
    ) throws -> JSCompletion {
        let binding = JSIterationBinding(kind, target, layout: layout)
        let subject = try evaluate(objectExpression, in: binding.makeScope(self, in: scope))
        var value: JSValue = .undefined

        func iteration(_ item: JSValue) throws -> JSCompletion {
            let inner = try binding.bind(item, using: self, in: scope)
            guard binding.resource != nil else { return try execute(body, in: inner) }
            return try disposeResources(in: inner, after: Result { try execute(body, in: inner) })
        }

        let source = try JSIterationSource(subject, isOf: isOf, using: self)
        while let item = try source.next(using: self) {
            let result = Result { try iteration(item) }
            if let exit = try iterationExit(result, source, labels, &value) { return exit }
        }
        return .normal(value)
    }

    /// A normal completion or matching continue advances the iterator. All script
    /// exits close it, with an original throw taking precedence over a close error.
    func iterationExit(
        _ result: Result<JSCompletion, Error>,
        _ source: JSIterationSource,
        _ labels: [JSString],
        _ value: inout JSValue
    ) throws -> JSCompletion? {
        guard case .values(let record) = source else {
            if case .exit(let exit) = loopStep(try result.get(), labels, &value) { return exit }
            return nil
        }
        if case .failure(let abrupt as JSGeneratorReturn) = result {
            try iteratorClose(record)
            throw abrupt
        }
        let completion = try closingOnThrow(record) { try result.get() }
        guard case .exit(let exit) = loopStep(completion, labels, &value) else { return nil }
        try iteratorClose(record)
        return exit
    }

    private func executeTry(
        _ block: JSBlockNode,
        _ parameter: JSPattern?,
        _ handler: JSBlockNode?,
        _ finalizer: JSBlockNode?,
        in scope: JSScope
    ) throws -> JSCompletion {
        if handler == nil, finalizer == nil { return try executeBlock(block, in: scope) }
        var completion = JSCompletion.normal(nil)
        var pending: Error?
        do {
            completion = try executeBlock(block, in: scope)
        } catch {
            // Exhausted budgets and host failures are not observable by the script.
            guard let thrown = catchValue(for: error) else { throw error }
            if let handler {
                let handlerScope = makeCatchScope(for: parameter, in: scope)
                setStaticLayout(handlerScope, handler.catchLayout())
                do {
                    if let parameter {
                        try bind(parameter, to: thrown, mode: .parameter, in: handlerScope)
                    }
                    completion = try executeBlock(handler, in: handlerScope)
                } catch { pending = error }
            } else {
                pending = error
            }
        }
        if let finalizer {
            if let pending, catchValue(for: pending) == nil { throw pending }
            let unwinding = sourceStack?.unwinding
            let final = try executeBlock(finalizer, in: scope)
            sourceStack?.unwinding = unwinding
            if case .normal = final {} else { return completionValue(final) }
        }
        if let pending { throw pending }
        return completionValue(completion)
    }

    func makeCatchScope(for parameter: JSPattern?, in parent: JSScope) -> JSScope {
        let handlerScope = makeScope(parent: parent)
        if let parameter {
            handlerScope.isCatchParameter = parameter.isIdentifier
            for name in parameter.boundNames {
                handlerScope.bindings[name] = JSScope.Binding(value: .undefined, initialized: false)
            }
        }
        return handlerScope
    }

    private func executeSwitch(
        _ discriminant: JSExpression,
        _ cases: [JSSwitchCase],
        _ declarations: JSDeclarations,
        cache: JSSwitchCache,
        in scope: JSScope
    ) throws -> JSCompletion {
        let subject = try evaluate(discriminant, in: scope)
        let inner = lexicalScope(declarations, in: scope)
        let start: Int?
        switch cache.match(cases: cases, subject: subject) {
        case .fallback:
            var search = JSSwitchSearch(cases)
            while let test = search.nextTest() {
                if case .literal(let value) = test {
                    if search.matches(value, subject: subject) { break }
                } else if search.matches(try evaluate(test, in: inner), subject: subject) {
                    break
                }
            }
            start = search.start
        case .start(let index):
            start = index
        }
        guard let start else { return .normal(.undefined) }
        var value: JSValue = .undefined
        let hoists = declarations.functions.contains(where: \.hoistsToVarScope)
        for clause in cases[start...] {
            let completion =
                hoists
                ? try executeHoisting(clause.body, in: inner, parent: scope)
                : try executeStatements(clause.body, in: inner)
            switch completion {
            case .normal(let result): value = result ?? value
            case .breakTo(let label, let result):
                return label == nil ? .normal(result ?? value) : .breakTo(label, result ?? value)
            case .continueTo(let label, let result): return .continueTo(label, result ?? value)
            case .returned(let result): return .returned(result)
            }
        }
        return .normal(value)
    }

    // MARK: Expressions

    private func withCachedIdentifierValue<T>(
        _ identifier: JSIdentifier,
        in scope: JSScope,
        _ body: (UnsafeMutablePointer<JSScope.Binding>) -> T
    ) -> T? {
        if scope.objectRaw == nil, !scope.hasWith, identifier.packed != nil,
            identifier.cachedScopeRaw == Unmanaged.passUnretained(scope).toOpaque()
        {
            return scope.cachedBinding(slot: identifier.cachedSlot, identifier: identifier).map(body)
        }
        if let resolved = fastCachedStaticResolution(identifier, in: scope), resolved.slot >= 0 {
            let target = Unmanaged<JSScope>.fromOpaque(resolved.raw).takeUnretainedValue()
            return target.cachedBinding(slot: resolved.slot, identifier: identifier).map(body)
        }
        return nil
    }

    private func cachedNumber(_ identifier: JSIdentifier, in scope: JSScope) -> Double? {
        let result: Double?? = withCachedIdentifierValue(identifier, in: scope) { pointer in
            if case .number(let number) = pointer.pointee.value { return number }
            return nil
        }
        return result ?? nil
    }

    /// Evaluates side-effect-free numeric expressions directly from local
    /// bindings without retaining their values.
    private func evaluateNumericBorrowed(_ expression: JSExpression, in scope: JSScope) -> Double? {
        switch expression {
        case .literal(.number(let number)): return number
        case .identifier(let identifier): return cachedNumber(identifier, in: scope)
        case .unary(let operation, let operand):
            guard let value = evaluateNumericBorrowed(operand, in: scope) else { return nil }
            switch operation {
            case .plus: return value
            case .minus: return -value
            case .bitwiseNot: return Double(~JSNumber.toInt32(value))
            default: return nil
            }
        case .binary(let left, let operation, let right):
            guard let x = evaluateNumericBorrowed(left, in: scope),
                let y = evaluateNumericBorrowed(right, in: scope),
                case .number(let number)? = applyNumericBinary(operation, x, y)
            else { return nil }
            return number
        default: return nil
        }
    }

    private func applyNumericBinary(_ operation: JSBinaryOperator, _ x: Double, _ y: Double) -> JSValue? {
        switch operation {
        case .add: return .number(x + y)
        case .subtract: return .number(x - y)
        case .multiply: return .number(x * y)
        case .divide: return .number(x / y)
        case .remainder: return .number(x.truncatingRemainder(dividingBy: y))
        case .power: return .number(JSNumber.power(x, y))
        case .bitwiseAnd: return .number(Double(JSNumber.toInt32(x) & JSNumber.toInt32(y)))
        case .bitwiseOr: return .number(Double(JSNumber.toInt32(x) | JSNumber.toInt32(y)))
        case .bitwiseXor: return .number(Double(JSNumber.toInt32(x) ^ JSNumber.toInt32(y)))
        case .leftShift: return .number(Double(JSNumber.toInt32(x) << (JSNumber.toUint32(y) & 31)))
        case .rightShift: return .number(Double(JSNumber.toInt32(x) >> (JSNumber.toUint32(y) & 31)))
        case .unsignedRightShift:
            return .number(Double(JSNumber.toUint32(x) >> (JSNumber.toUint32(y) & 31)))
        case .lessThan: return .boolean(x < y)
        case .greaterThan: return .boolean(x > y)
        case .lessThanOrEqual: return .boolean(x <= y)
        case .greaterThanOrEqual: return .boolean(x >= y)
        case .looselyEqual, .strictlyEqual: return .boolean(x == y)
        case .looselyNotEqual, .strictlyNotEqual: return .boolean(x != y)
        default: return nil
        }
    }

    private func simpleNumericOperand(_ expression: JSExpression, in scope: JSScope) -> Double? {
        switch expression {
        case .literal(.number(let number)): return number
        case .identifier(let identifier): return cachedNumber(identifier, in: scope)
        default: return nil
        }
    }

    private func evaluateBorrowedBinary(
        _ left: JSExpression,
        _ operation: JSBinaryOperator,
        _ right: JSExpression,
        in scope: JSScope
    ) -> JSValue? {
        guard let x = simpleNumericOperand(left, in: scope),
            let y = simpleNumericOperand(right, in: scope)
        else { return nil }
        return applyNumericBinary(operation, x, y)
    }

    private func numericElementIndexBorrowed(_ expression: JSExpression, in scope: JSScope) -> Int? {
        guard let number = evaluateNumericBorrowed(expression, in: scope),
            number >= 0, number < 4_294_967_295, number.rounded(.towardZero) == number
        else { return nil }
        return Int(number)
    }

    /// Evaluates a value expression that only reads cached local bindings and
    /// literals, so a borrowed base value remains valid across it.
    private func evaluatePureValue(_ expression: JSExpression, in scope: JSScope) -> JSValue? {
        switch expression {
        case .literal(let value): return value
        case .identifier(let identifier):
            return withCachedIdentifierValue(identifier, in: scope) { $0.pointee.value }
        case .unary, .binary:
            if let number = evaluateNumericBorrowed(expression, in: scope) {
                return .number(number)
            }
            return nil
        default: return nil
        }
    }

    func evaluate(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        try step()
        switch expression {
        case .literal(let value):
            return value
        case .identifier(let identifier):
            if scope.objectRaw == nil, !scope.hasWith,
                identifier.cachedScopeRaw == Unmanaged.passUnretained(scope).toOpaque(),
                identifier.cachedSlot >= 0,
                let value = scope.cachedBindingValue(slot: identifier.cachedSlot, identifier: identifier)
            {
                return value
            }
            return try readIdentifier(identifier, in: scope)
        case .binary, .conditional, .sequence:
            return try evaluateControlExpression(expression, in: scope)
        case .assignment, .update, .destructure:
            return try evaluateAssignmentExpression(expression, in: scope)
        case .member, .optionalMember, .optionalChain:
            return try evaluateMemberExpression(expression, in: scope)
        case .call, .optionalCall, .new, .dynamicImport:
            return try evaluateCallExpression(expression, in: scope)
        case .unary, .function, .await, .yield, .yieldStar:
            return try evaluateFunctionExpression(expression, in: scope)
        case .array, .object:
            return try evaluateArrayOrObjectExpression(expression, in: scope)
        case .this, .class, .superMember, .superCall, .newTarget, .importMeta, .regExp:
            return try evaluateTerminal(expression, in: scope)
        case .privateMember, .optionalPrivateMember, .privateIn:
            return try evaluatePrivate(expression, in: scope)
        case .template: return try evaluateTemplate(expression, in: scope)
        case .taggedTemplate: return try evaluateTaggedTemplate(expression, in: scope)
        case .spread: throw JSError.syntax("unexpected spread element")
        }
    }

    private func evaluateControlExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .binary(let left, let operation, let right):
            if let borrowed = evaluateBorrowedBinary(left, operation, right, in: scope) {
                return borrowed
            }
            let leftValue = try evaluate(left, in: scope)
            switch operation {
            case .logicalAnd:
                return JSInterpreter.toBoolean(leftValue) ? try evaluate(right, in: scope) : leftValue
            case .logicalOr:
                return JSInterpreter.toBoolean(leftValue) ? leftValue : try evaluate(right, in: scope)
            case .nullishCoalescing:
                return JSInterpreter.isNullish(leftValue) ? try evaluate(right, in: scope) : leftValue
            default:
                let rightValue = try evaluate(right, in: scope)
                if case .number(let x) = leftValue, case .number(let y) = rightValue,
                    let result = applyNumericBinary(operation, x, y)
                {
                    return result
                }
                return try applyBinary(operation, leftValue, rightValue)
            }
        case .conditional(let condition, let consequent, let alternative):
            return JSInterpreter.toBoolean(try evaluate(condition, in: scope))
                ? try evaluate(consequent, in: scope) : try evaluate(alternative, in: scope)
        case .sequence(let expressions):
            var value: JSValue = .undefined
            for expression in expressions { value = try evaluate(expression, in: scope) }
            return value
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluateAssignmentExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue
    {
        switch expression {
        case .assignment(let target, let operation, let value):
            return try evaluateAssignment(target, operation, value, in: scope)
        case .update(let target, let delta, let prefix):
            return try evaluateUpdate(target, delta: delta, prefix: prefix, in: scope)
        case .destructure(let pattern, let source):
            let value = try evaluate(source, in: scope)
            if try !bindFast(pattern, to: value, mode: .assign, in: scope) {
                try bind(pattern, to: value, mode: .assign, in: scope)
            }
            return value
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluateFunctionExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .unary(let operation, let operand):
            return try evaluateUnary(operation, operand, in: scope)
        case .function(let node):
            return .object(makeFunction(node, scope: scope))
        case .await, .yield, .yieldStar:
            throw JSError.syntax("await/yield outside its function")
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluateArrayOrObjectExpression(_ expression: JSExpression, in scope: JSScope) throws
        -> JSValue
    {
        if case .object(let properties) = expression,
            properties.allSatisfy({ property in
                guard case .fixed = property.key else { return false }
                return property.value.isLeafArgument
            })
        {
            let object = makeObject()
            object.reserveSlots(properties.count)
            for property in properties {
                guard case .fixed(let name) = property.key else { preconditionFailure() }
                let value = try evaluate(property.value, in: scope)
                try define(property, on: object, key: .string(name), value: value)
            }
            return .object(object)
        }
        guard case .array(let elements) = expression else {
            return try evaluateListExpression(expression, in: scope)
        }
        for element in elements {
            guard let element else { continue }
            switch element {
            case .array, .object, .spread, .call, .optionalCall, .new, .taggedTemplate:
                return try evaluateListExpression(expression, in: scope)
            default: break
            }
        }
        let array = makeArray()
        array.reserveElements(elements.count)
        var dense = true
        for element in elements {
            guard let element else {
                dense = false
                array.arrayLength += 1
                continue
            }
            let value = try evaluate(element, in: scope)
            if dense {
                array.appendElement(value)
            } else {
                array.defineOwn(String(array.arrayLength), JSProperty(slot: .data(value)))
            }
        }
        return .object(array)
    }

    private func evaluateTerminal(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .literal(let value): return value
        case .identifier(let identifier): return try readIdentifier(identifier, in: scope)
        case .this: return try thisValue(in: scope)
        case .importMeta: return try importMeta(in: scope)
        case .class(let node): return try evaluateClass(node, in: scope)
        case .superMember(let key):
            let reference = try superReference(key, in: scope)
            return try getSuper(reference, try toPropertyKey(reference.key))
        case .superCall(let arguments): return try callSuper(arguments, in: scope)
        case .newTarget: return newTarget(in: scope)
        case .regExp(let pattern):
            if !pattern.isCompiled { try compileRegExpLiteral(pattern) }
            return .object(makeRegExp(pattern))
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluatePrivate(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .privateMember(let object, let name):
            return try privateGet(try evaluate(object, in: scope), try privateName(name, in: scope))
        case .optionalPrivateMember(let object, let name):
            let base = try evaluate(object, in: scope)
            if JSInterpreter.isNullish(base) { throw JSOptionalChainExit() }
            return try privateGet(base, try privateName(name, in: scope))
        case .privateIn(let name, let object):
            let value = try evaluate(object, in: scope)
            return try hasPrivate(privateName(name, in: scope), in: value)
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluateTemplate(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        guard case .template(let strings, let expressions) = expression else {
            preconditionFailure("expression classification changed")
        }
        var result = strings.first ?? ""
        for (index, expression) in expressions.enumerated() {
            try appendSubstitution(evaluate(expression, in: scope), suffix: strings[index + 1], to: &result)
        }
        return .string(result)
    }

    func appendSubstitution(_ value: JSValue, suffix: JSString, to result: inout JSString) throws {
        result = result.appending(try toJSString(value), suffix)
        guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
            throw JSError.range("invalid string length")
        }
    }

    private func evaluateTaggedTemplate(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        guard case .taggedTemplate(let tag, let site, let expressions) = expression else {
            preconditionFailure("expression classification changed")
        }
        let (function, receiver) = try evaluateCallee(tag, in: scope)
        let strings = templateObject(for: site)
        let values = try expressions.map { try evaluate($0, in: scope) }
        guard JSInterpreter.isCallable(function) else {
            throw JSError.type("\(JSInterpreter.describe(tag)) is not a function")
        }
        return try call(function, this: receiver, [.object(strings)] + values)
    }

    private func importAttributes(_ options: JSValue) throws -> [JSModuleRequest.Attribute] {
        if case .undefined = options { return [] }
        guard case .object(let object) = options else { throw JSError.type("expected import options object") }
        let attributes = try get(object, "with")
        if case .undefined = attributes { return [] }
        guard case .object(let source) = attributes else {
            throw JSError.type("expected import attributes object")
        }

        // EnumerableOwnProperties reads the values before checking their types.
        var entries: [(JSString, JSValue)] = []
        for key in try ownStringKeys(source) {
            try step()
            guard try getOwnProperty(source, .string(key))?.enumerable == true else { continue }
            entries.append((key, try get(source, .string(key))))
        }
        return try entries.map { key, value -> JSModuleRequest.Attribute in
            guard case .string(let text) = value else {
                throw JSError.type("expected string import attribute")
            }
            return .init(key: key, value: text)
        }.sorted { $0.key.precedes($1.key) }
    }

    func dynamicImport(
        _ specifier: JSValue,
        options: JSValue?
    ) throws -> JSValue {
        let capability = newPromiseCapability()
        do {
            let request = JSModuleRequest(
                specifier: try toJSString(specifier),
                attributes: try importAttributes(options ?? .undefined)
            )
            _ = try request.moduleType(dynamic: true)
            guard let handler = dynamicImportHandler else {
                throw JSError.type("dynamic import is not supported by this host")
            }
            try resolvePromise(
                capability.promise,
                with: handler(
                    JSDynamicImportRequest(request: request, referrer: activeReferrer ?? .script(nil))
                )
            )
        } catch {
            let reason =
                catchValue(for: error)
                ?? .object(makeError("TypeError", "dynamic import failed: \(error)"))
            try rejectPromise(capability.promise, reason: reason)
        }
        return .object(capability.promise)
    }

    private func evaluateMemberExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .member(let object, let key, let packed):
            if case .identifier(let identifier) = object, !key.isLiteralString {
                let borrowed: JSValue?? = withCachedIdentifierValue(identifier, in: scope) {
                    pointer -> JSValue? in
                    guard case .object(let baseObject) = pointer.pointee.value,
                        let index = self.numericElementIndexBorrowed(key, in: scope)
                    else { return nil }
                    if baseObject.kind == .array, !baseObject.isProxy,
                        index < baseObject.elements.count
                    {
                        return baseObject.elements[index]
                    }
                    if baseObject.kind == .typedArray, let view = baseObject.typedArray,
                        !view.isOutOfBounds, index < view.length
                    {
                        return try? view.elementKind.read(
                            from: view.buffer,
                            at: view.byteOffset + index * view.elementKind.byteWidth
                        )
                    }
                    return nil
                }
                if let value = borrowed ?? nil { return value }
            }
            let base = try evaluate(object, in: scope)
            if case .literal(.string(let name)) = key, !JSInterpreter.isNullish(base) {
                return try getNamed(base, name, packed: packed)
            }
            let keyValue = try evaluate(key, in: scope)
            if let value = try fastGetElement(base, keyValue) { return value }
            return try getValue(base, try propertyKey(keyValue, of: base))
        case .optionalMember(let object, let key):
            let base = try evaluate(object, in: scope)
            if JSInterpreter.isNullish(base) { throw JSOptionalChainExit() }
            let keyValue = try evaluate(key, in: scope)
            if let value = try fastGetElement(base, keyValue) { return value }
            return try getValue(base, try toPropertyKey(keyValue))
        case .optionalChain(let chain):
            do { return try evaluate(chain, in: scope) } catch is JSOptionalChainExit { return .undefined }
        default: preconditionFailure("expression classification changed")
        }
    }

    private func resolveDirectCallee(
        _ callee: JSExpression,
        in scope: JSScope
    ) throws -> (function: JSValue, receiver: JSValue) {
        if case .identifier(let identifier) = callee, !scope.hasWith {
            try step()
            return (try readIdentifier(identifier, in: scope), .undefined)
        }
        if case .member(let objectExpr, let keyExpr, _) = callee,
            case .identifier(let identifier) = objectExpr,
            !keyExpr.isLiteralString
        {
            let borrowed: JSObject?? = withCachedIdentifierValue(identifier, in: scope) {
                pointer -> JSObject? in
                guard case .object(let baseObject) = pointer.pointee.value, !baseObject.isProxy,
                    baseObject.kind == .array,
                    let index = self.numericElementIndexBorrowed(keyExpr, in: scope),
                    index < baseObject.elements.count,
                    case .object(let fnObj) = baseObject.elements[index],
                    let node = fnObj.scriptFunction?.node.takeUnretainedValue()
                else { return nil }
                guard node.isDirectCallable, node.isReceiverIndependent else { return nil }
                return fnObj
            }
            if let fnObj = borrowed ?? nil {
                try step()
                return (.object(fnObj), .undefined)
            }
        }
        return try evaluateCallee(callee, in: scope)
    }

    private func evaluateCall(
        _ callee: JSExpression,
        _ operands: JSCallArguments,
        in scope: JSScope
    ) throws -> JSValue {
        let (function, receiver) = try resolveDirectCallee(callee, in: scope)
        let arguments = operands.expressions
        if operands.canPassDirectly,
            case .object(let object) = function,
            let target = object.scriptFunction
        {
            let node = target.node.takeUnretainedValue()
            if node.isDirectCallable, !(object === evalFunction && isEvalCallee(callee)) {
                let closure = target.closure.takeUnretainedValue()
                if !closure.hasWith, let code = try compiledCode(for: node) {
                    return try callCompiled(code, function: object, this: receiver, arguments, in: scope)
                }
                try requireTree(of: node)
                let calleeScope = try prepareDirectCallScope(
                    arguments,
                    node: node,
                    closure: closure,
                    function: object,
                    this: receiver,
                    in: scope
                )
                return try runSimpleUserBody(node, scope: calleeScope)
            }
        }
        if arguments.count == 1, let result = try matchLiteral(function, receiver, arguments[0]) {
            return result
        }
        let values = try evaluateArguments(operands, in: scope)
        return try invoke(callee, function: function, this: receiver, arguments: values, in: scope)
    }

    /// Evaluates arguments into the registers of the function they are for.
    @inline(never)
    private func callCompiled(
        _ code: JSBytecode,
        function: JSObject,
        this: JSValue,
        _ arguments: [JSExpression],
        in scope: JSScope
    ) throws -> JSValue {
        try run(code, function, count: arguments.count) { registers in
            for index in 0..<arguments.count {
                (registers + index).initialize(to: try evaluate(arguments[index], in: scope))
            }
            return this
        }
    }

    /// Evaluates up to 4 direct arguments in its own frame so the argument locals
    /// are popped off the native stack before entering the callee body.
    @inline(never)
    private func prepareDirectCallScope(
        _ arguments: [JSExpression],
        node: JSFunctionNode,
        closure: JSScope,
        function: JSObject?,
        this: JSValue,
        in scope: JSScope
    ) throws -> JSScope {
        let count = arguments.count
        let arg0 = count > 0 ? try evaluate(arguments[0], in: scope) : .undefined
        let arg1 = count > 1 ? try evaluate(arguments[1], in: scope) : .undefined
        let arg2 = count > 2 ? try evaluate(arguments[2], in: scope) : .undefined
        let arg3 = count > 3 ? try evaluate(arguments[3], in: scope) : .undefined
        try checkStack()
        guard executionState.pointee.callDepth < limits.maximumCallDepth else {
            throw JSError.range("maximumCallDepth reached")
        }
        return try prepareSimpleUserDirect(
            node,
            closure: closure,
            function: function,
            this: this,
            argCount: count,
            arg0: arg0,
            arg1: arg1,
            arg2: arg2,
            arg3: arg3
        )
    }

    private func evaluateCallExpression(_ expression: JSExpression, in scope: JSScope) throws -> JSValue {
        switch expression {
        case .call(let callee, let arguments, let position):
            if executionState.pointee.hasSourceStack, let position, let sourceStack {
                return try sourceStack.at(position) {
                    try evaluateCall(callee, arguments, in: scope)
                }
            }
            return try evaluateCall(callee, arguments, in: scope)
        case .optionalCall(let callee, let arguments, let position):
            return try at(position) {
                let (function, receiver) = try evaluateCallee(callee, in: scope)
                if JSInterpreter.isNullish(function) { throw JSOptionalChainExit() }
                return try call(function, this: receiver, try evaluateList(arguments, in: scope))
            }
        case .new(let callee, let arguments):
            return try evaluateConstruction(callee, arguments, in: scope)
        case .dynamicImport(let specifier, let options):
            return try dynamicImport(
                try evaluate(specifier, in: scope),
                options: try options.map { try evaluate($0, in: scope) }
            )
        default: preconditionFailure("expression classification changed")
        }
    }

    private func evaluateConstruction(
        _ callee: JSExpression,
        _ arguments: [JSExpression],
        in scope: JSScope
    ) throws -> JSValue {
        // An anonymous inline constructor cannot escape through a name.
        // If its body cannot observe the function or receiver and returns
        // an object, enter the ordinary call frame directly. Still charge
        // the callee expression and evaluate arguments in the caller.
        if case .function(let node) = callee, node.isOrdinaryConstructor,
            !node.bindsOwnName, node.returnsObjectWithoutReceiver,
            arguments.count <= 4, !arguments.contains(where: \.isSpread)
        {
            try step()
            let calleeScope = try prepareDirectCallScope(
                arguments,
                node: node,
                closure: scope,
                function: nil,
                this: .undefined,
                in: scope
            )
            return try runSimpleUserBody(node, scope: calleeScope)
        }
        let constructor = try evaluate(callee, in: scope)
        let values = try evaluateList(arguments, in: scope)
        return try construct(callee, constructor: constructor, arguments: values)
    }

    func construct(_ callee: JSExpression, constructor: JSValue, arguments: [JSValue]) throws -> JSValue {
        guard case .object(let object) = constructor, JSInterpreter.isConstructor(object) else {
            throw JSError.type("\(JSInterpreter.describe(callee)) is not a constructor")
        }
        return try construct(object, arguments)
    }

    @inline(__always)
    private func isEvalCallee(_ callee: JSExpression) -> Bool {
        if case .identifier(let identifier) = callee { return identifier.name == "eval" }
        return false
    }

    func invoke(
        _ callee: JSExpression,
        function: JSValue,
        this receiver: JSValue,
        arguments values: [JSValue],
        in scope: JSScope
    ) throws -> JSValue {
        if case .identifier(let identifier) = callee, identifier.name == "eval",
            case .object(let object) = function, object === evalFunction
        {
            return try performEval(values.at(0), callerScope: scope)
        }
        // A resolved intrinsic already carries its entry point. Direct eval
        // above and the proxy, bound and user call paths stay distinct.
        if case .object(let object) = function, let body = object.builtinBody {
            try checkStack()
            return try values.withUnsafeBufferPointer { try body(self, receiver, $0, nil) }
        }
        guard JSInterpreter.isCallable(function) else {
            throw JSError.type("\(JSInterpreter.describe(callee)) is not a function")
        }
        return try call(function, this: receiver, values)
    }

    /// `GetTemplateObject`: the frozen strings array of a tagged template, created once per site.
    func templateObject(for site: JSTemplateSite) -> JSObject {
        if let object = site.object { return object }
        let strings = makeArray(site.cooked.map { $0.map(JSValue.string) ?? .undefined })
        let raw = makeArray(site.raw.map(JSValue.string))
        for array in [raw, strings] {
            array.sparsify(from: 0)
            array.restrictStored(.freeze)
            array.lengthWritable = false
        }
        strings.defineOwn("raw", .constant(.object(raw)))
        site.object = strings
        return strings
    }

    @inline(__always)
    static func isNullish(_ value: JSValue) -> Bool {
        switch value {
        case .undefined, .null: true
        default: false
        }
    }

    /// A short source-like name for diagnostics.
    static func describe(_ expression: JSExpression) -> String {
        switch expression {
        case .identifier(let identifier): return identifier.name
        case .member(let object, .literal(.string(let name)), _): return "\(describe(object)).\(name)"
        case .this: return "this"
        default: return "value"
        }
    }

    /// Converts a member key after checking that the base can have properties.
    func propertyKey(_ key: JSValue, of base: JSValue) throws -> JSPropertyKey {
        if JSInterpreter.isNullish(base) {
            // The key of an object is not converted, which could run a function of a script.
            let name = if case .object = key { "?" } else { (try? toPropertyKey(key))?.description ?? "?" }
            throw JSError.type("cannot read property '\(name)' of \(base.description)")
        }
        return try toPropertyKey(key)
    }

    /// Evaluates the callee of a call and the `this` value its reference provides.
    func evaluateCallee(_ callee: JSExpression, in scope: JSScope) throws -> (JSValue, JSValue) {
        switch callee {
        case .member(let object, let key, let packed):
            try step()
            let base = try evaluate(object, in: scope)
            if case .literal(.string(let name)) = key, !JSInterpreter.isNullish(base) {
                return (try getNamed(base, name, packed: packed), base)
            }
            let keyValue = try evaluate(key, in: scope)
            if let value = try fastGetElement(base, keyValue) { return (value, base) }
            return (try getValue(base, try propertyKey(keyValue, of: base)), base)
        case .privateMember(let object, let name):
            try step()
            let base = try evaluate(object, in: scope)
            return (try privateGet(base, try privateName(name, in: scope)), base)
        case .optionalPrivateMember(let object, let name):
            try step()
            let base = try evaluate(object, in: scope)
            if JSInterpreter.isNullish(base) { throw JSOptionalChainExit() }
            return (try privateGet(base, try privateName(name, in: scope)), base)
        case .superMember(let key):
            try step()
            let reference = try superReference(key, in: scope)
            return (try getSuper(reference, try toPropertyKey(reference.key)), reference.receiver)
        case .optionalMember(let object, let key):
            try step()
            let base = try evaluate(object, in: scope)
            if JSInterpreter.isNullish(base) { throw JSOptionalChainExit() }
            let keyValue = try evaluate(key, in: scope)
            if let value = try fastGetElement(base, keyValue) { return (value, base) }
            return (try getValue(base, try toPropertyKey(keyValue)), base)
        case .identifier(let identifier):
            try step()
            if !scope.hasWith {
                return (try readIdentifier(identifier, in: scope), .undefined)
            }
            let resolved = try resolveIdentifier(identifier, in: scope)
            return (resolved.value, resolved.withObject.map(JSValue.object) ?? .undefined)
        case .optionalChain(let chain):
            // A parenthesized optional chain still provides the `this` value of its last member access.
            do { return try evaluateCallee(chain, in: scope) } catch is JSOptionalChainExit {
                return (.undefined, .undefined)
            }
        default: return (try evaluate(callee, in: scope), .undefined)
        }
    }

    private func evaluateUnary(_ operation: JSUnaryOperator, _ operand: JSExpression, in scope: JSScope)
        throws
        -> JSValue
    {
        switch operation {
        case .typeof:
            if case .identifier(let identifier) = operand {
                guard let holder = try lookup(identifier, in: scope) else { return .string("undefined") }
                try step()
                return .string(JSInterpreter.typeName(of: try readBinding(identifier, in: holder)))
            }
            return try applyUnary(.typeof, to: evaluate(operand, in: scope))
        case .delete: return .boolean(try evaluateDelete(operand, in: scope))
        default: break
        }
        return try applyUnary(operation, to: evaluate(operand, in: scope))
    }

    /// Applies an operator that only needs the value of its operand.
    func applyUnary(_ operation: JSUnaryOperator, to value: JSValue) throws -> JSValue {
        if case .number(let number) = value {
            switch operation {
            case .logicalNot: return .boolean(number == 0 || number.isNaN)
            case .plus: return .number(number)
            case .minus: return .number(-number)
            case .bitwiseNot: return .number(Double(~JSNumber.toInt32(number)))
            default: break
            }
        }
        switch operation {
        case .logicalNot: return .boolean(!JSInterpreter.toBoolean(value))
        case .plus: return .number(try toNumber(value))
        case .minus, .bitwiseNot:
            let numeric = try toNumeric(value)
            if case .bigInt(let integer) = numeric {
                return .bigInt(operation == .minus ? -integer : try (-integer).adding(-.one))
            }
            if operation == .minus { return .number(-(try toNumber(numeric))) }
            return .number(Double(~(try toInt32(numeric))))
        case .void: return .undefined
        case .typeof: return .string(JSInterpreter.typeName(of: value))
        case .delete: throw JSError.syntax("unsupported unary operator '\(operation.rawValue)'")
        }
    }

    func deleteMember(_ base: JSValue, _ key: JSValue) throws -> Bool {
        let name = try propertyKey(key, of: base)
        let deleted = try deleteProperty(try toObject(base), name)
        if !deleted, strict { throw JSError.type("cannot delete property '\(name)'") }
        return deleted
    }

    private func evaluateDelete(_ operand: JSExpression, in scope: JSScope) throws -> Bool {
        switch operand {
        case .member(let object, let key, _):
            let base = try evaluate(object, in: scope)
            let keyValue = try evaluate(key, in: scope)
            return try deleteMember(base, keyValue)
        case .optionalChain(let chain):
            // Without an object there is nothing to delete, which counts as done.
            do { return try evaluateDelete(chain, in: scope) } catch is JSOptionalChainExit { return true }
        case .optionalMember(let object, let key):
            let base = try evaluate(object, in: scope)
            if JSInterpreter.isNullish(base) { throw JSOptionalChainExit() }
            return try deleteMember(base, try evaluate(key, in: scope))
        case .superMember(let key):
            _ = try thisValue(in: scope)
            _ = try evaluate(key, in: scope)
            throw JSError.reference("a 'super' property cannot be deleted")
        case .identifier(let identifier):
            return try deleteIdentifier(identifier, in: scope)
        default:
            _ = try evaluate(operand, in: scope)
            return true
        }
    }

    /// `delete name`. Returns false for a name that a declaration has made.
    func deleteIdentifier(_ identifier: JSIdentifier, in scope: JSScope) throws -> Bool {
        guard let holder = try lookup(identifier, in: scope) else { return true }
        guard let object = holder.object else {
            guard holder.bindings[identifier.name]?.flags.contains(.deletable) == true else { return false }
            holder.bindings[identifier.name] = nil
            return true
        }
        return try deleteProperty(object, identifier.name)
    }

    func assignmentReference(_ target: JSExpression, in scope: JSScope) throws -> JSReference {
        switch target {
        case .identifier(let identifier):
            return .binding(identifier.name, try lookup(identifier, in: scope))
        case .member(let object, let key, _):
            return .property(try evaluate(object, in: scope), try evaluate(key, in: scope))
        case .privateMember(let object, let name):
            return .privateProperty(try evaluate(object, in: scope), try privateName(name, in: scope))
        case .superMember(let key):
            return .superProperty(try superReference(key, in: scope))
        default:
            // Only a call expression in sloppy code reaches this point.
            _ = try evaluate(target, in: scope)
            throw JSError.reference("invalid assignment target")
        }
    }

    enum AssignmentStep {
        case shortCircuit(JSValue)
        /// Only arithmetic and bitwise assignments combine the previous value with the right side.
        case evaluate(previous: JSValue?)
    }

    func prepareAssignment(_ reference: inout JSReference, _ operation: JSAssignmentOperator) throws
        -> AssignmentStep
    {
        if operation == .assign { return .evaluate(previous: nil) }
        let existing = try reference.read(using: self)
        let assign: Bool
        switch operation {
        case .logicalAndAssign: assign = JSInterpreter.toBoolean(existing)
        case .logicalOrAssign: assign = !JSInterpreter.toBoolean(existing)
        case .nullishCoalescingAssign: assign = JSInterpreter.isNullish(existing)
        default: return .evaluate(previous: existing)
        }
        return assign ? .evaluate(previous: nil) : .shortCircuit(existing)
    }

    func finishAssignment(
        _ reference: JSReference,
        _ operation: JSAssignmentOperator,
        previous: JSValue?,
        right: JSValue
    ) throws -> JSValue {
        let value: JSValue
        if let previous, let binary = operation.binary {
            value = try applyBinary(binary, previous, right)
        } else {
            value = right
        }
        try reference.write(value, using: self)
        return value
    }

    @inline(__always)
    private func combineAssignment(
        _ operation: JSAssignmentOperator,
        _ existing: JSValue,
        _ right: @autoclosure () throws -> JSValue
    ) throws -> JSValue? {
        switch operation {
        case .logicalAndAssign:
            return JSInterpreter.toBoolean(existing) ? try right() : nil
        case .logicalOrAssign:
            return !JSInterpreter.toBoolean(existing) ? try right() : nil
        case .nullishCoalescingAssign:
            return JSInterpreter.isNullish(existing) ? try right() : nil
        default:
            guard let binary = operation.binary else { return try right() }
            return try applyBinary(binary, existing, try right())
        }
    }

    func readBindingForAssignment(_ identifier: JSIdentifier, in holder: JSScope) throws -> JSValue {
        guard let objectRaw = holder.objectRaw else {
            switch holder.bindingLookup(named: identifier) {
            case .value(let value): return value
            default: return try readBinding(identifier, in: holder)
            }
        }
        if !holder.isWith {
            let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
            if let value = object.fastOwnDataValue(identifier) { return value }
            let (found, value) = try propertyBinding(object, identifier)
            if found { return value }
        }
        return try readBinding(identifier, in: holder)
    }

    func evaluateAssignment(
        _ target: JSExpression,
        _ operation: JSAssignmentOperator,
        _ expression: JSExpression,
        in scope: JSScope
    ) throws -> JSValue {
        if operation == .assign {
            if case .identifier(let identifier) = target {
                let holder = try lookupRaw(identifier, in: scope)
                let value = try evaluate(expression, in: scope)
                try writeBinding(identifier, value, inRaw: holder)
                return value
            }
            if case .member(let objectExpression, let keyExpression, let packed) = target {
                if case .identifier(let identifier) = objectExpression,
                    !keyExpression.isLiteralString
                {
                    let stored: JSValue?? = withCachedIdentifierValue(identifier, in: scope) {
                        pointer -> JSValue? in
                        guard case .object(let baseObject) = pointer.pointee.value,
                            let index = self.numericElementIndexBorrowed(keyExpression, in: scope),
                            let value = self.evaluatePureValue(expression, in: scope)
                        else { return nil }
                        if baseObject.kind == .array, !baseObject.isProxy,
                            baseObject.replaceElement(at: index, with: value)
                        {
                            return value
                        }
                        if baseObject.kind == .typedArray, let view = baseObject.typedArray,
                            !view.isOutOfBounds, !view.elementKind.isBigInt, index < view.length,
                            case .number = value
                        {
                            guard
                                (try? view.elementKind.write(
                                    value,
                                    to: view.buffer,
                                    at: view.byteOffset + index * view.elementKind.byteWidth
                                )) != nil
                            else { return nil }
                            return value
                        }
                        return nil
                    }
                    if let value = stored ?? nil { return value }
                }
                let base = try evaluate(objectExpression, in: scope)
                if case .literal(.string(let name)) = keyExpression, !JSInterpreter.isNullish(base) {
                    try step()
                    let value = try evaluate(expression, in: scope)
                    if case .object(let object) = base,
                        assignOrdinaryData(object, name, packed: packed, value)
                    {
                        return value
                    }
                    try put(base, .string(name), value)
                    return value
                }
                let keyValue = try evaluate(keyExpression, in: scope)
                let value = try evaluate(expression, in: scope)
                if try fastPutElement(base, keyValue, value) != nil { return value }
                try put(base, try propertyKey(keyValue, of: base), value, origin: .data)
                return value
            }
        } else {
            if case .identifier(let identifier) = target {
                guard let holderRaw = try lookupRaw(identifier, in: scope) else {
                    throw JSError.reference("'\(identifier.name)' is not defined")
                }
                let holder = Unmanaged<JSScope>.fromOpaque(holderRaw).takeUnretainedValue()
                let existing = try readBindingForAssignment(identifier, in: holder)
                guard
                    let value = try combineAssignment(
                        operation,
                        existing,
                        try evaluate(expression, in: scope)
                    )
                else { return existing }
                try writeBinding(identifier, value, inRaw: holderRaw)
                return value
            }
            if case .member(let objectExpression, let keyExpression, let packed) = target {
                let base = try evaluate(objectExpression, in: scope)
                if case .literal(.string(let name)) = keyExpression, !JSInterpreter.isNullish(base) {
                    try step()
                    let existing = try getNamed(base, name, packed: packed)
                    guard
                        let value = try combineAssignment(
                            operation,
                            existing,
                            try evaluate(expression, in: scope)
                        )
                    else { return existing }
                    if case .object(let object) = base,
                        assignOrdinaryData(object, name, packed: packed, value)
                    {
                        return value
                    }
                    try put(base, .string(name), value)
                    return value
                }
                let keyValue = try evaluate(keyExpression, in: scope)
                let existing: JSValue
                var resolvedKey: JSPropertyKey?
                if let fast = try fastGetElement(base, keyValue) {
                    existing = fast
                } else {
                    let key = try propertyKey(keyValue, of: base)
                    resolvedKey = key
                    existing = try getValue(base, key)
                }
                guard
                    let value = try combineAssignment(
                        operation,
                        existing,
                        try evaluate(expression, in: scope)
                    )
                else { return existing }
                if let resolvedKey {
                    try put(base, resolvedKey, value, origin: .data)
                } else if try fastPutElement(base, keyValue, value) == nil {
                    try put(base, try propertyKey(keyValue, of: base), value, origin: .data)
                }
                return value
            }
        }
        var reference = try assignmentReference(target, in: scope)
        switch try prepareAssignment(&reference, operation) {
        case .shortCircuit(let value): return value
        case .evaluate(let previous):
            return try finishAssignment(
                reference,
                operation,
                previous: previous,
                right: evaluate(expression, in: scope)
            )
        }
    }

    private func evaluateUpdate(
        _ target: JSExpression,
        delta: Double,
        prefix: Bool,
        in scope: JSScope
    ) throws -> JSValue {
        func update(_ value: JSValue, store: (JSValue) throws -> Void) throws -> JSValue {
            if case .number(let old) = value {
                let new = JSValue.number(old + delta)
                try store(new)
                return prefix ? new : value
            }
            let old = try toNumeric(value)
            let new: JSValue
            if case .bigInt(let integer) = old {
                new = .bigInt(try integer.adding(delta > 0 ? .one : -.one))
            } else {
                new = .number(try toNumber(old) + delta)
            }
            try store(new)
            return prefix ? new : old
        }
        switch target {
        case .identifier(let identifier):
            guard let holderRaw = try lookupRaw(identifier, in: scope) else {
                throw JSError.reference("'\(identifier.name)' is not defined")
            }
            let holder = Unmanaged<JSScope>.fromOpaque(holderRaw).takeUnretainedValue()
            if holder.objectRaw == nil {
                if !holder.hasWith,
                    identifier.cachedScopeRaw == holderRaw,
                    let value = holder.incrementCachedBinding(
                        slot: identifier.cachedSlot,
                        identifier: identifier,
                        delta: delta,
                        prefix: prefix
                    )
                {
                    return value
                }
            } else if !holder.isWith, let objectRaw = holder.objectRaw {
                let object = Unmanaged<JSObject>.fromOpaque(objectRaw).takeUnretainedValue()
                if let oldValue = object.fastOwnDataValue(identifier),
                    case .number(let number) = oldValue
                {
                    let newValue = JSValue.number(number + delta)
                    if overwriteOwnData(object, identifier, newValue) {
                        return prefix ? newValue : oldValue
                    }
                }
            }
            return try update(readBinding(identifier, in: holder)) {
                try writeBinding(identifier, $0, inRaw: holderRaw)
            }
        case .member(let object, let key, _):
            let base = try evaluate(object, in: scope)
            let keyValue = try evaluate(key, in: scope)
            if let old = try fastGetElement(base, keyValue) {
                if case .number(let number) = old {
                    let newValue = JSValue.number(number + delta)
                    if try fastPutElement(base, keyValue, newValue) != nil {
                        return prefix ? newValue : old
                    }
                }
                return try update(old) { newValue in
                    if try fastPutElement(base, keyValue, newValue) == nil {
                        try put(base, try propertyKey(keyValue, of: base), newValue, origin: .data)
                    }
                }
            }
            let name = try propertyKey(keyValue, of: base)
            return try update(getValue(base, name)) { try put(base, name, $0) }
        case .privateMember(let object, let name):
            let base = try evaluate(object, in: scope)
            let key = try privateName(name, in: scope)
            return try update(privateGet(base, key)) { try privateSet(base, key, $0) }
        case .superMember(let key):
            let reference = try superReference(key, in: scope)
            let name = try toPropertyKey(reference.key)
            return try update(getSuper(reference, name)) { try putSuper(reference, name, $0) }
        default:
            _ = try evaluate(target, in: scope)
            throw JSError.reference("invalid assignment target")
        }
    }
}
