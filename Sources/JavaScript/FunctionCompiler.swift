import Platform

/// Lowers a function body to a `JSCompiledFunction`.
struct JSFunctionCompiler {
    /// The function uses syntax that only the evaluator runs.
    private struct Unsupported: Error {}

    private struct Name {
        /// A register, or nil for a name in an environment record.
        var register: Int?
        var isConstant = false
        /// A register name is unusable in the source before its declaration. No closure can
        /// reach it, so the order in the source is the order of execution.
        var isInitialized = true
    }

    private let node: JSFunctionNode
    private let names: JSFunctionNames
    private let stackLimit: NativeStackLimit
    private let caches = JSPropertyCaches()
    private var scopes: [[JSString: Name]] = []
    private var labels: [(name: JSString, identity: Int32)] = []
    private var nextLabel: Int32 = 0
    private var nextRegister = 0
    private var registerCount = 0
    private var thisRegister = -1
    /// The steps of the function or loop being compiled: one, and one for each statement that every
    /// run of it reaches in order. The statements in a branch or in an inner loop do not count.
    private var steps = 1
    /// Nested nodes since the function's entry, which checks the native stack.
    private var depth = 0
    private static let checkedDepth = 32

    /// Returns nil when the evaluator has to run `node`.
    static func compile(_ node: JSFunctionNode, stackLimit: NativeStackLimit) -> JSCompiledFunction? {
        guard !node.isAsync, !node.isGenerator, !node.usesDirectEval, node.kind != .derivedConstructor,
            let names = JSFunctionNames.names(of: node, stackLimit: stackLimit), !names.isOpen
        else { return nil }
        var compiler = JSFunctionCompiler(node, names, stackLimit)
        return try? compiler.function()
    }

    private init(_ node: JSFunctionNode, _ names: JSFunctionNames, _ stackLimit: NativeStackLimit) {
        self.node = node
        self.names = names
        self.stackLimit = stackLimit
    }

    // MARK: Function

    private mutating func function() throws -> JSCompiledFunction {
        let formals = node.formals ?? []
        // Parameter expressions, and closures in them, must not see the variables of the body.
        let isFull =
            (node.usesArguments && !node.isArrow) || names.parametersLookPastBody
            || formals.contains { $0.element.createsClosure }
        let captured = names.captured[ObjectIdentifier(node)] ?? []
        let hasRest = formals.last?.isRest == true
        let parameterCount =
            isFull ? 0 : node.formals == nil ? node.parameters.count : formals.count - (hasRest ? 1 : 0)
        for _ in 0..<parameterCount { _ = register() }
        if node.usesThis, !node.isArrow { thisRegister = register() }

        var prologue: [JSCompiledStatement] = []
        var environment = JSCompiledEnvironment.none
        if isFull {
            var declared: [JSString: Name] = [:]
            for name in functionNames { declared[JSString(name)] = Name(register: nil) }
            scopes.append(declared)
            environment = .full
        } else {
            let layout = declareFunctionNames(captured, parameterCount: parameterCount)
            if !captured.isEmpty
                || (!node.isArrow && (node.usesFunctionObject || (node.usesThis && names.capturesThis)))
            {
                environment = .captured(layout)
            }
            prologue = try parameters(formals, captured)
            if let functions = try functions(node.declarations) { prologue.append(functions) }
        }

        var result: JSCompiledExpression?
        var body: JSCompiledStatement = JSEmptyStatement()
        var resultRegister = 0
        if node.body.count == 1, case .return(let expression?) = node.body[0] {
            steps += 1
            result = try self.expression(expression)
        } else {
            // The names of blocks use the registers behind this one. A `finally` block still reads
            // them after a `return` has stored its value.
            resultRegister = register()
            body = try list(node.body)
        }
        return JSCompiledFunction(
            name: node.name ?? node.inferredName,
            strict: node.strict,
            referrer: node.dynamicImportReferrer,
            resultRegister: resultRegister,
            isArrow: node.isArrow,
            needsReceiver: !node.isArrow && (node.usesThis || node.usesFunctionObject),
            parameterCount: parameterCount,
            registerCount: registerCount,
            needsArguments: isFull || hasRest,
            thisRegister: thisRegister,
            environment: environment,
            entrySteps: steps,
            prologue: prologue,
            body: body,
            result: result,
            caches: caches
        )
    }

