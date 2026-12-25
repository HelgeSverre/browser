import Foundation
import Platform

/// Lowers a function body to `JSBytecode`.
///
/// A name that no closure can reach lives in a register. Above the names lie the temporaries of the
/// expression being compiled, which are given out and taken back like a stack. Every other name lives in
/// an environment record, as do the names of the code around the function.
struct JSBytecodeCompiler {
    enum Failure: Error {
        /// The function uses syntax that has no instructions, whoever calls it.
        case unsupportedSyntax
        /// This call has too little native stack left to compile the function.
        case stackExhausted
    }

    private struct Name {
        /// Nil for a name in an environment record.
        let register: Int?
        /// The position of that record in `records`.
        var record = 0
        var isConstant = false
        /// A name in a register is unusable in the source before its declaration. No closure can reach
        /// it, so the order in the source is the order of execution.
        var isInitialized = true
    }

    /// A name that an assignment gives a value.
    private struct Variable {
        let name: Name?
        let identifier: String
        /// The register that says where the name was when the assignment began, if it matters.
        var reference: Int?
    }

    /// A statement that `break` or `continue` can name.
    private struct Target {
        let labels: [JSString]
        let end: JSBytecodeAssembler.Label
        /// The start of the next iteration, or nil if the statement is not a loop.
        let next: JSBytecodeAssembler.Label?
        /// The number of `records` at both labels.
        let recordCount: Int
    }

    /// Where an expression leaves its value.
    private struct Destination {
        let register: Int
        /// Nothing can read the register before the value is complete, so parts of the expression can
        /// use it. Otherwise the last instruction of the expression writes it.
        let isScratch: Bool
    }

    /// A property whose object and key are in registers.
    private enum Reference {
        case named(object: Int, JSString, PackedASCII?)
        case element(object: Int, key: Int)
        case privateName(object: Int, String)
    }

    private let node: JSFunctionNode
    private let names: JSFunctionNames
    private let stackLimit: NativeStackLimit
    private var assembler = JSBytecodeAssembler()
    private var scopes: [[JSString: Name]] = []
    /// The environment records of the function that are entered here, the innermost one last.
    private var records: [JSBlockEnvironment] = []
    /// The names used from each of the records, after those used from outside of all.
    private var variablesOfRecords: [[JSString: JSBytecodeAssembler.Variable]] = [[:]]
    private var targets: [Target] = []
    /// Where the optional chains around the current expression go on without a value, the innermost one
    /// last.
    private var chainExits: [JSBytecodeAssembler.Label] = []
    /// The registers up to here belong to names, and those above to temporaries.
    private var nameLimit = 0
    private var nextRegister = 0
    private var registerCount = 0
    /// The steps of the function or loop being compiled: one, and one for each statement that every
    /// run of it reaches in order. The statements in a branch or in an inner loop do not count.
    private var steps = 1

    /// `JS_BYTECODE=0` in the environment leaves every function to `JSFunctionCompiler`, for tests that
    /// compare the two.
    static let isEnabled = ProcessInfo.processInfo.environment["JS_BYTECODE"] != "0"

    /// Throws a `Failure` when another engine has to run `node`.
    static func compile(_ node: JSFunctionNode, stackLimit: NativeStackLimit) throws -> JSBytecode {
        guard isEnabled, !node.isAsync, !node.isGenerator, !node.usesDirectEval,
            node.kind != .derivedConstructor, node.formals == nil
        else { throw Failure.unsupportedSyntax }
        guard let names = JSFunctionNames.names(of: node, stackLimit: stackLimit) else {
            throw Failure.stackExhausted
        }
        guard !names.isOpen else { throw Failure.unsupportedSyntax }
        var compiler = JSBytecodeCompiler(node, names, stackLimit)
        return try compiler.function()
    }

    private init(_ node: JSFunctionNode, _ names: JSFunctionNames, _ stackLimit: NativeStackLimit) {
        self.node = node
        self.names = names
        self.stackLimit = stackLimit
    }

    private func checkStack() throws {
        guard stackLimit.hasSpace else { throw Failure.stackExhausted }
    }

    // MARK: Function

    private mutating func function() throws -> JSBytecode {
        var captured = names.captured[ObjectIdentifier(node)] ?? []
        var entry = JSBytecodeEntry()
        entry.isCallable = node.kind == .normal
        entry.isConstructor = node.kind == .baseConstructor || node.isOrdinaryConstructor
        entry.returnsObject = node.returnsObjectWithoutReceiver
        entry.takesArguments =
            node.usesArguments && !node.isArrow && !node.parameters.contains("arguments")
            && !node.declarations.lexicals.contains { $0.name == "arguments" }
        entry.mirrorsParameters = entry.takesArguments && !node.strict && !node.parameters.isEmpty
        if entry.mirrorsParameters { captured.formUnion(node.parameters.map { JSString($0) }) }
        var declared: [JSString: Name] = [:]
        // The last of several parameters with one name provides its value.
        for name in node.parameters {
            let register = register()
            declared[JSString(name)] = Name(register: captured.contains(JSString(name)) ? nil : register)
        }
        let arguments = entry.takesArguments ? register() : nil
        if arguments != nil {
            declared["arguments"] = Name(register: captured.contains("arguments") ? nil : arguments)
        }
        for name in node.varNames where declared[JSString(name)] == nil {
            declared[JSString(name)] = Name(register: captured.contains(JSString(name)) ? nil : register())
        }
        declare(node.declarations.lexicals, node.declarations.functions, captured, in: &declared)
        scopes.append(declared)
        nameLimit = nextRegister
        let needsReceiver = !node.isArrow && (node.usesThis || node.usesFunctionObject)
        let holdsFunction = !node.isArrow && node.usesFunctionObject
        let holdsReceiver = needsReceiver && (holdsFunction || names.capturesThis)
        var environment: JSFunctionEnvironment?
        if !captured.isEmpty || holdsReceiver {
            let block = enterRecord(
                captured,
                node.declarations.lexicals,
                node.declarations.functions,
                variables: node.parameters + node.varNames + (entry.takesArguments ? ["arguments"] : [])
            )
            environment = JSFunctionEnvironment(
                block: block,
                holdsReceiver: holdsReceiver,
                holdsFunction: holdsFunction
            )
        }
        for (register, name) in node.parameters.enumerated() where captured.contains(JSString(name)) {
            initialize(name, register)
        }
        if let arguments { initialize("arguments", arguments) }
        try functions(node.declarations.functions)
        for statement in node.body { try self.statement(statement) }
        let result = register()
        assembler.position = nil
        assembler.emit(.loadUndefined, .register(result))
        assembler.emit(.return, .register(result))
        return assembler.finish(
            name: node.name ?? node.inferredName,
            strict: node.strict,
            referrer: node.dynamicImportReferrer,
            registerCount: registerCount,
            parameterCount: node.parameters.count,
            needsReceiver: needsReceiver,
            environment: environment,
            entry: entry,
            entrySteps: steps
        )
    }

    // MARK: Names and registers

    private mutating func register() -> Int {
        let index = nextRegister
        nextRegister += 1
        registerCount = max(registerCount, nextRegister)
        return index
    }

    private mutating func temporary() -> Destination { Destination(register: register(), isScratch: true) }

    /// Gives the names of a scope their places. Those in `captured` live in the record that it is about to
    /// enter.
    private mutating func declare(
        _ lexicals: [JSLexicalName],
        _ functions: [JSFunctionNode],
        _ captured: Set<JSString>,
        in names: inout [JSString: Name]
    ) {
        for lexical in lexicals {
            let name = JSString(lexical.name)
            names[name] =
                captured.contains(name)
                ? Name(register: nil, record: records.count, isConstant: lexical.isConstant)
                : Name(register: register(), isConstant: lexical.isConstant, isInitialized: false)
        }
        for function in functions where names[JSString(function.declarationName)] == nil {
            let name = JSString(function.declarationName)
            names[name] =
                captured.contains(name)
                ? Name(register: nil, record: records.count) : Name(register: register())
        }
    }

