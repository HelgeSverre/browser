extension JSFlow {
    enum LoopStep {
        case proceed
        case exit(JSFlow)
    }

    /// Applies the completion of a loop body.
    @inline(__always)
    func step(_ labels: [Int32], _ frame: JSFramePointer) -> LoopStep {
        switch self {
        case .normal, .continued: return .proceed
        case .broke: return .exit(.normal)
        case .continuedToLabel: return labels.contains(frame.pointee.label) ? .proceed : .exit(self)
        case .returned, .brokeToLabel: return .exit(self)
        }
    }
}

final class JSStatementList: JSCompiledStatement {
    let statements: JSNodeList<JSCompiledStatement>

    init(_ statements: [JSCompiledStatement]) { self.statements = JSNodeList(statements) }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        for index in 0..<statements.count {
            try interpreter.step()
            let flow = try statements.nodes[index]._withUnsafeGuaranteedRef { try $0.run(interpreter, frame) }
            if flow != .normal { return flow }
        }
        return .normal
    }
}

/// A statement with a source position for traces.
final class JSLocatedStatement: JSCompiledStatement {
    let site: JSSourceSite
    let statement: JSCompiledStatement

    init(_ site: JSSourceSite, _ statement: JSCompiledStatement) {
        self.site = site
        self.statement = statement
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        if let sourceStack = interpreter.sourceStack, sourceStack.unwinding != nil {
            sourceStack.unwinding = nil
        }
        let enclosing = frame.pointee.site
        frame.pointee.site = Unmanaged.passUnretained(site)
        let flow = try statement.run(interpreter, frame)
        frame.pointee.site = enclosing
        return flow
    }
}

/// Deeply nested statements check the native stack at intervals.
final class JSCheckedStatement: JSCompiledStatement {
    let statement: JSCompiledStatement

    init(_ statement: JSCompiledStatement) { self.statement = statement }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        try interpreter.checkStack()
        return try statement.run(interpreter, frame)
    }
}

final class JSEmptyStatement: JSCompiledStatement {
    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow { .normal }
}

final class JSExpressionStatement: JSCompiledStatement {
    let expression: JSCompiledExpression

    init(_ expression: JSCompiledExpression) { self.expression = expression }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        try expression.discard(interpreter, frame)
        return .normal
    }
}

/// `let name = value`, or a class declaration.
final class JSInitializeStatement: JSCompiledStatement {
    let initialization: JSInitialization
    let operand: JSCompiledExpression

    init(_ initialization: JSInitialization, _ operand: JSCompiledExpression) {
        self.initialization = initialization
        self.operand = operand
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        initialization.store(try operand.value(interpreter, frame), frame)
        return .normal
    }
}

/// Creates the functions a scope declares.
final class JSFunctionDeclarations: JSCompiledStatement {
    struct Declaration {
        let node: JSFunctionNode
        let initialization: JSInitialization
        let hoisted: Hoisting?
    }

    /// The `var` that a block-level declaration also assigns.
    enum Hoisting {
        case register(Int)
        case environment(String)
    }

    let declarations: [Declaration]

    init(_ declarations: [Declaration]) { self.declarations = declarations }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        for index in 0..<declarations.count {
            let declaration = declarations[index]
            let function = JSValue.object(
                interpreter.makeFunction(declaration.node, scope: frame.pointee.environment)
            )
            declaration.initialization.store(function, frame)
            switch declaration.hoisted {
            case nil: break
            case .register(let index)?: frame.pointee.registers[index] = function
            case .environment(let name)?:
                interpreter.varScope(of: frame.pointee.environment).declare(name, function)
            }
        }
        return .normal
    }
}

final class JSReturnStatement: JSCompiledStatement {
    let expression: JSCompiledExpression?

    init(_ expression: JSCompiledExpression?) { self.expression = expression }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        frame.pointee.result.pointee = try expression?.value(interpreter, frame) ?? .undefined
        return .returned
    }
}

final class JSThrowStatement: JSCompiledStatement {
    let expression: JSCompiledExpression

    init(_ expression: JSCompiledExpression) { self.expression = expression }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        throw JSThrow(value: try expression.value(interpreter, frame))
    }
}

final class JSIfStatement: JSCompiledStatement {
    let condition: JSCompiledExpression
    let consequent: JSCompiledStatement
    let alternative: JSCompiledStatement?

    init(
        _ condition: JSCompiledExpression,
        _ consequent: JSCompiledStatement,
        _ alternative: JSCompiledStatement?
    ) {
        self.condition = condition
        self.consequent = consequent
        self.alternative = alternative
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        if try condition.test(interpreter, frame) { return try consequent.run(interpreter, frame) }
        return try alternative?.run(interpreter, frame) ?? .normal
    }
}