    private var functionNames: [String] {
        node.parameters + node.varNames + node.declarations.lexicals.map(\.name)
            + node.declarations.functions.map(\.declarationName) + (node.usesArguments ? ["arguments"] : [])
    }

    /// Gives every function-level name its place and lists those of the environment record.
    private mutating func declareFunctionNames(_ captured: Set<JSString>, parameterCount: Int)
        -> JSEnvironmentLayout
    {
        var declared: [JSString: Name] = [:]
        var variables: [JSIdentifier] = []
        var lexicals: [JSLexicalName] = []
        var functions: [String] = []
        if let formals = node.formals {
            // A plain parameter stays in the register that receives its argument.
            var plain: [JSString: Int] = [:]
            for (index, formal) in formals.enumerated() where !formal.isRest {
                if case .target(.identifier(let identifier)) = formal.element.pattern {
                    plain[JSString(identifier.name)] = index
                }
            }
            for name in node.parameters where declared[JSString(name)] == nil {
                if captured.contains(JSString(name)) {
                    declared[JSString(name)] = Name(register: nil)
                    lexicals.append(JSLexicalName(name: name, isConstant: false))
                } else {
                    declared[JSString(name)] = Name(
                        register: plain[JSString(name)] ?? register(),
                        isInitialized: false
                    )
                }
            }
        } else {
            // The last of several parameters with one name provides its value.
            for (index, name) in node.parameters.enumerated() {
                if captured.contains(JSString(name)) {
                    if declared[JSString(name)] == nil { variables.append(JSIdentifier(name)) }
                    declared[JSString(name)] = Name(register: nil)
                } else {
                    declared[JSString(name)] = Name(register: index)
                }
            }
        }
        for name in node.varNames where declared[JSString(name)] == nil {
            if captured.contains(JSString(name)) {
                declared[JSString(name)] = Name(register: nil)
                variables.append(JSIdentifier(name))
            } else {
                declared[JSString(name)] = Name(register: register())
            }
        }
        for lexical in node.declarations.lexicals {
            if captured.contains(JSString(lexical.name)) {
                declared[JSString(lexical.name)] = Name(register: nil, isConstant: lexical.isConstant)
                lexicals.append(lexical)
            } else {
                declared[JSString(lexical.name)] = Name(
                    register: register(),
                    isConstant: lexical.isConstant,
                    isInitialized: false
                )
            }
        }
        for function in node.declarations.functions where declared[JSString(function.declarationName)] == nil
        {
            let name = function.declarationName
            if captured.contains(JSString(name)) {
                declared[JSString(name)] = Name(register: nil)
                functions.append(name)
            } else {
                declared[JSString(name)] = Name(register: register())
            }
        }
        scopes.append(declared)
        // A parameter list with expressions runs before the functions of the body exist.
        return JSEnvironmentLayout(
            variables: variables,
            lexicals: lexicals,
            functions: functions,
            declaresFunctionsLater: node.formals != nil
        )
    }

    private mutating func parameters(_ formals: [JSParameter], _ captured: Set<JSString>) throws
        -> [JSCompiledStatement]
    {
        if node.formals == nil {
            var copies: [(Int, JSIdentifier)] = []
            for (index, name) in node.parameters.enumerated() where captured.contains(JSString(name)) {
                copies.append((index, JSIdentifier(name)))
            }
            return copies.isEmpty ? [] : [JSCapturedParameters(copies)]
        }
        var statements: [JSCompiledStatement] = []
        for (index, formal) in formals.enumerated() {
            let element = try element(formal.element, .parameter)
            if formal.isRest {
                statements.append(JSRestParameter(index, element.binding))
            } else if case .initialize(.register(let register)) = element.binding, register == index,
                element.initializer == nil
            {
                continue
            } else {
                statements.append(JSParameterStatement(index, element))
            }
        }
        return statements
    }

    // MARK: Names

    private mutating func register() -> Int {
        let index = nextRegister
        nextRegister += 1
        registerCount = max(registerCount, nextRegister)
        return index
    }

    private func resolve(_ name: String) -> Name? {
        let name = JSString(name)
        for scope in scopes.reversed() { if let found = scope[name] { return found } }
        return nil
    }

    private mutating func markInitialized(_ name: String) {
        let name = JSString(name)
        for index in scopes.indices.reversed() where scopes[index][name] != nil {
            scopes[index][name]!.isInitialized = true
            return
        }
    }