    /// Makes the names in `captured` those of the innermost record from here on.
    private mutating func enterRecord(
        _ captured: Set<JSString>,
        _ lexicals: [JSLexicalName],
        _ functions: [JSFunctionNode],
        variables: [String] = []
    ) -> JSBlockEnvironment {
        let layout = JSEnvironmentLayout(
            variables: variables.filter { captured.contains(JSString($0)) }.map(JSIdentifier.init),
            lexicals: lexicals.filter { captured.contains(JSString($0.name)) },
            functions: functions.map(\.declarationName).filter { captured.contains(JSString($0)) }
        )
        let record = JSBlockEnvironment(names: layout, layout: JSLayoutToken())
        records.append(record)
        variablesOfRecords.append([:])
        return record
    }

    /// Compiles `body` in a new scope, which gets a record if `identity` has captured names.
    private mutating func scoped(
        _ identity: JSLayoutToken,
        _ lexicals: [JSLexicalName],
        _ functions: [JSFunctionNode] = [],
        _ body: (inout JSBytecodeCompiler, _ hasRecord: Bool) throws -> Void
    ) throws {
        let captured = names.captured[ObjectIdentifier(identity)] ?? []
        var declared: [JSString: Name] = [:]
        declare(lexicals, functions, captured, in: &declared)
        scopes.append(declared)
        nameLimit = nextRegister
        if !captured.isEmpty {
            assembler.emit(.pushScope, .block(enterRecord(captured, lexicals, functions)))
        }
        try body(&self, !captured.isEmpty)
        if !captured.isEmpty {
            assembler.emit(.popScope)
            records.removeLast()
            variablesOfRecords.removeLast()
        }
        scopes.removeLast()
    }

    /// Function declarations take effect when their scope is entered.
    private mutating func functions(_ functions: [JSFunctionNode], hoisting: Bool = false) throws {
        for function in functions {
            let firstTemporary = nextRegister
            defer { nextRegister = firstTemporary }
            let name = function.declarationName
            let register = resolve(name)?.register ?? register()
            assembler.emit(.newFunction, .register(register), .function(function))
            initialize(name, register)
            guard hoisting, function.hoistsToVarScope else { continue }
            guard let variable = scopes[0][JSString(name)] else { throw Failure.unsupportedSyntax }
            if let target = variable.register {
                move(register, into: target)
            } else {
                assembler.emit(.hoistFunction, .name(JSString(name), name.packedASCII), .register(register))
            }
        }
    }

    /// The name in the innermost scope that has it, or nil for one from outside of the function.
    private func resolve(_ name: String) -> Name? {
        let name = JSString(name)
        for scope in scopes.reversed() { if let found = scope[name] { return found } }
        return nil
    }

    /// The operand for a name that lives in a record.
    private mutating func variable(_ name: String) -> JSBytecodeAssembler.Operand {
        let key = JSString(name)
        if let known = variablesOfRecords[records.count][key] { return .variable(known) }
        let identifier = JSIdentifier(name)
        var cache = JSEnvironmentCache(identifier.packed)
        if let packed = identifier.packed, let record = resolve(name)?.record, let start = records.last,
            record < records.count, let slot = records[record].names.bindings.slotIndex(for: packed)
        {
            cache = JSEnvironmentCache(
                packed,
                from: start.layout,
                to: records[record].layout,
                distance: records.count - 1 - record,
                slot: slot
            )
        }
        let variable = assembler.makeVariable(JSEnvironmentSite(cache: cache, identifier: identifier))
        variablesOfRecords[records.count][key] = variable
        return .variable(variable)
    }

    /// Gives a name of the innermost scope its first value.
    private mutating func initialize(_ name: String, _ value: Int) {
        if let register = resolve(name)?.register {
            move(value, into: register)
            markInitialized(name)
        } else {
            assembler.emit(.initializeVariable, variable(name), .register(value))
        }
    }

    /// The source can use `name` from here on.
    private mutating func markInitialized(_ name: String) {
        let name = JSString(name)
        for index in scopes.indices.reversed() where scopes[index][name] != nil {
            scopes[index][name]!.isInitialized = true
            return
        }
    }

    // MARK: Statements

    /// Compiles statements that not every run of the function or loop reaches, and returns the steps
    /// that a loop with these statements takes.
    @discardableResult
    private mutating func apart(_ compile: (inout JSBytecodeCompiler) throws -> Void) rethrows -> Int {
        let enclosing = steps
        steps = 1
        defer { steps = enclosing }
        try compile(&self)
        return steps
    }

    /// Compiles one statement. `labels` are the labels in front of it.
    private mutating func statement(_ statement: JSStatement, labels: [JSString] = []) throws {
        try checkStack()
        let firstTemporary = nextRegister
        nameLimit = firstTemporary
        defer {
            nameLimit = firstTemporary
            nextRegister = firstTemporary
        }
        switch statement {
        case .located, .empty, .debugger, .function, .block, .labeled: break
        default: steps += 1
        }
        switch statement {
        case .located(let position, let body):
            let enclosing = assembler.position
            assembler.position = assembler.makePosition(position)
            try self.statement(body, labels: labels)
            assembler.position = enclosing
        case .empty, .debugger, .function: break
        case .expression(let expression): try effect(expression)
        case .block(let block):
            let declarations = block.declarations
            try scoped(declarations.layout, declarations.lexicals, declarations.functions) { compiler, _ in
                try compiler.functions(declarations.functions, hoisting: true)
                for statement in block.statements { try compiler.statement(statement) }
            }
        case .variable(let kind, let declarators): try variables(kind, declarators)
        case .return(let expression):
            guard let expression else {
                let result = register()
                assembler.emit(.loadUndefined, .register(result))
                assembler.emit(.return, .register(result))
                return
            }
            assembler.emit(.return, .register(try operand(expression)))
        case .throw(let expression): assembler.emit(.throw, .register(try operand(expression)))
        case .if: try conditional(statement)
        case .while(let condition, let body):
            try loop(labels) { compiler, target in
                try compiler.jump(to: target.end, if: condition, is: false)
                try compiler.iterations(target, while: condition) { try $0.statement(body) }
            }
        case .doWhile(let body, let condition):
            try loop(labels) { compiler, target in
                try compiler.iterations(target, while: condition) { try $0.statement(body) }
            }
        case .for(let initializer, let test, let update, let body, let perIteration, _):
            if initializer?.isResourceDeclaration == true { throw Failure.unsupportedSyntax }
            func compile(_ compiler: inout JSBytecodeCompiler, copiesRecord: Bool) throws {
                if let initializer { try compiler.statement(initializer) }
                if copiesRecord { compiler.assembler.emit(.copyScope) }
                try compiler.loop(labels) { compiler, target in
                    if let test { try compiler.jump(to: target.end, if: test, is: false) }
                    try compiler.iterations(
                        target,
                        while: test,
                        update: update,
                        copiesRecord: copiesRecord
                    ) { try $0.statement(body) }
                }
            }
            if let layout = perIteration.first?.layout {
                try scoped(layout, perIteration) { try compile(&$0, copiesRecord: $1) }
            } else {
                try compile(&self, copiesRecord: false)
            }
        case .break(let label):
            guard
                let target = targets.last(where: { target in
                    label.map(target.labels.contains) ?? (target.next != nil)
                })
            else { throw Failure.unsupportedSyntax }
            leave(target, to: target.end)
        case .continue(let label):
            guard
                let target = targets.last(where: { target in
                    target.next != nil && label.map(target.labels.contains) != false
                }), let next = target.next
            else { throw Failure.unsupportedSyntax }
            leave(target, to: next)
        case .labeled(let name, let body):
            let end = assembler.makeLabel()
            targets.append(Target(labels: [name], end: end, next: nil, recordCount: records.count))
            try self.statement(body, labels: labels + [name])
            targets.removeLast()
            assembler.bind(end)
        case .classDeclaration(let node):
            guard let name = node.name else { return }
            let register = register()
            assembler.emit(.evaluate, .register(register), .expression(.class(node)))
            initialize(name, register)
        case .moduleDefault, .forIn, .try, .switch, .with: throw Failure.unsupportedSyntax
        }
    }