/// The conditions of an `else if` chain, so that its length does not consume native stack.
final class JSIfChain: JSCompiledStatement {
    let branches: [(condition: JSCompiledExpression, body: JSCompiledStatement)]
    let alternative: JSCompiledStatement?

    init(
        _ branches: [(condition: JSCompiledExpression, body: JSCompiledStatement)],
        _ alternative: JSCompiledStatement?
    ) {
        self.branches = branches
        self.alternative = alternative
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        for index in 0..<branches.count {
            if try branches[index].condition.test(interpreter, frame) {
                return try branches[index].body.run(interpreter, frame)
            }
            try interpreter.step()
        }
        return try alternative?.run(interpreter, frame) ?? .normal
    }
}

final class JSJump: JSCompiledStatement {
    let flow: JSFlow
    let label: Int32

    init(_ flow: JSFlow, label: Int32 = -1) {
        self.flow = flow
        self.label = label
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        if label >= 0 { frame.pointee.label = label }
        return flow
    }
}

final class JSLabeledStatement: JSCompiledStatement {
    let label: Int32
    let statement: JSCompiledStatement

    init(_ label: Int32, _ statement: JSCompiledStatement) {
        self.label = label
        self.statement = statement
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        let flow = try statement.run(interpreter, frame)
        return flow == .brokeToLabel && frame.pointee.label == label ? .normal : flow
    }
}

// MARK: Environments

/// The bindings of a block that closures can reach.
struct JSBlockEnvironment {
    let lexicals: [JSLexicalName]
    let layout: JSLayoutToken
    let functionCount: Int
}

extension JSInterpreter {
    @inline(never)
    func makeScope(_ environment: JSBlockEnvironment, parent: JSScope) -> JSScope {
        let scope = makeScope(parent: parent)
        setStaticLayout(scope, environment.layout)
        scope.reserveBindings(environment.lexicals.count + environment.functionCount)
        declareUninitialized(environment.lexicals, in: scope)
        return scope
    }

    /// Runs `body` with `scope` as the current environment of the frame.
    @inline(__always)
    func with<T>(_ scope: JSScope, _ frame: JSFramePointer, _ body: () throws -> T) rethrows -> T {
        let enclosing = frame.pointee.scope
        frame.pointee.scope = Unmanaged.passUnretained(scope).toOpaque()
        defer { frame.pointee.scope = enclosing }
        return try withExtendedLifetime(scope) { try body() }
    }
}

final class JSBlockStatement: JSCompiledStatement {
    let environment: JSBlockEnvironment
    let body: JSCompiledStatement

    init(_ environment: JSBlockEnvironment, _ body: JSCompiledStatement) {
        self.environment = environment
        self.body = body
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        let scope = interpreter.makeScope(environment, parent: frame.pointee.environment)
        defer { interpreter.recycleScopeIfUnregistered(scope) }
        return try interpreter.with(scope, frame) { try body.run(interpreter, frame) }
    }
}

// MARK: Loops

final class JSWhileStatement: JSCompiledStatement {
    let condition: JSCompiledExpression
    let body: JSCompiledStatement
    let labels: [Int32]
    /// A `do` loop runs its body before the first test.
    let testsFirst: Bool

    init(
        _ condition: JSCompiledExpression,
        _ body: JSCompiledStatement,
        labels: [Int32],
        testsFirst: Bool
    ) {
        self.condition = condition
        self.body = body
        self.labels = labels
        self.testsFirst = testsFirst
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        if testsFirst, try !condition.test(interpreter, frame) { return .normal }
        repeat {
            try interpreter.step()
            if case .exit(let flow) = try body.run(interpreter, frame).step(labels, frame) { return flow }
        } while try condition.test(interpreter, frame)
        return .normal
    }
}

final class JSForStatement: JSCompiledStatement {
    let environment: JSBlockEnvironment?
    let initializer: JSCompiledStatement?
    let condition: JSCompiledExpression?
    let update: JSCompiledExpression?
    let body: JSCompiledStatement
    let labels: [Int32]

    init(
        environment: JSBlockEnvironment?,
        initializer: JSCompiledStatement?,
        condition: JSCompiledExpression?,
        update: JSCompiledExpression?,
        body: JSCompiledStatement,
        labels: [Int32]
    ) {
        self.environment = environment
        self.initializer = initializer
        self.condition = condition
        self.update = update
        self.body = body
        self.labels = labels
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        guard let environment else {
            _ = try initializer?.run(interpreter, frame)
            while try condition?.test(interpreter, frame) ?? true {
                try interpreter.step()
                if case .exit(let flow) = try body.run(interpreter, frame).step(labels, frame) {
                    return flow
                }
                try update?.discard(interpreter, frame)
            }
            return .normal
        }
        return try run(interpreter, frame, in: environment)
    }