    private func read(_ name: String) -> JSCompiledExpression {
        guard let found = resolve(name), let register = found.register else { return JSEnvironmentRead(name) }
        return found.isInitialized ? JSRegisterRead(register) : JSUninitializedRead(name)
    }

    private func variable(_ name: String) -> JSCompiledVariable {
        guard let found = resolve(name), let register = found.register else {
            return JSEnvironmentVariable(name)
        }
        guard found.isInitialized else { return JSUninitializedVariable(name) }
        return JSRegisterVariable(register, constant: found.isConstant ? name : nil)
    }

    private enum BindingMode {
        case assign
        case lexical(mutable: Bool)
        case parameter
    }

    /// Declares the first value of `name`, which the source can use from here on.
    private mutating func initialize(_ name: String, _ mode: BindingMode) -> JSInitialization {
        markInitialized(name)
        if let register = resolve(name)?.register { return .register(register) }
        if case .lexical(let mutable) = mode { return .lexical(JSIdentifier(name), mutable: mutable) }
        return .parameter(JSIdentifier(name))
    }

    /// Compiles `body` in a new scope and returns the environment record it needs, if any.
    private mutating func scoped<T>(
        _ identity: AnyObject,
        _ lexicals: [JSLexicalName],
        _ functions: [JSFunctionNode] = [],
        _ body: (inout JSFunctionCompiler) throws -> T
    ) throws -> (JSBlockEnvironment?, T) {
        let captured = names.captured[ObjectIdentifier(identity)] ?? []
        let savedRegister = nextRegister
        var declared: [JSString: Name] = [:]
        for lexical in lexicals {
            declared[JSString(lexical.name)] = Name(
                register: captured.contains(JSString(lexical.name)) ? nil : register(),
                isConstant: lexical.isConstant,
                isInitialized: false
            )
        }
        for function in functions {
            let name = function.declarationName
            declared[JSString(name)] = Name(register: captured.contains(JSString(name)) ? nil : register())
        }
        scopes.append(declared)
        defer {
            scopes.removeLast()
            nextRegister = savedRegister
        }
        let result = try body(&self)
        guard !captured.isEmpty else { return (nil, result) }
        // A block declares its functions before any of its other code runs.
        let environment = JSBlockEnvironment(
            names: JSEnvironmentLayout(
                lexicals: lexicals.filter { captured.contains(JSString($0.name)) },
                functions: functions.map(\.declarationName).filter { captured.contains(JSString($0)) }
            ),
            layout: JSLayoutToken()
        )
        return (environment, result)
    }

    // MARK: Statements

    private mutating func list(_ statements: [JSStatement], after first: JSCompiledStatement? = nil) throws
        -> JSCompiledStatement
    {
        var result: [JSCompiledStatement] = first.map { [$0] } ?? []
        for statement in statements {
            if let compiled = try optionalStatement(statement) { result.append(compiled) }
        }
        if result.count == 1 { return result[0] }
        return result.isEmpty ? JSEmptyStatement() : JSStatementList(result)
    }

    private mutating func block(_ block: JSBlockNode) throws -> JSCompiledStatement {
        let declarations = block.declarations
        if declarations.isEmpty { return try list(block.statements) }
        let (environment, body) = try scoped(
            declarations.layout,
            declarations.lexicals,
            declarations.functions
        ) { compiler in
            let functions = try compiler.functions(declarations, hoisting: true)
            return try compiler.list(block.statements, after: functions)
        }
        return environment.map { JSBlockStatement($0, body) } ?? body
    }

    /// Function declarations take effect when their scope is entered.
    private mutating func functions(_ declarations: JSDeclarations, hoisting: Bool = false) throws
        -> JSCompiledStatement?
    {
        guard !declarations.functions.isEmpty else { return nil }
        return JSFunctionDeclarations(
            try declarations.functions.map { function in
                let name = function.declarationName
                var hoisted: JSFunctionDeclarations.Hoisting?
                if hoisting, function.hoistsToVarScope {
                    guard let variable = scopes[0][JSString(name)] else { throw Unsupported() }
                    hoisted = variable.register.map { .register($0) } ?? .environment(name)
                }
                return .init(
                    node: function,
                    initialization: initialize(name, .parameter),
                    hoisted: hoisted
                )
            }
        )
    }