    /// Goes to a label of an enclosing statement, out of the records entered since.
    private mutating func leave(_ target: Target, to label: JSBytecodeAssembler.Label) {
        for _ in target.recordCount..<records.count { assembler.emit(.popScope) }
        assembler.emit(.jump, .label(label))
    }

    private mutating func loop(
        _ labels: [JSString],
        _ compile: (inout JSBytecodeCompiler, Target) throws -> Void
    ) throws {
        let target = Target(
            labels: labels,
            end: assembler.makeLabel(),
            next: assembler.makeLabel(),
            recordCount: records.count
        )
        targets.append(target)
        try compile(&self, target)
        targets.removeLast()
        assembler.bind(target.end)
    }

    /// The iterations of a loop from the start of its first one. The condition is compiled again at the
    /// end, so that an iteration takes one jump.
    private mutating func iterations(
        _ target: Target,
        while condition: JSExpression?,
        update: JSExpression? = nil,
        copiesRecord: Bool = false,
        _ body: (inout JSBytecodeCompiler) throws -> Void
    ) throws {
        let start = assembler.makeLabel()
        assembler.bind(start)
        let steps = try apart(body)
        if let next = target.next { assembler.bind(next) }
        if copiesRecord { assembler.emit(.copyScope) }
        if let update { try effect(update) }
        if let condition { try jump(to: target.end, if: condition, is: false) }
        assembler.emit(.loop, .label(start), .cost(steps))
    }

    /// The length of an `else if` chain does not add to the nesting.
    private mutating func conditional(_ statement: JSStatement) throws {
        let end = assembler.makeLabel()
        var current = statement
        while case .if(let condition, let consequent, let alternative) = current {
            let other = assembler.makeLabel()
            try jump(to: other, if: condition, is: false)
            try apart { try $0.statement(consequent) }
            if alternative != nil { assembler.emit(.jump, .label(end)) }
            assembler.bind(other)
            guard let alternative else {
                assembler.bind(end)
                return
            }
            current = alternative
        }
        try apart { try $0.statement(current) }
        assembler.bind(end)
    }

    private mutating func variables(_ kind: JSVariableKind, _ declarators: [JSVariableDeclarator]) throws {
        if kind.isResource { throw Failure.unsupportedSyntax }
        for declarator in declarators {
            guard declarator.pattern == nil else { throw Failure.unsupportedSyntax }
            if kind == .var {
                let firstTemporary = nextRegister
                if let value = declarator.initializer { _ = try assign(value, to: declarator.name) }
                nextRegister = firstTemporary
                continue
            }
            let firstTemporary = nextRegister
            defer { nextRegister = firstTemporary }
            var source = resolve(declarator.name)?.register
            if let register = source {
                let value = declarator.initializer ?? .literal(.undefined)
                try self.value(value, into: Destination(register: register, isScratch: true))
            } else {
                source = try operand(declarator.initializer ?? .literal(.undefined))
            }
            if let source { initialize(declarator.name, source) }
        }
    }

    // MARK: Expressions

    /// The register that has the value of an expression: the one of a name that the expression reads or
    /// assigns, or else the scratch register, or else a new temporary.
    private mutating func operand(_ expression: JSExpression, scratch: Destination? = nil) throws -> Int {
        switch expression {
        case _ where expression.staysEvaluated: break
        case .this: if !node.isArrow { return JSBytecode.thisRegister }
        case .identifier(let identifier):
            if let name = resolve(identifier.name), name.isInitialized, let register = name.register {
                return register
            }
        case .assignment(.identifier(let identifier), let operation, let value):
            return try assign(value, operation, to: identifier.name, scratch: scratch)
        case .update(.identifier(let identifier), let delta, true):
            return update(identifier.name, by: delta, scratch: scratch)
        case .assignment(let target, let operation, let value):
            return try assign(value, operation, to: target, scratch: scratch)
        case .update(let target, let delta, true):
            return try update(target, by: delta, scratch: scratch)
        default: break
        }
        let destination = if let scratch, scratch.isScratch { scratch } else { temporary() }
        try value(expression, into: destination)
        return destination.register
    }

    /// The same for an operand that is used after `siblings` have run, which can assign the name.
    private mutating func operand(
        _ expression: JSExpression,
        before siblings: JSExpression...,
        scratch: Destination? = nil
    ) throws -> Int {
        var register = try operand(expression, scratch: scratch)
        for sibling in siblings { register = try preserved(register, from: sibling, scratch: scratch) }
        return register
    }

    /// `register`, or a copy of it if the expression can assign the name that lives there.
    private mutating func preserved(
        _ register: Int,
        from expression: JSExpression,
        scratch: Destination? = nil
    ) throws -> Int {
        guard register >= 0, register < nameLimit, assigns(expression, register) else { return register }
        let copy = if let scratch, scratch.isScratch { scratch } else { temporary() }
        assembler.emit(.move, .register(copy.register), .register(register))
        return copy.register
    }

    /// Whether running the expression can assign the name in a register.
    private func assigns(_ expression: JSExpression, _ register: Int) -> Bool {
        var rest = [expression]
        while let expression = rest.popLast() {
            switch expression {
            // No other code can reach a name in a register, neither closures nor evaluated syntax.
            case .spread(let operand): rest.append(operand)
            case _ where expression.staysEvaluated: break
            case .literal, .identifier, .this, .function, .regExp: break
            case .unary(_, let operand), .optionalChain(let operand),
                .privateMember(let operand, _), .optionalPrivateMember(let operand, _):
                rest.append(operand)
            case .member(let object, let key, _), .optionalMember(let object, let key):
                rest += [object, key]
            case .array(let elements): rest += elements.compactMap(\.self)
            case .object(let properties):
                for property in properties {
                    if case .computed(let key) = property.key { rest.append(key) }
                    rest.append(property.value)
                }
            case .template(_, let substitutions): rest += substitutions
            case .binary(let left, _, let right): rest += [left, right]
            case .conditional(let condition, let consequent, let alternative):
                rest += [condition, consequent, alternative]
            case .sequence(let items): rest += items
            case .assignment(.identifier(let identifier), _, let value):
                if resolve(identifier.name)?.register == register { return true }
                rest.append(value)
            case .update(.identifier(let identifier), _, _):
                if resolve(identifier.name)?.register == register { return true }
            case .assignment(let target, _, let value): rest += [target, value]
            case .call(let callee, let arguments, _):
                rest.append(callee)
                rest += arguments.expressions
            case .optionalCall(let callee, let arguments, _), .new(let callee, let arguments):
                rest.append(callee)
                rest += arguments
            case .update(let target, _, _): rest.append(target)
            default: return true
            }
        }
        return false
    }