    /// Each iteration gets a copy of the bindings that closures can capture.
    @inline(never)
    private func run(
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer,
        in environment: JSBlockEnvironment
    ) throws -> JSFlow {
        let enclosing = frame.pointee.scope
        var scope = interpreter.makeScope(environment, parent: frame.pointee.environment)
        defer {
            frame.pointee.scope = enclosing
            interpreter.recycleScopeIfUnregistered(scope)
        }
        frame.pointee.scope = Unmanaged.passUnretained(scope).toOpaque()
        func advance() {
            let copy = interpreter.copyBindings(of: scope)
            interpreter.recycleScopeIfUnregistered(scope)
            scope = copy
            frame.pointee.scope = Unmanaged.passUnretained(copy).toOpaque()
        }
        _ = try initializer?.run(interpreter, frame)
        advance()
        while try condition?.test(interpreter, frame) ?? true {
            try interpreter.step()
            if case .exit(let flow) = try body.run(interpreter, frame).step(labels, frame) { return flow }
            advance()
            try update?.discard(interpreter, frame)
        }
        return .normal
    }
}

final class JSForInStatement: JSCompiledStatement {
    /// The loop's names that closures can reach, in a new record for each iteration.
    let environment: JSBlockEnvironment?
    let binding: JSCompiledBinding
    let subject: JSCompiledExpression
    let isOf: Bool
    let body: JSCompiledStatement
    let labels: [Int32]

    init(
        environment: JSBlockEnvironment?,
        binding: JSCompiledBinding,
        subject: JSCompiledExpression,
        isOf: Bool,
        body: JSCompiledStatement,
        labels: [Int32]
    ) {
        self.environment = environment
        self.binding = binding
        self.subject = subject
        self.isOf = isOf
        self.body = body
        self.labels = labels
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        // The subject sees the loop's names before their initialization.
        let value = try withEnvironment(interpreter, frame) { try subject.value(interpreter, frame) }
        let source = try JSIterationSource(value, isOf: isOf, using: interpreter)
        while let item = try source.next(using: interpreter) {
            try interpreter.step()
            guard case .values(let record) = source else {
                let flow = try iterate(item, interpreter, frame)
                if case .exit(let exit) = flow.step(labels, frame) { return exit }
                continue
            }
            let flow = try interpreter.closingOnThrow(record) { try iterate(item, interpreter, frame) }
            guard case .exit(let exit) = flow.step(labels, frame) else { continue }
            try interpreter.iteratorClose(record)
            return exit
        }
        return .normal
    }

    @inline(__always)
    private func iterate(_ item: JSValue, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws
        -> JSFlow
    {
        try withEnvironment(interpreter, frame) {
            try binding.assign(item, interpreter, frame)
            return try body.run(interpreter, frame)
        }
    }

    @inline(__always)
    private func withEnvironment<T>(
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer,
        _ operation: () throws -> T
    ) throws -> T {
        guard let environment else { return try operation() }
        let scope = interpreter.makeScope(environment, parent: frame.pointee.environment)
        defer { interpreter.recycleScopeIfUnregistered(scope) }
        return try interpreter.with(scope, frame, operation)
    }
}

// MARK: Switch and try

final class JSSwitchStatement: JSCompiledStatement {
    let subject: JSCompiledExpression
    let environment: JSBlockEnvironment?
    let functions: JSCompiledStatement?
    /// The first clause for each number, when every test is a number literal.
    let literals: [Double: Int]?
    let tests: JSNodeList<JSCompiledExpression>
    /// The clause of each test, which skips `default`.
    let clauses: [Int]
    let fallback: Int?
    let bodies: JSNodeList<JSCompiledStatement>