    private mutating func statement(_ statement: JSStatement, labels: [Int32] = []) throws
        -> JSCompiledStatement
    {
        try optionalStatement(statement, labels: labels) ?? JSEmptyStatement()
    }

    /// Returns nil for a statement without any effect.
    private mutating func optionalStatement(_ statement: JSStatement, labels: [Int32] = []) throws
        -> JSCompiledStatement?
    {
        guard stackLimit.hasSpace else { throw Unsupported() }
        depth += 1
        defer { depth -= 1 }
        guard let compiled = try uncheckedStatement(statement, labels: labels) else { return nil }
        return depth.isMultiple(of: Self.checkedDepth) ? JSCheckedStatement(compiled) : compiled
    }

    /// Compiles statements that not every run of the function or loop reaches, and returns the steps
    /// that a loop with these statements takes.
    private mutating func apart<T>(_ compile: (inout JSFunctionCompiler) throws -> T) rethrows -> (T, Int) {
        let enclosing = steps
        steps = 1
        defer { steps = enclosing }
        return (try compile(&self), steps)
    }

    private mutating func uncheckedStatement(_ statement: JSStatement, labels: [Int32]) throws
        -> JSCompiledStatement?
    {
        switch statement {
        case .located, .empty, .debugger, .function, .block, .labeled: break
        default: steps += 1
        }
        switch statement {
        case .located(let position, let body):
            guard let compiled = try optionalStatement(body, labels: labels) else { return nil }
            if let statement = compiled as? JSExpressionStatement {
                return JSLocatedExpression(JSSourceSite(position), statement.expression)
            }
            return JSLocatedStatement(JSSourceSite(position), compiled)
        case .empty, .debugger, .function: return nil
        case .expression(let expression): return JSExpressionStatement(try self.expression(expression))
        case .block(let block): return try self.block(block)
        case .variable(let kind, let declarators): return try variables(kind, declarators)
        case .classDeclaration(let node):
            guard let name = node.name else { return nil }
            let value = JSEvaluatedExpression(.class(node))
            return JSInitializeStatement(initialize(name, .lexical(mutable: true)), value)
        case .return(let expression): return JSReturnStatement(try expression.map { try self.expression($0) })
        case .throw(let expression): return JSThrowStatement(try self.expression(expression))
        case .if: return try conditional(statement)
        case .while(let condition, let body):
            let condition = try expression(condition)
            let (body, steps) = try apart { try $0.statement(body) }
            return JSWhileStatement(condition, body, steps: steps, labels: labels, testsFirst: true)
        case .doWhile(let body, let condition):
            let (body, steps) = try apart { try $0.statement(body) }
            return JSWhileStatement(
                try expression(condition),
                body,
                steps: steps,
                labels: labels,
                testsFirst: false
            )
        case .for(let initializer, let test, let update, let body, let perIteration, _):
            if initializer?.isResourceDeclaration == true { throw Unsupported() }
            let layout = perIteration.first?.layout ?? JSLayoutToken()
            let (environment, parts) = try scoped(layout, perIteration) { compiler in
                (
                    try initializer.map { try compiler.statement($0) },
                    try test.map { try compiler.expression($0) },
                    try update.map { try compiler.expression($0) },
                    try compiler.apart { try $0.statement(body) }
                )
            }
            return JSForStatement(
                environment: environment,
                initializer: parts.0,
                condition: parts.1,
                update: parts.2,
                body: parts.3.0,
                steps: parts.3.1,
                labels: labels
            )
        case .forIn(let kind, let target, let object, let body, let iteration, let layout):
            guard iteration != .awaitOf, kind?.isResource != true, target.isCompilable else {
                throw Unsupported()
            }
            let isLexical = kind != nil && kind != .var
            let lexicals =
                isLexical
                ? target.boundNames.map { JSLexicalName(name: $0, isConstant: kind == .const) } : []
            let (environment, parts) = try scoped(layout, lexicals) { compiler in
                (
                    try compiler.expression(object),
                    try compiler.binding(target, isLexical ? .lexical(mutable: kind == .let) : .assign),
                    try compiler.apart { try $0.statement(body) }
                )
            }
            return JSForInStatement(
                environment: environment,
                binding: parts.1,
                subject: parts.0,
                isOf: iteration == .of,
                body: parts.2.0,
                steps: parts.2.1,
                labels: labels
            )
        case .break(let label):
            guard let label else { return JSJump(.broke) }
            return JSJump(.brokeToLabel, label: try identity(of: label))
        case .continue(let label):
            guard let label else { return JSJump(.continued) }
            return JSJump(.continuedToLabel, label: try identity(of: label))
        case .labeled(let name, let body):
            let identity = nextLabel
            nextLabel += 1
            self.labels.append((name, identity))
            defer { self.labels.removeLast() }
            return JSLabeledStatement(identity, try self.statement(body, labels: labels + [identity]))
        case .try(let block, let parameter, let handler, let finalizer):
            return JSTryStatement(
                try self.block(block),
                handler: try handler.map { try self.handler($0, parameter) },
                finalizer: try finalizer.map { try self.block($0) }
            )
        case .switch(let subject, let cases, let declarations, _):
            let subject = try expression(subject)
            let (environment, parts) = try scoped(
                declarations.layout,
                declarations.lexicals,
                declarations.functions
            ) { compiler in
                (
                    try compiler.functions(declarations),
                    try cases.map { clause in try clause.test.map { try compiler.expression($0) } },
                    try cases.map { clause in try compiler.apart { try $0.list(clause.body) }.0 }
                )
            }
            return JSSwitchStatement(
                subject: subject,
                environment: environment,
                functions: parts.0,
                tests: parts.1,
                bodies: parts.2
            )
        case .with, .moduleDefault: throw Unsupported()
        }
    }

