import Platform

/// How a function's names relate to the code around and inside it.
///
/// Walking a function once finds the names it uses from outside, and those of its own
/// scopes that a nested function or evaluated syntax can reach. Scopes are identified by
/// the objects that already give them a layout.
final class JSFunctionNames {
    /// Names the function uses but does not declare.
    fileprivate(set) var free: Set<JSString> = []
    /// Direct `eval` in this function or a nested one can reach every name.
    fileprivate(set) var isOpen = false
    /// The names of each scope that have to live in an environment record.
    fileprivate(set) var captured: [ObjectIdentifier: Set<JSString>] = [:]
    /// An arrow function or evaluated syntax reads `this` from the environment.
    fileprivate(set) var capturesThis = false
    /// The body of a function with parameter expressions has a scope of its own, whose identity is the
    /// layout of the body. The list uses a name from outside that the body declares again, a function of
    /// the list holds a name that the body declares again, or the body declares `arguments` beside the
    /// object. Otherwise nothing can tell the names of the body from those of the list.
    fileprivate(set) var separatesBody = false
    /// The names that an assignment, an update or a pattern of the function itself stores to.
    fileprivate(set) var assigned: Set<JSString> = []

    fileprivate init() {}

    /// What the parser knows of a function that has no tree yet.
    init(free: Set<JSString>, isOpen: Bool) {
        self.free = free
        self.isOpen = isOpen
    }

    /// The analysis of `node`, or nil when its nesting exhausts the native stack.
    static func names(of node: JSFunctionNode, stackLimit: NativeStackLimit) -> JSFunctionNames? {
        if let names = node.names { return names }
        guard stackLimit.hasSpace else { return nil }
        let analysis = JSNameAnalysis(stackLimit: stackLimit)
        guard analysis.visit(function: node) else { return nil }
        node.names = analysis.names
        return analysis.names
    }
}

extension JSExpression {
    /// Rare syntax that a compiled function leaves to the syntax-tree evaluator.
    var staysEvaluated: Bool {
        switch self {
        case .taggedTemplate, .dynamicImport, .importMeta, .class, .superMember, .superCall, .newTarget,
            .privateIn, .await, .yield, .yieldStar, .spread:
            return true
        case .unary(.delete, .identifier), .unary(.delete, .superMember): return true
        case .assignment(let target, _, _), .update(let target, _, _):
            switch target {
            case .identifier, .member, .privateMember: return false
            default: return true
            }
        case .destructure(let pattern, _): return !pattern.isCompilable
        default: return false
        }
    }
}

extension JSPattern {
    var isCompilable: Bool {
        switch self {
        case .target(.identifier), .target(.member): return true
        case .target: return false
        case .object(let properties, let rest):
            return properties.allSatisfy(\.element.pattern.isCompilable) && rest?.isCompilable != false
        case .array(let elements, let rest):
            return elements.allSatisfy { $0?.pattern.isCompilable != false } && rest?.isCompilable != false
        }
    }
}

private final class JSNameAnalysis {
    private struct Scope {
        let identity: ObjectIdentifier
        let names: Set<JSString>
    }

    let names = JSFunctionNames()
    private let stackLimit: NativeStackLimit
    private var scopes: [Scope] = []
    private var isComplete = true

    init(stackLimit: NativeStackLimit) { self.stackLimit = stackLimit }

    /// Returns false when the walk ran out of native stack.
    func visit(function node: JSFunctionNode) -> Bool {
        var declared = Set(node.parameters.map { JSString($0) })
        if node.usesArguments, !node.isArrow { declared.insert("arguments") }
        if node.usesDirectEval { names.isOpen = true }
        if let formals = node.formals {
            // The expressions of a parameter list do not see what the body declares.
            within(ObjectIdentifier(node), declared) {
                for formal in formals { visit(formal.element, evaluated: false) }
            }
            let held = names.captured[ObjectIdentifier(node)] ?? []
            names.separatesBody =
                declares(node, anyOf: names.free) || declares(node, anyOf: held)
                || node.declarations.lexicals.contains { declared.contains(JSString($0.name)) }
        }
        if names.separatesBody {
            within(ObjectIdentifier(node), declared) {
                within(
                    ObjectIdentifier(node.bodyScopeLayout()),
                    Set(node.varNames.map { JSString($0) }),
                    node.declarations
                ) { visit(node.body) }
            }
            return isComplete
        }
        for name in node.varNames { declared.insert(JSString(name)) }
        within(ObjectIdentifier(node), declared, node.declarations) { visit(node.body) }
        return isComplete
    }

    /// Whether the body of a function declares one of `names` as a variable or a function.
    private func declares(_ node: JSFunctionNode, anyOf names: Set<JSString>) -> Bool {
        guard !names.isEmpty else { return false }
        return node.varNames.contains { names.contains(JSString($0)) }
            || node.declarations.lexicals.contains { names.contains(JSString($0.name)) }
            || node.declarations.functions.contains { names.contains(JSString($0.declarationName)) }
    }