    init(
        subject: JSCompiledExpression,
        environment: JSBlockEnvironment?,
        functions: JSCompiledStatement?,
        tests: [JSCompiledExpression?],
        bodies: [JSCompiledStatement]
    ) {
        self.subject = subject
        self.environment = environment
        self.functions = functions
        var present: [JSCompiledExpression] = []
        var clauses: [Int] = []
        var literals: [Double: Int]? = [:]
        for case (let index, let test?) in tests.enumerated() {
            present.append(test)
            clauses.append(index)
            if case .number(let number)? = (test as? JSConstant)?.constant, !number.isNaN {
                if literals?[number] == nil { literals?[number] = index }
            } else {
                literals = nil
            }
        }
        self.literals = literals
        self.tests = JSNodeList(present)
        self.clauses = clauses
        fallback = tests.firstIndex { $0 == nil }
        self.bodies = JSNodeList(bodies)
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        let value = try subject.value(interpreter, frame)
        guard let environment else { return try run(value, interpreter, frame) }
        let scope = interpreter.makeScope(environment, parent: frame.pointee.environment)
        defer { interpreter.recycleScopeIfUnregistered(scope) }
        return try interpreter.with(scope, frame) {
            _ = try functions?.run(interpreter, frame)
            return try run(value, interpreter, frame)
        }
    }

    private func run(_ value: JSValue, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws
        -> JSFlow
    {
        guard let start = try start(value, interpreter, frame) else { return .normal }
        for index in start..<bodies.count {
            let flow = try bodies.nodes[index]._withUnsafeGuaranteedRef { try $0.run(interpreter, frame) }
            if flow == .broke { return .normal }
            if flow != .normal { return flow }
        }
        return .normal
    }

    @inline(__always)
    private func start(_ value: JSValue, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws
        -> Int?
    {
        if case .number(let number) = value {
            if let literals { return literals[number] ?? fallback }
            for index in 0..<tests.count {
                let candidate = try tests.nodes[index]._withUnsafeGuaranteedRef {
                    try $0.number(interpreter, frame)
                }
                if candidate == number { return clauses[index] }
                if candidate == nil { interpreter.dropOperand() }
            }
            return fallback
        }
        if literals != nil { return fallback }
        for index in 0..<tests.count {
            let candidate = try tests.nodes[index]._withUnsafeGuaranteedRef {
                try $0.value(interpreter, frame)
            }
            if JSInterpreter.isStrictlyEqual(value, candidate) { return clauses[index] }
        }
        return fallback
    }
}

final class JSTryStatement: JSCompiledStatement {
    struct Handler {
        let environment: JSBlockEnvironment?
        let binding: JSCompiledBinding?
        let body: JSCompiledStatement
    }

    let block: JSCompiledStatement
    let handler: Handler?
    let finalizer: JSCompiledStatement?

    init(_ block: JSCompiledStatement, handler: Handler?, finalizer: JSCompiledStatement?) {
        self.block = block
        self.handler = handler
        self.finalizer = finalizer
    }

    override func run(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        guard finalizer != nil else { return try runProtected(interpreter, frame) }
        let site = frame.pointee.site
        let flow: JSFlow
        do {
            flow = try runProtected(interpreter, frame)
        } catch {
            interpreter.snapshotUnwinding()
            // Exhausted budgets and host failures are not observable by the script.
            guard interpreter.catchValue(for: error) != nil else { throw error }
            frame.pointee.site = site
            let exit = try runFinalizer(interpreter, frame)
            if exit != .normal { return exit }
            throw error
        }
        // The finalizer can use the completion state of the frame for its own statements.
        let label = frame.pointee.label
        let result = frame.pointee.result.pointee
        let exit = try runFinalizer(interpreter, frame)
        if exit != .normal { return exit }
        frame.pointee.label = label
        frame.pointee.result.pointee = result
        return flow
    }

    private func runFinalizer(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        let unwinding = interpreter.sourceStack?.unwinding
        let flow = try finalizer?.run(interpreter, frame) ?? .normal
        interpreter.sourceStack?.unwinding = unwinding
        return flow
    }

    private func runProtected(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSFlow {
        guard let handler else { return try block.run(interpreter, frame) }
        let site = frame.pointee.site
        do {
            return try block.run(interpreter, frame)
        } catch {
            interpreter.snapshotUnwinding()
            guard let thrown = interpreter.catchValue(for: error) else { throw error }
            frame.pointee.site = site
            return try handle(thrown, handler, interpreter, frame)
        }
    }

    @inline(never)
    private func handle(
        _ thrown: JSValue,
        _ handler: Handler,
        _ interpreter: JSInterpreter,
        _ frame: JSFramePointer
    ) throws -> JSFlow {
        guard let environment = handler.environment else {
            try handler.binding?.assign(thrown, interpreter, frame)
            return try handler.body.run(interpreter, frame)
        }
        let scope = interpreter.makeScope(environment, parent: frame.pointee.environment)
        defer { interpreter.recycleScopeIfUnregistered(scope) }
        return try interpreter.with(scope, frame) {
            try handler.binding?.assign(thrown, interpreter, frame)
            return try handler.body.run(interpreter, frame)
        }
    }
}