    private func identity(of label: JSString) throws -> Int32 {
        guard let found = labels.last(where: { $0.name == label }) else { throw Unsupported() }
        return found.identity
    }

    /// The length of an `else if` chain does not add to the nesting.
    private mutating func conditional(_ statement: JSStatement) throws -> JSCompiledStatement {
        var branches: [(condition: JSCompiledExpression, body: JSCompiledStatement)] = []
        var current = statement
        while case .if(let condition, let consequent, let alternative) = current {
            let condition = try expression(condition)
            branches.append((condition, try apart { try $0.statement(consequent) }.0))
            guard let alternative else {
                return branches.count == 1
                    ? JSIfStatement(branches[0].condition, branches[0].body, nil) : JSIfChain(branches, nil)
            }
            current = alternative
        }
        let (last, _) = try apart { try $0.statement(current) }
        if branches.count == 1 { return JSIfStatement(branches[0].condition, branches[0].body, last) }
        return JSIfChain(branches, last)
    }

    private mutating func handler(_ handler: JSBlockNode, _ parameter: JSPattern?) throws
        -> JSTryStatement.Handler
    {
        let lexicals = (parameter?.boundNames ?? []).map { JSLexicalName(name: $0, isConstant: false) }
        let (environment, parts) = try scoped(handler.catchLayout(), lexicals) { compiler in
            (
                try parameter.map { try compiler.binding($0, .parameter) },
                try compiler.apart { try $0.block(handler) }.0
            )
        }
        return .init(environment: environment, binding: parts.0, body: parts.1)
    }

    private mutating func variables(_ kind: JSVariableKind, _ declarators: [JSVariableDeclarator]) throws
        -> JSCompiledStatement?
    {
        if kind.isResource { throw Unsupported() }
        let mode = kind == .var ? BindingMode.assign : .lexical(mutable: kind == .let)
        var statements: [JSCompiledStatement] = []
        for declarator in declarators {
            let value = try declarator.initializer.map { try expression($0) }
            if let pattern = declarator.pattern {
                statements.append(
                    JSPatternStatement(try self.pattern(pattern, mode), value ?? JSConstant(.undefined))
                )
            } else if kind == .var {
                guard let value else { continue }
                statements.append(JSExpressionStatement(assign(declarator.name, value)))
            } else {
                statements.append(
                    JSInitializeStatement(
                        initialize(declarator.name, mode),
                        value ?? JSConstant(.undefined)
                    )
                )
            }
        }
        if statements.count <= 1 { return statements.first }
        return JSStatementList(statements)
    }

    // MARK: Patterns

    private mutating func binding(_ pattern: JSPattern, _ mode: BindingMode) throws -> JSCompiledBinding {
        switch pattern {
        case .target(.identifier(let identifier)):
            if case .assign = mode { return .variable(variable(identifier.name)) }
            return .initialize(initialize(identifier.name, mode))
        case .target(.member(let object, let key, _)):
            return .member(object: try expression(object), key: try expression(key))
        case .target: throw Unsupported()
        case .object, .array: return .pattern(try self.pattern(pattern, mode))
        }
    }