    private mutating func value(_ expression: JSExpression, into result: Destination) throws {
        try checkStack()
        let firstTemporary = nextRegister
        defer { nextRegister = firstTemporary }
        switch expression {
        case _ where expression.staysEvaluated:
            assembler.emit(.evaluate, .register(result.register), .expression(expression))
        case .literal(let value): load(value, into: result.register)
        case .identifier(let identifier):
            let name = resolve(identifier.name)
            if name?.isInitialized == false {
                assembler.emit(.throwUninitialized, .constant(.string(identifier.name)))
            } else if let register = name?.register {
                move(register, into: result.register)
            } else {
                assembler.emit(.getVariable, .register(result.register), variable(identifier.name))
            }
        case .this where node.isArrow: assembler.emit(.getOuterThis, .register(result.register))
        case .this, .assignment, .update(_, _, true):
            move(try operand(expression, scratch: result), into: result.register)
        case .update(.identifier(let identifier), let delta, _):
            postUpdate(identifier.name, by: delta, into: result.register)
        case .update(let target, let delta, _): try postUpdate(target, by: delta, into: result)
        case .conditional: try conditional(expression) { try $0.value($1, into: result) }
        case .unary: try unary(expression, into: result)
        case .binary(_, let operation, _):
            if operation.settlingJump == nil {
                try binary(expression, into: result)
            } else {
                try logical(expression, into: result)
            }
        case .sequence(let items):
            guard let last = items.last else { return load(.undefined, into: result.register) }
            for item in items.dropLast() { try effect(item) }
            try value(last, into: result)
        case .member, .privateMember:
            read(try reference(to: expression, scratch: result), into: result.register)
        case .optionalMember(let object, let key):
            let base = try operand(object, before: key, scratch: result)
            assembler.emit(.jumpIfNullish, .register(base), .label(chainExits[chainExits.count - 1]))
            read(try reference(to: base, key, packed: nil), into: result.register)
        case .optionalPrivateMember(let object, let name):
            let base = try operand(object, scratch: result)
            assembler.emit(.jumpIfNullish, .register(base), .label(chainExits[chainExits.count - 1]))
            read(.privateName(object: base, name), into: result.register)
        case .optionalChain(let chain):
            let exit = assembler.makeLabel()
            let end = assembler.makeLabel()
            chainExits.append(exit)
            try value(chain, into: result)
            chainExits.removeLast()
            assembler.emit(.jump, .label(end))
            assembler.bind(exit)
            assembler.emit(.loadUndefined, .register(result.register))
            assembler.bind(end)
        case .array(let elements): try array(elements, into: result)
        case .object(let properties): try object(properties, into: result)
        case .template(let strings, let substitutions):
            try template(strings, substitutions, into: result)
        case .function(let node): assembler.emit(.newFunction, .register(result.register), .function(node))
        case .regExp(let pattern):
            assembler.emit(.newRegExp, .register(result.register), .pattern(pattern))
        case .call(let callee, let arguments, let position):
            try at(position) { try $0.call(callee, arguments.expressions, into: result) }
        case .optionalCall(let callee, let arguments, let position):
            try at(position) { try $0.call(callee, arguments, isOptional: true, into: result) }
        case .new(let callee, let arguments): try construct(callee, arguments, into: result)
        default: throw Failure.unsupportedSyntax
        }
    }

    /// Runs an expression whose value nothing uses.
    private mutating func effect(_ expression: JSExpression) throws {
        try checkStack()
        let firstTemporary = nextRegister
        defer { nextRegister = firstTemporary }
        switch expression {
        case .literal: break
        case _ where expression.staysEvaluated: _ = try operand(expression)
        case .update(.identifier(let identifier), let delta, _):
            _ = update(identifier.name, by: delta)
        case .update(let target, let delta, _): _ = try update(target, by: delta)
        case .unary(.void, var operand), .unary(.logicalNot, var operand):
            while case .unary(let operation, let inner) = operand,
                operation == .void || operation == .logicalNot
            {
                operand = inner
            }
            try effect(operand)
        case .conditional: try conditional(expression) { try $0.effect($1) }
        case .binary(let left, .logicalAnd, let right), .binary(let left, .logicalOr, let right):
            let end = assembler.makeLabel()
            guard case .binary(_, let operation, _) = expression else { return }
            try jump(to: end, if: left, is: operation == .logicalOr)
            try effect(right)
            assembler.bind(end)
        case .sequence(let items): for item in items { try effect(item) }
        default: _ = try operand(expression)
        }
    }

    private mutating func load(_ value: JSValue, into register: Int) {
        switch value {
        case .undefined: assembler.emit(.loadUndefined, .register(register))
        case .null: assembler.emit(.loadNull, .register(register))
        case .boolean(let value): assembler.emit(value ? .loadTrue : .loadFalse, .register(register))
        default: assembler.emit(.loadConstant, .register(register), .constant(value))
        }
    }

    private mutating func move(_ source: Int, into register: Int) {
        if source != register { assembler.emit(.move, .register(register), .register(source)) }
    }

    /// Compiles the branches of `?:` with `branch`. The length of a chain, which goes on in the last
    /// branch, does not add to the nesting.
    private mutating func conditional(
        _ expression: JSExpression,
        _ branch: (inout JSBytecodeCompiler, JSExpression) throws -> Void
    ) throws {
        let end = assembler.makeLabel()
        var current = expression
        while case .conditional(let condition, let consequent, let alternative) = current {
            let other = assembler.makeLabel()
            try jump(to: other, if: condition, is: false)
            try branch(&self, consequent)
            assembler.emit(.jump, .label(end))
            assembler.bind(other)
            current = alternative
        }
        try branch(&self, current)
        assembler.bind(end)
    }

    /// The operators of a chain such as `a || b || c` do not add to the nesting.
    private mutating func logical(_ expression: JSExpression, into result: Destination) throws {
        var links: [(opcode: JSOpcode, right: JSExpression)] = []
        var first = expression
        while case .binary(let left, let operation, let right) = first, let opcode = operation.settlingJump {
            links.append((opcode, right))
            first = left
        }
        links.reverse()
        // The values in between can use the result only if it is a scratch register.
        let partial = result.isScratch ? result : temporary()
        var value = try operand(first, scratch: partial)
        var next = 0
        while next < links.count {
            // An operand that settles one of several equal operators in a row settles all of them.
            let opcode = links[next].opcode
            let first = next
            while next < links.count, links[next].opcode == opcode { next += 1 }
            let destination = next == links.count ? result : partial
            let end = assembler.makeLabel()
            // A value in another register has to move to the destination.
            var moves: [(source: Int, start: JSBytecodeAssembler.Label)] = []
            for index in first..<next {
                if value == destination.register {
                    assembler.emit(opcode, .register(value), .label(end))
                } else {
                    let known = moves.first { $0.source == value }
                    let start = known?.start ?? assembler.makeLabel()
                    if known == nil { moves.append((value, start)) }
                    assembler.emit(opcode, .register(value), .label(start))
                }
                if index < next - 1 { value = try operand(links[index].right, scratch: partial) }
            }
            try self.value(links[next - 1].right, into: destination)
            for move in moves {
                assembler.emit(.jump, .label(end))
                assembler.bind(move.start)
                self.move(move.source, into: destination.register)
            }
            assembler.bind(end)
            value = destination.register
        }
    }