    private func within(
        _ identity: ObjectIdentifier,
        _ names: Set<JSString> = [],
        _ declarations: JSDeclarations = JSDeclarations(),
        _ body: () -> Void
    ) {
        var names = names
        for lexical in declarations.lexicals { names.insert(JSString(lexical.name)) }
        for function in declarations.functions { names.insert(JSString(function.declarationName)) }
        if !names.isEmpty { scopes.append(Scope(identity: identity, names: names)) }
        for function in declarations.functions { visit(nested: function) }
        body()
        if !names.isEmpty { scopes.removeLast() }
    }

    private func reference(_ name: String, captured: Bool) { reference(JSString(name), captured: captured) }

    private func reference(_ name: JSString, captured: Bool) {
        for scope in scopes.reversed() where scope.names.contains(name) {
            if captured { names.captured[scope.identity, default: []].insert(name) }
            return
        }
        names.free.insert(name)
    }

    private func visit(nested node: JSFunctionNode) {
        guard let inner = JSFunctionNames.names(of: node, stackLimit: stackLimit) else {
            isComplete = false
            return
        }
        if inner.isOpen { names.isOpen = true }
        if node.isArrow, node.usesThis { names.capturesThis = true }
        let ownName = node.bindsOwnName ? node.name.map { JSString($0) } : nil
        for name in inner.free where name != ownName {
            reference(name, captured: true)
        }
    }

    private func visit(_ node: JSClassNode) {
        if let heritage = node.heritage { visit(heritage, evaluated: true) }
        visit(nested: node.constructor)
        for member in node.members {
            visit(member.key, evaluated: true)
            if let function = member.function { visit(nested: function) }
        }
    }

    // MARK: Statements

    private func visit(_ statements: [JSStatement]) {
        for statement in statements { visit(statement) }
    }

    private func visit(_ block: JSBlockNode) {
        within(ObjectIdentifier(block.declarations.layout), [], block.declarations) {
            visit(block.statements)
        }
    }

    private func visit(_ statement: JSStatement) {
        guard isComplete, stackLimit.hasSpace else {
            isComplete = false
            return
        }
        switch statement {
        case .located(_, let body): visit(body)
        case .expression(let expression), .throw(let expression), .moduleDefault(let expression):
            visit(expression)
        case .block(let block): visit(block)
        case .variable(_, let declarators):
            for declarator in declarators {
                if let initializer = declarator.initializer { visit(initializer) }
                if let pattern = declarator.pattern {
                    visit(pattern, evaluated: false)
                } else {
                    reference(declarator.name, captured: false)
                }
            }
        case .classDeclaration(let node):
            if let name = node.name { reference(name, captured: false) }
            visit(node)
        case .return(let expression):
            if let expression { visit(expression) }
        case .if(let condition, let consequent, let alternative):
            visit(condition)
            visit(consequent)
            if let alternative { visit(alternative) }
        case .while(let condition, let body), .doWhile(let body, let condition):
            visit(condition)
            visit(body)
        case .for(let initializer, let test, let update, let body, let perIteration, _):
            guard let first = perIteration.first else {
                visitLoop(initializer, test, update, body)
                return
            }
            within(ObjectIdentifier(first.layout), Set(perIteration.map { JSString($0.name) })) {
                visitLoop(initializer, test, update, body)
            }
        case .forIn(let kind, let target, let object, let body, _, let layout):
            let isLexical = kind != nil && kind != .var
            within(ObjectIdentifier(layout), isLexical ? Set(target.boundNames.map { JSString($0) }) : []) {
                visit(object)
                visit(target, evaluated: false)
                visit(body)
            }
        case .try(let block, let parameter, let handler, let finalizer):
            visit(block)
            if let handler {
                within(
                    ObjectIdentifier(handler.catchLayout()),
                    Set((parameter?.boundNames ?? []).map { JSString($0) })
                ) {
                    if let parameter { visit(parameter, evaluated: false) }
                    visit(handler)
                }
            }
            if let finalizer { visit(finalizer) }
        case .switch(let subject, let cases, let declarations, _):
            visit(subject)
            // A jump can skip a declaration, so only the environment knows whether it has run.
            let identity = ObjectIdentifier(declarations.layout)
            for lexical in declarations.lexicals {
                names.captured[identity, default: []].insert(JSString(lexical.name))
            }
            for function in declarations.functions {
                names.captured[identity, default: []].insert(JSString(function.declarationName))
            }
            within(identity, [], declarations) {
                for clause in cases {
                    if let test = clause.test { visit(test) }
                    visit(clause.body)
                }
            }
        case .labeled(_, let body): visit(body)
        case .with(let object, let body):
            visit(object)
            visit(body)
        case .function, .break, .continue, .debugger, .empty: break
        }
    }

    private func visitLoop(
        _ initializer: JSStatement?,
        _ test: JSExpression?,
        _ update: JSExpression?,
        _ body: JSStatement
    ) {
        if let initializer { visit(initializer) }
        if let test { visit(test) }
        if let update { visit(update) }
        visit(body)
    }