    private mutating func element(_ element: JSPatternElement, _ mode: BindingMode) throws
        -> JSCompiledPattern.Element
    {
        // A default value cannot use the names it is the default for.
        let initializer = try element.initializer.map { try expression($0) }
        return .init(binding: try binding(element.pattern, mode), initializer: initializer)
    }

    private mutating func pattern(_ pattern: JSPattern, _ mode: BindingMode) throws -> JSCompiledPattern {
        guard stackLimit.hasSpace else { throw Unsupported() }
        switch pattern {
        case .target: throw Unsupported()
        case .object(let properties, let rest):
            var compiled: [(key: JSObjectPattern.Key, element: JSCompiledPattern.Element)] = []
            for property in properties {
                let key: JSObjectPattern.Key
                switch property.key {
                case .fixed(let name):
                    key = .named(JSCompiledName(name: name, packed: name.packedASCII, caches: caches))
                case .computed(let expression): key = .computed(try self.expression(expression))
                }
                compiled.append((key, try element(property.element, mode)))
            }
            return JSObjectPattern(compiled, rest: try rest.map { try binding($0, mode) })
        case .array(let elements, let rest):
            var compiled: [JSCompiledPattern.Element?] = []
            for item in elements { compiled.append(try item.map { try element($0, mode) }) }
            return JSArrayPattern(compiled, rest: try rest.map { try binding($0, mode) })
        }
    }

    // MARK: Expressions

    private mutating func expression(_ expression: JSExpression) throws -> JSCompiledExpression {
        guard stackLimit.hasSpace else { throw Unsupported() }
        depth += 1
        defer { depth -= 1 }
        let compiled = try uncheckedExpression(expression)
        return depth.isMultiple(of: Self.checkedDepth) ? JSStackCheck(compiled) : compiled
    }

    private mutating func expressions(_ expressions: [JSExpression]) throws -> [JSCompiledExpression] {
        var result: [JSCompiledExpression] = []
        for expression in expressions { result.append(try self.expression(expression)) }
        return result
    }

    private mutating func uncheckedExpression(_ expression: JSExpression) throws -> JSCompiledExpression {
        if expression.staysEvaluated { return JSEvaluatedExpression(expression) }
        switch expression {
        case .literal(let value): return JSConstant(value)
        case .identifier(let identifier): return read(identifier.name)
        case .this: return thisRegister >= 0 ? JSRegisterRead(thisRegister) : JSEnvironmentThis()
        case .array(let elements):
            var compiled: [JSArrayLiteral.Element] = []
            for element in elements {
                switch element {
                case nil: compiled.append(.hole)
                case .spread(let operand)?: compiled.append(.spread(try self.expression(operand)))
                case let element?: compiled.append(.value(try self.expression(element)))
                }
            }
            return JSArrayLiteral(compiled)
        case .object(let properties):
            var compiled: [JSObjectLiteral.Property] = []
            for property in properties {
                var key: JSCompiledExpression?
                if case .computed(let expression) = property.key { key = try self.expression(expression) }
                compiled.append(.init(syntax: property, key: key, value: try self.expression(property.value)))
            }
            return JSObjectLiteral(compiled)
        case .template(let strings, let substitutions):
            return JSTemplate(strings, try expressions(substitutions))
        case .conditional(let condition, let consequent, let alternative):
            return JSConditional(
                try self.expression(condition),
                try self.expression(consequent),
                try self.expression(alternative)
            )
        case .function(let node): return JSFunctionLiteral(node)
        case .regExp(let pattern): return JSRegExpLiteral(pattern)
        case .unary(let operation, let operand): return try unary(operation, operand)
        case .binary(let left, let operation, let right): return try binary(left, operation, right)
        case .sequence(let items):
            var compiled = try expressions(items)
            guard let last = compiled.popLast() else { return JSConstant(.undefined) }
            return compiled.isEmpty ? last : JSSequence(compiled, last)
        case .assignment(let target, let operation, let value):
            return try assignment(target, operation, value)
        case .update(let target, let delta, let prefix):
            return try update(target, delta: delta, prefix: prefix)
        case .destructure(let pattern, let source):
            let source = try self.expression(source)
            return JSDestructuringAssignment(try self.pattern(pattern, .assign), source)
        case .member(let object, let key, let packed):
            let base = try self.expression(object)
            if case .literal(.string(let name)) = key {
                return JSNamedMember(base, compiledName(name, packed))
            }
            return JSElement(base, try self.expression(key))
        case .privateMember(let object, let name): return JSPrivateRead(try self.expression(object), name)
        case .optionalMember, .optionalPrivateMember: return try optionalMember(expression, endsChain: false)
        case .optionalChain(let chain):
            switch chain {
            case .optionalMember, .optionalPrivateMember: return try optionalMember(chain, endsChain: true)
            default: return JSOptionalChain(try self.expression(chain))
            }
        case .call(let callee, let arguments, let position):
            let target = try self.callee(callee)
            let operands = try self.arguments(arguments.expressions)
            let site = position.map(JSSourceSite.init)
            if let plain = target as? JSPlainCallee { return JSFunctionCall(plain, operands, site: site) }
            return JSCall(target, operands, site: site)
        case .optionalCall(let callee, let arguments, let position):
            return JSOptionalCall(
                try self.callee(callee),
                try self.arguments(arguments),
                site: position.map(JSSourceSite.init)
            )
        case .new(let callee, let arguments):
            return JSConstruction(callee, try self.expression(callee), try self.arguments(arguments))
        case .taggedTemplate, .dynamicImport, .importMeta, .class, .superMember, .superCall, .newTarget,
            .privateIn, .await, .yield, .yieldStar, .spread:
            preconditionFailure("the evaluator runs this syntax")
        }
    }