    /// Repeated operators do not add to the nesting.
    private mutating func unary(_ expression: JSExpression, into result: Destination) throws {
        var opcodes: [JSOpcode] = []
        var operand = expression
        loop: while case .unary(let operation, let inner) = operand, operand.knownNumber == nil {
            switch operation {
            case .delete, .void: break loop
            case .typeof:
                if case .identifier(let identifier) = inner, resolve(identifier.name)?.register == nil {
                    break loop
                }
                opcodes.append(.typeOf)
            case .plus: opcodes.append(.toNumber)
            case .minus: opcodes.append(.negate)
            case .bitwiseNot: opcodes.append(.bitwiseNot)
            // Three are the same as one.
            case .logicalNot:
                if opcodes.suffix(2) == [.not, .not] { opcodes.removeLast() } else { opcodes.append(.not) }
            }
            operand = inner
        }
        guard !opcodes.isEmpty else { return try innerUnary(operand, into: result) }
        let partial = result.isScratch || opcodes.count == 1 ? result : temporary()
        var source = try self.operand(operand, scratch: partial)
        for (index, opcode) in opcodes.reversed().enumerated() {
            let destination = index == opcodes.count - 1 ? result : partial
            assembler.emit(opcode, .register(destination.register), .register(source))
            source = destination.register
        }
    }

    /// A signed number, `void`, `delete` or the `typeof` a name in a record.
    private mutating func innerUnary(_ expression: JSExpression, into result: Destination) throws {
        if let number = expression.knownNumber { return load(.number(number), into: result.register) }
        guard case .unary(let operation, let operand) = expression else { return }
        if operation == .typeof, case .identifier(let identifier) = operand {
            assembler.emit(.typeOfVariable, .register(result.register), variable(identifier.name))
            return
        }
        if operation == .delete {
            switch operand {
            case .member(let object, let key, _):
                let base = try self.operand(object, before: key, scratch: result)
                let name = try self.operand(key)
                assembler.emit(
                    .deleteMember,
                    .register(result.register),
                    .register(base),
                    .register(name)
                )
                return
            default: break
            }
        }
        try effect(operand)
        load(operation == .delete ? .boolean(true) : .undefined, into: result.register)
    }

    /// The operators of a chain such as `a + b - c` do not add to the nesting.
    private mutating func binary(_ expression: JSExpression, into result: Destination) throws {
        var steps: [(operation: JSBinaryOperator, right: JSExpression)] = []
        var first = expression
        while case .binary(let left, let operation, let right) = first, JSOpcode(operation) != nil {
            steps.append((operation, right))
            first = left
        }
        steps.reverse()
        var left = try operand(first, before: steps[0].right, scratch: result)
        // The values in between can use the result only if it is a scratch register.
        let partial = result.isScratch || steps.count == 1 ? result : temporary()
        for (index, step) in steps.enumerated() {
            let destination = index == steps.count - 1 ? result : partial
            try combine(left, step.operation, step.right, into: destination.register)
            left = destination.register
        }
    }

    /// Applies an operator whose left operand is in a register.
    private mutating func combine(
        _ left: Int,
        _ operation: JSBinaryOperator,
        _ right: JSExpression,
        into register: Int
    ) throws {
        if let number = right.knownNumber, let opcode = JSOpcode(number: operation) {
            assembler.emit(opcode, .register(register), .register(left), .constant(.number(number)))
            return
        }
        guard let opcode = JSOpcode(operation) else { throw Failure.unsupportedSyntax }
        let firstTemporary = nextRegister
        defer { nextRegister = firstTemporary }
        let second = try operand(right)
        assembler.emit(opcode, .register(register), .register(left), .register(second))
    }

    // MARK: Members

    /// Evaluates the object and key of a member. `siblings` run before the reference is used.
    private mutating func reference(
        to target: JSExpression,
        before sibling: JSExpression = .literal(.undefined),
        scratch: Destination? = nil,
        convertsKey: Bool = false
    ) throws -> Reference {
        switch target {
        case .member(let object, let key, let packed):
            let base = try operand(object, before: key, sibling, scratch: scratch)
            return try reference(to: base, key, packed: packed, before: sibling, convertsKey: convertsKey)
        case .privateMember(let object, let name):
            return .privateName(object: try operand(object, before: sibling, scratch: scratch), name)
        default: throw Failure.unsupportedSyntax
        }
    }

    private mutating func reference(
        to object: Int,
        _ key: JSExpression,
        packed: PackedASCII?,
        before sibling: JSExpression = .literal(.undefined),
        convertsKey: Bool = false
    ) throws -> Reference {
        if case .literal(.string(let name)) = key {
            let packed = packed ?? name.packedASCII
            // Some kinds of objects have a property under a canonical number without storing it, or lack
            // it without looking at their prototype, so no cache is used for one.
            if !JSObject.isCanonicalNumber(name, packed) { return .named(object: object, name, packed) }
        }
        var register = try operand(key, before: sibling)
        if convertsKey, !key.isLiteral {
            let converted = temporary().register
            assembler.emit(
                .toPropertyKey,
                .register(converted),
                .register(object),
                .register(register)
            )
            register = converted
        }
        return .element(object: object, key: register)
    }

    private mutating func read(_ reference: Reference, into register: Int) {
        switch reference {
        case .named(let object, let name, let packed):
            assembler.emit(
                name == "length" ? .getLength : .getNamed,
                .register(register),
                .register(object),
                .name(name, packed),
                .cache
            )
        case .element(let object, let key):
            assembler.emit(.getElement, .register(register), .register(object), .register(key))
        case .privateName(let object, let name):
            assembler.emit(.getPrivate, .register(register), .register(object), .constant(.string(name)))
        }
    }

    private mutating func write(_ register: Int, to reference: Reference) {
        switch reference {
        case .named(let object, let name, let packed):
            assembler.emit(.setNamed, .register(object), .name(name, packed), .register(register), .cache)
        case .element(let object, let key):
            assembler.emit(.setElement, .register(object), .register(key), .register(register))
        case .privateName(let object, let name):
            assembler.emit(.setPrivate, .register(object), .constant(.string(name)), .register(register))
        }
    }

    /// Assigns a value to a member and returns the register that has it.
    private mutating func assign(
        _ value: JSExpression,
        _ operation: JSAssignmentOperator,
        to target: JSExpression,
        scratch: Destination?
    ) throws -> Int {
        if operation == .assign {
            let reference = try reference(to: target, before: value)
            let source = try operand(value, scratch: scratch)
            write(source, to: reference)
            return source
        }
        let reference = try reference(to: target, before: value, convertsKey: true)
        let result = if let scratch, scratch.isScratch { scratch } else { temporary() }
        read(reference, into: result.register)
        if let binary = operation.binary {
            try combine(result.register, binary, value, into: result.register)
            write(result.register, to: reference)
        } else {
            let end = assembler.makeLabel()
            assembler.emit(operation.settlingJump, .register(result.register), .label(end))
            try self.value(value, into: result)
            write(result.register, to: reference)
            assembler.bind(end)
        }
        return result.register
    }

    /// Adds `delta` to a member and returns the register that has the new value.
    private mutating func update(
        _ target: JSExpression,
        by delta: Double,
        scratch: Destination? = nil
    ) throws -> Int {
        let reference = try reference(to: target, convertsKey: true)
        let result = if let scratch, scratch.isScratch { scratch } else { temporary() }
        read(reference, into: result.register)
        assembler.emit(delta > 0 ? .increment : .decrement, .register(result.register))
        write(result.register, to: reference)
        return result.register
    }

    /// The same, but keeps the converted old value.
    private mutating func postUpdate(
        _ target: JSExpression,
        by delta: Double,
        into result: Destination
    ) throws {
        let reference = try reference(to: target, convertsKey: true)
        let new = temporary().register
        read(reference, into: new)
        let old = result.isScratch ? result : temporary()
        assembler.emit(delta > 0 ? .postIncrement : .postDecrement, .register(old.register), .register(new))
        write(new, to: reference)
        move(old.register, into: result.register)
    }

    // MARK: Calls

    /// Compiles an expression that has a source position of its own.
    private mutating func at(
        _ position: JSSourcePosition?,
        _ compile: (inout JSBytecodeCompiler) throws -> Void
    ) rethrows {
        guard let position else { return try compile(&self) }
        let enclosing = assembler.position
        assembler.position = assembler.makePosition(position)
        try compile(&self)
        assembler.position = enclosing
    }