    // MARK: Expressions

    private func visit(_ key: JSPropertyNode.Key, evaluated: Bool) {
        if case .computed(let expression) = key { visit(expression, evaluated: evaluated) }
    }

    private func visit(_ element: JSPatternElement, evaluated: Bool) {
        visit(element.pattern, evaluated: evaluated)
        if let initializer = element.initializer { visit(initializer, evaluated: evaluated) }
    }

    private func visit(_ pattern: JSPattern, evaluated: Bool) {
        switch pattern {
        case .target(let expression):
            noteAssignment(to: expression)
            visit(expression, evaluated: evaluated)
        case .object(let properties, let rest):
            for property in properties {
                visit(property.key, evaluated: evaluated)
                visit(property.element, evaluated: evaluated)
            }
            if let rest { visit(rest, evaluated: evaluated) }
        case .array(let elements, let rest):
            for case let element? in elements { visit(element, evaluated: evaluated) }
            if let rest { visit(rest, evaluated: evaluated) }
        }
    }

    private func visit(_ expressions: [JSExpression], evaluated: Bool) {
        for expression in expressions { visit(expression, evaluated: evaluated) }
    }

    /// `evaluated` is set inside syntax that looks its names up in the environment.
    private func visit(_ expression: JSExpression, evaluated: Bool = false) {
        guard isComplete, stackLimit.hasSpace else {
            isComplete = false
            return
        }
        var evaluated = evaluated
        var next = Optional(expression)
        while let expression = next {
            evaluated = evaluated || expression.staysEvaluated
            next = visitParts(of: expression, evaluated: evaluated)
        }
    }

    /// Visits an expression except for the operand that it returns. Long chains nest there.
    private func visitParts(of expression: JSExpression, evaluated: Bool) -> JSExpression? {
        switch expression {
        case .literal, .importMeta, .newTarget, .regExp: break
        case .identifier(let identifier): reference(identifier.name, captured: evaluated)
        case .this: if evaluated { names.capturesThis = true }
        case .array(let elements):
            for case let element? in elements {
                // The literal handles its own spread elements.
                if case .spread(let operand) = element {
                    visit(operand, evaluated: evaluated)
                } else {
                    visit(element, evaluated: evaluated)
                }
            }
        case .object(let properties):
            for property in properties {
                visit(property.key, evaluated: evaluated)
                visit(property.value, evaluated: evaluated)
            }
        case .template(_, let expressions), .sequence(let expressions):
            visit(expressions, evaluated: evaluated)
        case .taggedTemplate(let tag, _, let expressions):
            visit(tag, evaluated: evaluated)
            visit(expressions, evaluated: evaluated)
        case .conditional(let condition, let consequent, let alternative):
            visit(condition, evaluated: evaluated)
            visit(consequent, evaluated: evaluated)
            return alternative
        case .function(let node): visit(nested: node)
        case .class(let node): visit(node)
        case .superMember(let operand):
            names.capturesThis = true
            visit(operand, evaluated: evaluated)
        case .unary(_, let operand): return operand
        case .await(let operand), .yieldStar(let operand), .spread(let operand), .privateIn(_, let operand):
            visit(operand, evaluated: evaluated)
        // Long chains of members and calls nest in the object and in the function.
        case .optionalChain(let operand), .privateMember(let operand, _),
            .optionalPrivateMember(let operand, _):
            return operand
        case .yield(let operand): if let operand { visit(operand, evaluated: evaluated) }
        case .dynamicImport(let specifier, let options):
            visit(specifier, evaluated: evaluated)
            if let options { visit(options, evaluated: evaluated) }
        case .binary(let left, _, let right):
            visit(right, evaluated: evaluated)
            return left
        case .assignment(let target, _, let value):
            noteAssignment(to: target)
            visit(target, evaluated: evaluated)
            return value
        case .member(let object, let key, _), .optionalMember(let object, let key):
            visit(key, evaluated: evaluated)
            return object
        case .call(let callee, let arguments, _):
            visitArguments(arguments.expressions, evaluated)
            return callee
        case .optionalCall(let callee, let arguments, _), .new(let callee, let arguments):
            visitArguments(arguments, evaluated)
            return callee
        case .update(let target, _, _):
            noteAssignment(to: target)
            visit(target, evaluated: evaluated)
        case .superCall(let arguments):
            names.capturesThis = true
            visit(arguments, evaluated: evaluated)
        case .destructure(let pattern, let source):
            visit(source, evaluated: evaluated)
            visit(pattern, evaluated: evaluated)
        }
        return nil
    }

    private func noteAssignment(to target: JSExpression) {
        if case .identifier(let identifier) = target { names.assigned.insert(JSString(identifier.name)) }
    }

    private func visitArguments(_ arguments: [JSExpression], _ evaluated: Bool) {
        for argument in arguments {
            // The call handles its own spread arguments.
            if case .spread(let operand) = argument {
                visit(operand, evaluated: evaluated)
            } else {
                visit(argument, evaluated: evaluated)
            }
        }
    }
}