    private func compiledName(_ name: JSString, _ packed: PackedASCII?) -> JSCompiledName {
        JSCompiledName(name: name, packed: packed ?? name.packedASCII, caches: caches)
    }

    private func assignedName(_ name: JSString, _ packed: PackedASCII?) -> JSAssignedName {
        JSAssignedName(name: name, packed: packed ?? name.packedASCII, caches: caches)
    }

    private mutating func key(_ key: JSExpression, _ packed: PackedASCII? = nil) throws -> JSMemberTarget.Key
    {
        if case .literal(.string(let name)) = key { return .named(compiledName(name, packed)) }
        return .computed(try expression(key))
    }

    private mutating func optionalMember(_ expression: JSExpression, endsChain: Bool) throws
        -> JSOptionalMember
    {
        switch expression {
        case .optionalMember(let object, let key):
            let base = try self.expression(object)
            return JSOptionalMember(base, try self.key(key), endsChain: endsChain)
        case .optionalPrivateMember(let object, let name):
            return JSOptionalMember(try self.expression(object), .privateName(name), endsChain: endsChain)
        default: preconditionFailure("not an optional member")
        }
    }

    private mutating func callee(_ expression: JSExpression) throws -> JSCompiledCallee {
        switch expression {
        case .member(let object, let key, let packed):
            let base = try self.expression(object)
            if case .literal(.string(let name)) = key {
                return JSNamedCallee(expression, base, compiledName(name, packed))
            }
            return JSElementCallee(expression, base, try self.expression(key))
        case .privateMember(let object, let name):
            return JSPrivateCallee(expression, try self.expression(object), name)
        case .optionalMember, .optionalPrivateMember:
            return JSOptionalCallee(expression, try optionalMember(expression, endsChain: false))
        case .superMember: return JSEvaluatedCallee(expression)
        case .optionalChain(let chain): return JSChainCallee(expression, try callee(chain))
        default: return JSPlainCallee(expression, try self.expression(expression))
        }
    }

    private mutating func arguments(_ arguments: [JSExpression]) throws -> JSCompiledArguments {
        var operands: [JSCompiledExpression] = []
        var pattern: JSExpression?
        for argument in arguments {
            if case .spread(let operand) = argument {
                operands.append(try expression(operand))
            } else {
                operands.append(try expression(argument))
            }
            if arguments.count == 1, case .regExp = argument { pattern = argument }
        }
        let spreads = arguments.contains(where: \.isSpread) ? arguments.map(\.isSpread) : nil
        return JSCompiledArguments(operands, spreads: spreads, pattern: pattern)
    }