    /// The function and the receiver of a call are the first registers of its window.
    private mutating func call(
        _ callee: JSExpression,
        _ arguments: [JSExpression],
        isOptional: Bool = false,
        into result: Destination
    ) throws {
        let function = register()
        let receiver = register()
        let hasReceiver = try self.callee(callee, function, receiver)
        // The arguments follow the receiver, where the callee can have had temporary values.
        nextRegister = receiver + 1
        if isOptional {
            assembler.emit(.jumpIfNullish, .register(function), .label(chainExits[chainExits.count - 1]))
        }
        if arguments.contains(where: \.isSpread) {
            if !hasReceiver { assembler.emit(.loadUndefined, .register(receiver)) }
            try array(arguments, into: temporary())
            return enter(.callWithSpread, callee, window: function, 1, into: result)
        }
        if arguments.count == 2 || arguments.count == 3,
            case .member(_, .literal(.string("apply")), _) = callee,
            case .array(let elements)? = arguments.last,
            elements.allSatisfy({ $0?.isSpread == false })
        {
            _ = try window(Array(arguments.dropLast()))
            _ = try window(elements.compactMap(\.self))
            return enter(
                arguments.count == 2 ? .applyElements : .applyElementsTo,
                callee,
                window: function,
                arguments.count - 1 + elements.count,
                into: result
            )
        }
        let end = assembler.makeLabel()
        if arguments.count == 1, case .regExp(let pattern) = arguments[0],
            case .member(_, .literal(.string("match")), _) = callee
        {
            assembler.emit(
                .matchPattern,
                .register(result.register),
                .register(function),
                .count(2),
                .pattern(pattern),
                .label(end)
            )
        }
        _ = try window(arguments)
        enter(hasReceiver ? .callMethod : .call, callee, window: function, arguments.count, into: result)
        assembler.bind(end)
    }

    private mutating func construct(
        _ callee: JSExpression,
        _ arguments: [JSExpression],
        into result: Destination
    ) throws {
        let constructor = temporary()
        let firstArgument = register() + 1
        try value(callee, into: constructor)
        nextRegister = firstArgument
        let isSpread = arguments.contains(where: \.isSpread)
        if isSpread { try array(arguments, into: temporary()) } else { _ = try window(arguments) }
        enter(
            isSpread ? .constructWithSpread : .construct,
            callee,
            window: constructor.register,
            isSpread ? 1 : arguments.count,
            into: result
        )
    }

    private mutating func enter(
        _ opcode: JSOpcode,
        _ callee: JSExpression,
        window: Int,
        _ count: Int,
        into result: Destination
    ) {
        assembler.describeCallee(callee)
        assembler.emit(opcode, .register(result.register), .register(window), .arguments(count))
    }

    /// Stores the function of a call and its receiver. Returns false if it has no receiver, and then leaves
    /// that register as it is.
    private mutating func callee(_ callee: JSExpression, _ function: Int, _ receiver: Int) throws -> Bool {
        let base = Destination(register: receiver, isScratch: true)
        switch callee {
        case .superMember:
            assembler.emit(.evaluateCallee, .register(function), .count(2), .expression(callee))
        case .member(let object, let key, let packed):
            try value(object, into: base)
            read(try reference(to: receiver, key, packed: packed), into: function)
        case .privateMember(let object, let name):
            try value(object, into: base)
            read(.privateName(object: receiver, name), into: function)
        case .optionalMember(let object, let key):
            try value(object, into: base)
            assembler.emit(.jumpIfNullish, .register(receiver), .label(chainExits[chainExits.count - 1]))
            read(try reference(to: receiver, key, packed: nil), into: function)
        case .optionalPrivateMember(let object, let name):
            try value(object, into: base)
            assembler.emit(.jumpIfNullish, .register(receiver), .label(chainExits[chainExits.count - 1]))
            read(.privateName(object: receiver, name), into: function)
        case .optionalChain(let chain):
            // In parentheses the chain ends here, but its last member still provides the receiver.
            let exit = assembler.makeLabel()
            let end = assembler.makeLabel()
            chainExits.append(exit)
            if !(try self.callee(chain, function, receiver)) {
                assembler.emit(.loadUndefined, .register(receiver))
            }
            chainExits.removeLast()
            assembler.emit(.jump, .label(end))
            assembler.bind(exit)
            assembler.emit(.loadUndefined, .register(function))
            assembler.emit(.loadUndefined, .register(receiver))
            assembler.bind(end)
        default:
            try value(callee, into: Destination(register: function, isScratch: true))
            return false
        }
        return true
    }

    // MARK: Literals

    /// Evaluates expressions into registers that follow each other and returns the first one.
    private mutating func window(_ expressions: some Collection<JSExpression>) throws -> Int {
        let first = nextRegister
        for expression in expressions { try value(expression, into: temporary()) }
        return first
    }

    /// A long literal grows in parts of this size, so that its values need few registers.
    private static let longestWindow = 32

    private mutating func array(_ elements: [JSExpression?], into result: Destination) throws {
        // The array and the values that come before the first one that is no plain element.
        var array: Destination?
        var index = 0
        while index < elements.count || array == nil {
            let firstTemporary = nextRegister
            let start = index
            while index < elements.count, index - start < Self.longestWindow,
                let element = elements[index], !element.isSpread
            { index += 1 }
            if index > start || array == nil {
                let isWhole = index == elements.count
                let target = array ?? (result.isScratch || isWhole ? result : temporary())
                let valuesStart = nextRegister
                let window = try window(elements[start..<index].lazy.compactMap(\.self))
                assembler.emit(
                    array == nil ? .newArray : .appendElements,
                    .register(target.register),
                    .register(window),
                    .count(index - start)
                )
                nextRegister = array == nil ? valuesStart : firstTemporary
                array = target
                continue
            }
            guard let array else { continue }
            if case .spread(let operand)? = elements[index] {
                let values = try self.operand(operand)
                assembler.emit(.appendSpread, .register(array.register), .register(values))
                index += 1
            } else {
                while index < elements.count, elements[index] == nil { index += 1 }
                assembler.emit(.appendHoles, .register(array.register), .count(index - start))
            }
            nextRegister = firstTemporary
        }
        if let array { move(array.register, into: result.register) }
    }

    private mutating func object(_ properties: [JSPropertyNode], into result: Destination) throws {
        if let plan = JSObjectPlan(properties) {
            let window = try window(properties.lazy.map(\.value))
            assembler.emit(
                .newObjectFromPlan,
                .register(result.register),
                .register(window),
                .count(plan.count),
                .plan(plan)
            )
            return
        }
        let object = result.isScratch || properties.isEmpty ? result : temporary()
        assembler.emit(.newObject, .register(object.register), .count(properties.count))
        for property in properties {
            let firstTemporary = nextRegister
            if case .computed(let key) = property.key {
                let source = try operand(key)
                let converted = temporary().register
                assembler.emit(
                    .toPropertyKey,
                    .register(converted),
                    .register(object.register),
                    .register(source)
                )
                let value = try operand(property.value)
                assembler.emit(
                    .defineComputedProperty,
                    .register(object.register),
                    .property(property),
                    .register(converted),
                    .register(value)
                )
            } else {
                let value = try operand(property.value)
                assembler.emit(
                    .defineProperty,
                    .register(object.register),
                    .property(property),
                    .register(value)
                )
            }
            nextRegister = firstTemporary
        }
        move(object.register, into: result.register)
    }

    private mutating func template(
        _ strings: [JSString],
        _ substitutions: [JSExpression],
        into result: Destination
    ) throws {
        let text = result.isScratch || substitutions.isEmpty ? result : temporary()
        load(.string(strings.first ?? ""), into: text.register)
        for (index, substitution) in substitutions.enumerated() {
            let firstTemporary = nextRegister
            let value = try operand(substitution)
            assembler.emit(
                .appendSubstitution,
                .register(text.register),
                .register(value),
                .constant(.string(strings[index + 1]))
            )
            nextRegister = firstTemporary
        }
        move(text.register, into: result.register)
    }

    // MARK: Conditions

    private typealias Jump = (label: JSBytecodeAssembler.Label, expected: Bool)

    /// Jumps if the truth of a condition is `expected`, and otherwise goes on. The length of a chain of
    /// logical operators does not add to the nesting.
    private mutating func jump(
        to label: JSBytecodeAssembler.Label,
        if condition: JSExpression,
        is expected: Bool
    ) throws {
        try checkStack()
        let firstTemporary = nextRegister
        defer { nextRegister = firstTemporary }
        /// The right operands that are still to be compiled, the innermost one last. An operator whose
        /// left operand can skip the right one has a label behind it.
        var pending: [(right: JSExpression, target: Jump, end: JSBytecodeAssembler.Label?)] = []
        var current = condition
        var target: Jump = (label, expected)
        while true {
            if case .unary(.logicalNot, let operand) = current {
                current = operand
                target.expected.toggle()
            } else if case .binary(let left, let operation, let right) = current,
                operation == .logicalAnd || operation == .logicalOr
            {
                // Whether the jump needs both operands to have the expected truth.
                if target.expected == (operation == .logicalAnd) {
                    let end = assembler.makeLabel()
                    pending.append((right, target, end))
                    target = (end, !target.expected)
                } else {
                    pending.append((right, target, nil))
                }
                current = left
            } else {
                break
            }
        }
        try jump(to: target.label, ifSimple: current, is: target.expected)
        while let (right, target, end) = pending.popLast() {
            try jump(to: target.label, if: right, is: target.expected)
            if let end { assembler.bind(end) }
        }
    }

    /// The same for a condition that is no logical operator.
    private mutating func jump(
        to label: JSBytecodeAssembler.Label,
        ifSimple condition: JSExpression,
        is expected: Bool
    ) throws {
        let firstTemporary = nextRegister
        defer { nextRegister = firstTemporary }
        switch condition {
        case .literal(let value):
            if JSInterpreter.toBoolean(value) == expected { assembler.emit(.jump, .label(label)) }
        case .binary(let left, let operation, let right):
            // A number on the left of a comparison can change sides, because reading it does nothing.
            if let number = left.knownNumber, let mirrored = operation.mirrored,
                let opcode = JSOpcode(jumpIfNumber: mirrored, is: expected)
            {
                let source = try operand(right)
                assembler.emit(opcode, .register(source), .constant(.number(number)), .label(label))
            } else if let number = right.knownNumber,
                let opcode = JSOpcode(jumpIfNumber: operation, is: expected)
            {
                let source = try operand(left)
                assembler.emit(opcode, .register(source), .constant(.number(number)), .label(label))
            } else if let opcode = JSOpcode(jumpIf: operation, is: expected) {
                let first = try operand(left, before: right)
                let second = try operand(right)
                assembler.emit(opcode, .register(first), .register(second), .label(label))
            } else {
                try jump(to: label, ifValueOf: condition, is: expected)
            }
        case .sequence(let items):
            for item in items.dropLast() { try effect(item) }
            try jump(to: label, if: items.last ?? .literal(.undefined), is: expected)
        default: try jump(to: label, ifValueOf: condition, is: expected)
        }
    }

    private mutating func jump(
        to label: JSBytecodeAssembler.Label,
        ifValueOf condition: JSExpression,
        is expected: Bool
    ) throws {
        let value = try operand(condition)
        assembler.emit(expected ? .jumpIfTrue : .jumpIfFalse, .register(value), .label(label))
    }

    // MARK: Assignments

    /// Assigns a value to a name and returns the register that has it.
    private mutating func assign(
        _ value: JSExpression,
        _ operation: JSAssignmentOperator = .assign,
        to identifier: String,
        scratch: Destination? = nil
    ) throws -> Int {
        guard operation == .assign else {
            if let name = resolve(identifier), let register = name.register {
                return try assign(
                    value,
                    operation,
                    to: Variable(name: name, identifier: identifier),
                    register
                )
            }
            return try assign(value, operation, toRecordOf: identifier, scratch: scratch)
        }
        // The length of a chain such as `a = b = c` does not add to the nesting.
        var identifiers = [identifier]
        var value = value
        while case .assignment(.identifier(let next), .assign, let inner) = value {
            identifiers.append(next.name)
            value = inner
        }
        let isSettled = value.runsNoCode { resolve($0)?.register != nil }
        var targets: [Variable] = []
        for identifier in identifiers {
            var target = Variable(name: resolve(identifier), identifier: identifier)
            // The value can declare or delete a name of the code around the function.
            if target.name == nil, !isSettled {
                let reference = register()
                assembler.emit(.resolveVariable, .register(reference), variable(identifier))
                target.reference = reference
            }
            targets.append(target)
        }
        var source: Int
        if let name = targets.last?.name, let register = name.register, name.isInitialized, !name.isConstant {
            try self.value(value, into: Destination(register: register, isScratch: false))
            source = register
            targets.removeLast()
        } else {
            source = try operand(value, scratch: scratch)
        }
        for target in targets.reversed() {
            write(source, to: target)
            if let register = target.name?.register { source = register }
        }
        return source
    }

    private mutating func write(_ register: Int, to variable: Variable) {
        if let name = variable.name, let target = name.register {
            if name.isInitialized, !name.isConstant {
                move(register, into: target)
            } else {
                reject(name, variable.identifier)
            }
        } else if let reference = variable.reference {
            assembler.emit(
                .setResolvedVariable,
                self.variable(variable.identifier),
                .register(reference),
                .register(register)
            )
        } else {
            assembler.emit(.setVariable, self.variable(variable.identifier), .register(register))
        }
    }

    /// An assignment such as `a += b` to a name in a register.
    private mutating func assign(
        _ value: JSExpression,
        _ operation: JSAssignmentOperator,
        to variable: Variable,
        _ register: Int
    ) throws -> Int {
        guard let name = variable.name, name.isInitialized else {
            write(register, to: variable)
            return register
        }
        guard let binary = operation.binary else {
            let end = assembler.makeLabel()
            assembler.emit(operation.settlingJump, .register(register), .label(end))
            if name.isConstant {
                write(try operand(value), to: variable)
            } else {
                try self.value(value, into: Destination(register: register, isScratch: false))
            }
            assembler.bind(end)
            return register
        }
        let old = try preserved(register, from: value)
        let new = name.isConstant ? self.register() : register
        try combine(old, binary, value, into: new)
        write(new, to: variable)
        return register
    }

    /// The same for a name in a record.
    private mutating func assign(
        _ value: JSExpression,
        _ operation: JSAssignmentOperator,
        toRecordOf identifier: String,
        scratch: Destination?
    ) throws -> Int {
        let result = if let scratch, scratch.isScratch { scratch } else { temporary() }
        var target = Variable(name: resolve(identifier), identifier: identifier)
        if target.name == nil {
            let reference = register()
            assembler.emit(
                .resolveAndGetVariable,
                .register(result.register),
                .register(reference),
                variable(identifier)
            )
            target.reference = reference
        } else {
            assembler.emit(.getVariable, .register(result.register), variable(identifier))
        }
        if let binary = operation.binary {
            try combine(result.register, binary, value, into: result.register)
            write(result.register, to: target)
        } else {
            let end = assembler.makeLabel()
            assembler.emit(operation.settlingJump, .register(result.register), .label(end))
            try self.value(value, into: result)
            write(result.register, to: target)
            assembler.bind(end)
        }
        return result.register
    }