    private mutating func unary(_ operation: JSUnaryOperator, _ operand: JSExpression) throws
        -> JSCompiledExpression
    {
        switch (operation, operand) {
        case (.typeof, .identifier(let identifier)) where resolve(identifier.name)?.register == nil:
            return JSTypeofName(identifier.name)
        case (.minus, .literal(.number(let number))): return JSConstant(.number(-number))
        case (.delete, .member(let object, let key, _)):
            return JSDeleteMember(try expression(object), try expression(key))
        case (.delete, _): return JSSequence([try expression(operand)], JSConstant(.boolean(true)))
        case (.logicalNot, _): return JSNot(try expression(operand))
        default: return JSUnary(operation, try expression(operand))
        }
    }

    private mutating func binary(
        _ left: JSExpression,
        _ operation: JSBinaryOperator,
        _ right: JSExpression
    ) throws -> JSCompiledExpression {
        let x = try expression(left)
        let y = try expression(right)
        if let numeric = JSNumericOperation(operation) { return JSNumericBinary(x, numeric, operation, y) }
        if let numeric = JSNumericComparison(operation) { return JSComparison(x, numeric, operation, y) }
        switch operation {
        case .strictlyEqual: return JSStrictEquality(x, y, expected: true)
        case .strictlyNotEqual: return JSStrictEquality(x, y, expected: false)
        case .logicalAnd, .logicalOr, .nullishCoalescing: return JSLogical(x, operation, y)
        default: return JSGeneralBinary(x, operation, y)
        }
    }

    private func assign(_ name: String, _ value: JSCompiledExpression) -> JSCompiledExpression {
        if let found = resolve(name), let register = found.register, found.isInitialized, !found.isConstant {
            return JSRegisterAssignment(register, value)
        }
        let variable = variable(name)
        if let environment = variable as? JSEnvironmentVariable {
            return JSEnvironmentAssignment(environment, value)
        }
        return JSVariableAssignment(variable, value)
    }

    private mutating func assignment(
        _ target: JSExpression,
        _ operation: JSAssignmentOperator,
        _ value: JSExpression
    ) throws -> JSCompiledExpression {
        if case .identifier(let identifier) = target {
            let value = try expression(value)
            if operation == .assign { return assign(identifier.name, value) }
            let variable = variable(identifier.name)
            guard let binary = operation.binary else {
                return JSVariableLogicalAssignment(variable, operation, value)
            }
            if let register = variable as? JSRegisterVariable, register.constant == nil {
                return JSRegisterCompoundAssignment(register.index, binary, value)
            }
            if let environment = variable as? JSEnvironmentVariable {
                return JSEnvironmentCompoundAssignment(environment, binary, value)
            }
            return JSVariableCompoundAssignment(variable, binary, value)
        }
        guard operation == .assign else {
            let target = try memberTarget(target)
            return JSMemberCompoundAssignment(target, operation, try expression(value))
        }
        switch target {
        case .member(let object, let key, let packed):
            let base = try expression(object)
            if case .literal(.string(let name)) = key {
                return JSNamedAssignment(base, assignedName(name, packed), try expression(value))
            }
            return JSElementAssignment(base, try expression(key), try expression(value))
        case .privateMember(let object, let name):
            return JSPrivateAssignment(try expression(object), name, try expression(value))
        default: throw Unsupported()
        }
    }

    private mutating func memberTarget(_ target: JSExpression) throws -> JSMemberTarget {
        switch target {
        case .member(let object, let key, let packed):
            let assigned: JSAssignedName? =
                if case .literal(.string(let name)) = key { assignedName(name, packed) } else { nil }
            return JSMemberTarget(try expression(object), try self.key(key, packed), assigned)
        case .privateMember(let object, let name):
            return JSMemberTarget(try expression(object), .privateName(name))
        default: throw Unsupported()
        }
    }

    private mutating func update(_ target: JSExpression, delta: Double, prefix: Bool) throws
        -> JSCompiledExpression
    {
        guard case .identifier(let identifier) = target else {
            return JSMemberUpdate(try memberTarget(target), delta: delta, prefix: prefix)
        }
        let variable = variable(identifier.name)
        if let register = variable as? JSRegisterVariable, register.constant == nil {
            return JSRegisterUpdate(register.index, delta: delta, prefix: prefix)
        }
        if let environment = variable as? JSEnvironmentVariable {
            return JSEnvironmentUpdate(environment, delta: delta, prefix: prefix)
        }
        return JSVariableUpdate(variable, delta: delta, prefix: prefix)
    }
}