    /// Throws the error for the assignment of a name that has no value yet or cannot get another one.
    private mutating func reject(_ name: Name, _ identifier: String) {
        assembler.emit(
            name.isInitialized ? .throwConstantAssignment : .throwUninitialized,
            .constant(.string(identifier))
        )
    }

    /// Adds `delta` to a name and returns the register that has the new value.
    private mutating func update(
        _ identifier: String,
        by delta: Double,
        scratch: Destination? = nil
    ) -> Int {
        guard let name = resolve(identifier), let register = name.register else {
            let result = if let scratch, scratch.isScratch { scratch } else { temporary() }
            assembler.emit(
                delta > 0 ? .incrementVariable : .decrementVariable,
                .register(result.register),
                variable(identifier)
            )
            return result.register
        }
        if name.isInitialized, !name.isConstant {
            assembler.emit(delta > 0 ? .increment : .decrement, .register(register))
        } else {
            if name.isInitialized {
                assembler.emit(.toNumeric, .register(self.register()), .register(register))
            }
            reject(name, identifier)
        }
        return register
    }

    /// The same, but keeps the converted old value.
    private mutating func postUpdate(_ identifier: String, by delta: Double, into result: Int) {
        guard let name = resolve(identifier), let register = name.register else {
            assembler.emit(
                delta > 0 ? .postIncrementVariable : .postDecrementVariable,
                .register(result),
                variable(identifier)
            )
            return
        }
        guard name.isInitialized, !name.isConstant else {
            _ = update(identifier, by: delta)
            return
        }
        assembler.emit(
            delta > 0 ? .postIncrement : .postDecrement,
            .register(result),
            .register(register)
        )
    }
}

extension JSExpression {
    /// The value of a number in the source, with or without a sign.
    fileprivate var knownNumber: Double? {
        switch self {
        case .literal(.number(let number)): number
        case .unary(.minus, .literal(.number(let number))): -number
        default: nil
        }
    }
}

extension JSExpression {
    /// Whether nothing but the evaluation itself happens when the expression runs. `isRegister` tells
    /// which names it can read.
    fileprivate func runsNoCode(_ isRegister: (String) -> Bool) -> Bool {
        switch self {
        case .literal, .function, .regExp: true
        case .identifier(let identifier): isRegister(identifier.name)
        default: false
        }
    }

    fileprivate var isLiteral: Bool {
        if case .literal = self { return true }
        return false
    }
}

extension JSAssignmentOperator {
    /// The instruction that jumps if a logical assignment keeps the old value.
    fileprivate var settlingJump: JSOpcode {
        switch self {
        case .logicalAndAssign: .jumpIfFalse
        case .logicalOrAssign: .jumpIfTrue
        default: .jumpIfNotNullish
        }
    }
}

extension JSBinaryOperator {
    /// The instruction that jumps if the left operand of a logical operator is its result, or nil for
    /// any other operator.
    fileprivate var settlingJump: JSOpcode? {
        switch self {
        case .logicalAnd: .jumpIfFalse
        case .logicalOr: .jumpIfTrue
        case .nullishCoalescing: .jumpIfNotNullish
        default: nil
        }
    }

    /// The operator that gives the same result when the operands change sides.
    fileprivate var mirrored: JSBinaryOperator? {
        switch self {
        case .lessThan: .greaterThan
        case .greaterThan: .lessThan
        case .lessThanOrEqual: .greaterThanOrEqual
        case .greaterThanOrEqual: .lessThanOrEqual
        case .strictlyEqual, .strictlyNotEqual: self
        default: nil
        }
    }
}

extension JSOpcode {
    /// The instruction that stores the result of an operator, or nil for one that does not always
    /// evaluate its right operand.
    fileprivate init?(_ operation: JSBinaryOperator) {
        switch operation {
        case .add: self = .add
        case .subtract: self = .subtract
        case .multiply: self = .multiply
        case .divide: self = .divide
        case .remainder: self = .remainder
        case .power: self = .power
        case .bitwiseAnd: self = .bitwiseAnd
        case .bitwiseOr: self = .bitwiseOr
        case .bitwiseXor: self = .bitwiseXor
        case .leftShift: self = .leftShift
        case .rightShift: self = .rightShift
        case .unsignedRightShift: self = .unsignedRightShift
        case .lessThan: self = .less
        case .greaterThan: self = .greater
        case .lessThanOrEqual: self = .lessOrEqual
        case .greaterThanOrEqual: self = .greaterOrEqual
        case .strictlyEqual: self = .strictlyEqual
        case .strictlyNotEqual: self = .strictlyNotEqual
        case .looselyEqual: self = .looselyEqual
        case .looselyNotEqual: self = .looselyNotEqual
        case .instanceOf: self = .instanceOf
        case .inOperator: self = .isIn
        case .logicalAnd, .logicalOr, .nullishCoalescing: return nil
        }
    }

    /// The same for a number on the right, or nil if there is no such instruction.
    fileprivate init?(number operation: JSBinaryOperator) {
        switch operation {
        case .add: self = .addNumber
        case .subtract: self = .subtractNumber
        case .multiply: self = .multiplyNumber
        case .divide: self = .divideNumber
        case .remainder: self = .remainderNumber
        case .bitwiseAnd: self = .bitwiseAndNumber
        case .bitwiseOr: self = .bitwiseOrNumber
        case .bitwiseXor: self = .bitwiseXorNumber
        case .leftShift: self = .leftShiftNumber
        case .rightShift: self = .rightShiftNumber
        case .unsignedRightShift: self = .unsignedRightShiftNumber
        default: return nil
        }
    }

    /// The instruction that jumps if the result of a comparison is `expected`, or nil if there is none.
    fileprivate init?(jumpIf operation: JSBinaryOperator, is expected: Bool) {
        switch operation {
        case .lessThan: self = expected ? .jumpIfLess : .jumpIfNotLess
        case .greaterThan: self = expected ? .jumpIfGreater : .jumpIfNotGreater
        case .lessThanOrEqual: self = expected ? .jumpIfLessOrEqual : .jumpIfNotLessOrEqual
        case .greaterThanOrEqual: self = expected ? .jumpIfGreaterOrEqual : .jumpIfNotGreaterOrEqual
        case .strictlyEqual: self = expected ? .jumpIfStrictlyEqual : .jumpIfStrictlyNotEqual
        case .strictlyNotEqual: self = expected ? .jumpIfStrictlyNotEqual : .jumpIfStrictlyEqual
        default: return nil
        }
    }

    /// The same for a number on the right.
    fileprivate init?(jumpIfNumber operation: JSBinaryOperator, is expected: Bool) {
        switch operation {
        case .lessThan: self = expected ? .jumpIfLessNumber : .jumpIfNotLessNumber
        case .greaterThan: self = expected ? .jumpIfGreaterNumber : .jumpIfNotGreaterNumber
        case .lessThanOrEqual: self = expected ? .jumpIfLessOrEqualNumber : .jumpIfNotLessOrEqualNumber
        case .greaterThanOrEqual:
            self = expected ? .jumpIfGreaterOrEqualNumber : .jumpIfNotGreaterOrEqualNumber
        case .strictlyEqual: self = expected ? .jumpIfStrictlyEqualNumber : .jumpIfStrictlyNotEqualNumber
        case .strictlyNotEqual:
            self = expected ? .jumpIfStrictlyNotEqualNumber : .jumpIfStrictlyEqualNumber
        default: return nil
        }
    }
}
