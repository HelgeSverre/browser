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
        case unsupported(JSEvaluatorReason)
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
        let nameID: JSNameID
        let identifier: String
        /// The register that says where the name was when the assignment began, if it matters.
        var reference: Int?
    }

    /// A statement that `break` or `continue` can name.
    private struct Target {
        let labels: [JSNameID]
        /// Where `break` goes on, or nil if only `continue` can name this.
        let end: JSBytecodeAssembler.Label?
        /// The start of the next iteration, or nil if `continue` cannot name this.
        let next: JSBytecodeAssembler.Label?
        /// Whether a `break` without a label means this statement.
        var isBreakable = false
        /// The number of `records` at its label.
        let recordCount: Int
    }

    /// Where a jump out of statements leads.
    private enum Exit: Equatable {
        case `return`
        /// To a label of the target at a position in `enclosures`.
        case jump(enclosure: Int, toNext: Bool)
    }

    /// Code that a jump out of a statement runs on its way: the `finally` block of a `try` statement, or
    /// the close of an iteration.
    private struct Detour {
        /// The two registers of the `finally` block, or those of the iteration.
        let registers: Int
        /// The register that carries the value of a `return` through.
        let value: Int
        /// The start of the `finally` block, or nil for an iteration.
        let entry: JSBytecodeAssembler.Label?
        /// The number of `records` where its code is.
        let recordCount: Int
        /// The jumps that pass through. A `finally` block numbers them from `firstExit` on. An iteration
        /// has a label for each, where it is closed for that jump.
        var exits: [(exit: Exit, label: JSBytecodeAssembler.Label)] = []

        /// 0 stands for the end of the `try` block and 1 for an error.
        static let firstExit = 2
    }

    /// What a jump out of the code being compiled passes.
    private enum Enclosure {
        case target(Target)
        /// The registers of an iteration that an array pattern takes values from. Only a `return` that
        /// resumes a generator leaves one.
        case pattern(Int)
        /// A position in `detours`.
        case detour(Int)
    }

    /// How a pattern stores its values.
    private enum BindingMode {
        /// Assigns names that exist, and properties.
        case assign
        /// Gives the names of the innermost scope their first values.
        case declare
    }

    /// Where a pattern stores one value. It is found before the value is read.
    private enum PatternTarget {
        case variable(Variable)
        case declaration(JSNameID, String)
        case member(Reference)
        case pattern(JSPattern)
        /// Finding the target has thrown an error.
        case invalid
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
        case privateName(object: Int, JSIdentifier)
        case superNamed(base: Int, receiver: Int, JSString, PackedASCII?)
        case superElement(base: Int, receiver: Int, key: Int)
    }

    /// A member or a call in a chain of them.
    private struct Link {
        let expression: JSExpression
        /// Where its value goes.
        let result: Destination
        /// The first register of the window of a call.
        var function = 0
        /// The temporaries from here on are its own.
        let firstTemporary: Int
        var position: JSBytecodeAssembler.Position?
    }

    private typealias Label = JSBytecodeAssembler.Label

    private struct ScopeEntry {
        let name: JSNameID
        let scope: Int32
        let outer: Int32
        var info: Name
    }

    private struct RecordVariable {
        let name: JSNameID
        let recordDepth: Int32
        let outer: Int32
        let variable: JSBytecodeAssembler.Variable
    }

    private let node: JSFunctionNode
    private let names: JSFunctionNames
    private var localNames: JSLocalNameTable
    private let stackLimit: NativeStackLimit
    /// Whether this function body (excluding nested functions) contains any `with` statement.
    /// When true, all local bindings are placed in environment records so `with` lookups stay exact.
    private let hasAnyWith: Bool
    /// Number of enclosing `with` statements around the code currently being emitted.
    private var withDepth = 0
    private var assembler = JSBytecodeAssembler()
    /// Flat scope stack indexed by `JSNameID`, replacing per-scope dictionaries.
    private var scopeEntries: [ScopeEntry] = []
    private var scopeStarts: [Int] = []
    private var innermost: [Int32] = []
    /// The position in `scopeStarts` of the scope that has the variables of the function.
    private var variableScope = 0
    /// Generation-stamped set of captured `JSNameID`s for the scope currently being lowered.
    private var capturedMarks: [UInt32] = []
    private var capturedStamp: UInt32 = 0
    private var capturedCount = 0
    /// The environment records of the function that are entered here, the innermost one last.
    private var records: [JSBlockEnvironment] = []
    /// Flat stack of environment-record variables keyed by `JSNameID` and record depth.
    private var recordVariables: [RecordVariable] = []
    private var recordVariableStarts: [Int] = [0]
    private var innermostVariable: [Int32] = []
    /// The statements around the code being compiled that a jump can name or has to pass, the innermost
    /// one last.
    private var enclosures: [Enclosure] = []
    private var detours: [Detour] = []
    /// Where the optional chains around the current expression go on without a value, the innermost one
    /// last.
    private var chainExits: [JSBytecodeAssembler.Label] = []
    /// The members and calls of the chains being compiled, those of the innermost chain last.
    private var links: [Link] = []
    /// The register that has `new.target`, unless the function is an arrow function or does not use it.
    private var newTargetRegister: Int?
    /// The register that has the value of the last statement of a program with one, if the caller gets it.
    private var completion: Int?
    /// Whether the code being compiled can run before the constructor of a class that extends another one
    /// has its `this`.
    private var canLackThis = false
    /// Whether the code being compiled is a part of a class, which is stricter than the function.
    private var isInClass = false
    /// The registers of the next resource that the innermost scope with resources declares.
    private var nextResource = 0
    /// Whether disposing of a resource of that scope can take an `await`.
    private var awaitsDisposal = false
    /// The registers up to here belong to names, and those above to temporaries.
    private var nameLimit = 0
    private var nextRegister = 0
    private var registerCount = 0
    /// The steps of the function or loop being compiled: one, and one for each statement that every
    /// run of it reaches in order. The statements in a branch or in an inner loop do not count.
    private var steps = 1

    /// Throws a `Failure` when another engine has to run `node`.
    static func compile(_ node: JSFunctionNode, stackLimit: NativeStackLimit) throws -> JSBytecode {
        if node.usesDirectEval { throw Failure.unsupported(.directEval) }
        if node.kind == .derivedConstructor, node.isDefaultConstructor { return forwardingConstructor(node) }
        guard let names = JSFunctionNames.names(of: node, stackLimit: stackLimit) else {
            throw Failure.stackExhausted
        }
        if names.isOpen { throw Failure.unsupported(.directEval) }
        var compiler = JSBytecodeCompiler(node, names, stackLimit)
        return try compiler.function()
    }

    private init(_ node: JSFunctionNode, _ names: JSFunctionNames, _ stackLimit: NativeStackLimit) {
        self.node = node
        self.names = names
        self.localNames = names.localNames ?? JSLocalNameTable()
        self.stackLimit = stackLimit
        self.hasAnyWith = Self.containsWith(node.body)
    }

    private static func containsWith(_ statements: [JSStatement]) -> Bool {
        for statement in statements where containsWith(statement) { return true }
        return false
    }

    private static func containsWith(_ statement: JSStatement) -> Bool {
        switch statement {
        case .with: return true
        case .located(_, let body), .labeled(_, let body): return containsWith(body)
        case .block(let block): return containsWith(block.statements)
        case .if(_, let consequent, let alternative):
            return containsWith(consequent) || (alternative.map(containsWith) ?? false)
        case .while(_, let body), .doWhile(let body, _): return containsWith(body)
        case .for(let initializer, _, _, let body, _, _):
            return (initializer.map(containsWith) ?? false) || containsWith(body)
        case .forIn(_, _, _, let body, _, _): return containsWith(body)
        case .try(let block, _, let handler, let finalizer):
            return containsWith(block.statements)
                || (handler.map { containsWith($0.statements) } ?? false)
                || (finalizer.map { containsWith($0.statements) } ?? false)
        case .switch(_, let cases, _, _):
            return cases.contains { containsWith($0.body) }
        default: return false
        }
    }

    /// The constructor of a class that extends another one and declares none. A call that enters it puts
    /// the superclass, `new.target` and the arguments into the window of the first instruction.
    private static func forwardingConstructor(_ node: JSFunctionNode) -> JSBytecode {
        var assembler = JSBytecodeAssembler()
        assembler.emit(.superCall, .register(0), .register(0), .arguments(0))
        assembler.emit(.bindThis, .register(0))
        assembler.emit(.loadUndefined, .register(0))
        assembler.emit(.return, .register(0))
        var entry = JSBytecodeEntry()
        entry.isCallable = false
        entry.isConstructor = true
        entry.isDerived = true
        entry.forwardsArguments = true
        return assembler.finish(
            name: node.name ?? node.inferredName,
            strict: true,
            referrer: node.dynamicImportReferrer,
            registerCount: 2,
            parameterCount: 2,
            needsReceiver: true,
            entry: entry
        )
    }

    private func checkStack() throws {
        guard stackLimit.hasSpace else { throw Failure.stackExhausted }
    }

    // MARK: Function

    private mutating func function() throws -> JSBytecode {
        loadCaptured(for: ObjectIdentifier(node))
        var entry = JSBytecodeEntry()
        entry.isCallable = node.kind == .normal
        entry.isConstructor = node.kind != .normal || node.isOrdinaryConstructor
        entry.isDerived = node.kind == .derivedConstructor
        canLackThis = entry.isDerived
        entry.returnsObject = node.returnsObjectWithoutReceiver
        entry.isAsync = node.isAsync && !node.isGenerator
        entry.isGenerator = node.isGenerator
        entry.isAsyncGenerator = node.isAsync && node.isGenerator
        // With parameter expressions the object exists even if the body declares the name again.
        entry.takesArguments =
            node.usesArguments && !node.isArrow && !node.parameters.contains("arguments")
            && (names.separatesBody || !node.declarations.lexicals.contains { $0.name == "arguments" })
        entry.mirrorsParameters =
            entry.takesArguments && !node.strict && node.formals == nil && !node.parameters.isEmpty
            && (names.exposesArguments || changesParameters)
        if entry.mirrorsParameters {
            for name in node.parameters { markCaptured(nameID(of: name)) }
        }
        if hasAnyWith {
            for name in node.parameters { markCaptured(nameID(of: name)) }
            if entry.takesArguments { markCaptured(JSLocalNameTable.argumentsID) }
            if !names.separatesBody {
                for name in node.varNames { markCaptured(nameID(of: name)) }
                for lexical in node.declarations.lexicals { markCaptured(nameID(of: lexical.name)) }
                for function in node.declarations.functions {
                    markCaptured(nameID(of: function.declarationName))
                }
            }
        }
        pushScope()
        var parameterCount = node.parameters.count
        // The register behind those that a call fills.
        var arguments: Int?
        if let formals = node.formals {
            // Each parameter gets its argument in a register, and an array of the others follows. A name
            // that is a parameter on its own stays there. Until its turn in the list it has no value.
            entry.takesRest = formals.last?.isRest == true
            parameterCount = formals.count - (entry.takesRest ? 1 : 0)
            var places: [JSNameID: Int] = [:]
            for (index, formal) in formals.enumerated() {
                let register = register()
                if case .target(.identifier(let identifier)) = formal.element.pattern {
                    places[nameID(of: identifier)] = register
                }
                assert(register == index)
            }
            if entry.takesArguments { arguments = register() }
            for name in node.parameters {
                let id = nameID(of: name)
                guard resolveInCurrentScope(id) == nil else { continue }
                declare(
                    id,
                    isCaptured(id)
                        ? Name(register: nil)
                        : Name(register: places[id] ?? register(), isInitialized: false)
                )
            }
        } else {
            // The last of several parameters with one name provides its value.
            for name in node.parameters {
                let register = register()
                let id = nameID(of: name)
                declare(id, Name(register: isCaptured(id) ? nil : register))
            }
        }
        if entry.takesArguments, arguments == nil { arguments = register() }
        if arguments != nil {
            declare(
                JSLocalNameTable.argumentsID,
                Name(register: isCaptured(JSLocalNameTable.argumentsID) ? nil : arguments)
            )
        }
        // The names of a body with a scope of its own come behind the parameter list.
        let ownVariables = names.separatesBody ? [] : node.varNames
        let ownDeclarations = names.separatesBody ? JSDeclarations() : node.declarations
        for name in ownVariables {
            let id = nameID(of: name)
            guard resolveInCurrentScope(id) == nil else { continue }
            declare(id, Name(register: isCaptured(id) ? nil : register()))
        }
        declare(ownDeclarations.lexicals, ownDeclarations.functions)
        if names.usesNewTarget, !node.isArrow { entry.newTargetRegister = register() }
        newTargetRegister = entry.newTargetRegister
        if node.program?.keepsValue == true { completion = register() }
        nameLimit = nextRegister
        let needsReceiver = !node.isArrow && (node.usesThis || node.usesFunctionObject)
        // What an arrow function gives a constructor is found where the constructor itself is.
        let holdsFunction =
            !node.isArrow && (names.capturesFunction || entry.isDerived && names.capturesThis)
        let holdsReceiver = needsReceiver && (holdsFunction || names.capturesThis)
        var environment: JSFunctionEnvironment?
        if hasCaptured || holdsReceiver {
            // The parameters of a list with expressions have no value before their turn.
            // A variable of the body with the name of one of them is that parameter.
            let late = node.formals == nil ? [] : node.parameters
            let block = enterRecord(
                late.map { JSLexicalName(name: $0, isConstant: false) } + ownDeclarations.lexicals,
                ownDeclarations.functions,
                variables: (node.formals == nil ? node.parameters : [])
                    + ownVariables.filter { !late.contains($0) }
                    + (entry.takesArguments ? ["arguments"] : [])
            )
            environment = JSFunctionEnvironment(
                block: block,
                holdsReceiver: holdsReceiver,
                holdsFunction: holdsFunction
            )
        }
        if let arguments { initialize(JSLocalNameTable.argumentsID, "arguments", arguments) }
        if let formals = node.formals {
            for (index, formal) in formals.enumerated() {
                try element(formal.element, .declare) { $0.move(index, into: $1) }
            }
        } else {
            for (register, name) in node.parameters.enumerated() {
                let id = nameID(of: name)
                if isCaptured(id) { initialize(id, name, register) }
            }
        }
        if names.separatesBody { enterBody() }
        try functions(node.declarations.functions)
        for function in node.program?.functions ?? [] {
            let value = register()
            assembler.emit(.newFunction, .register(value), .function(function))
            let declName = function.declarationName
            try hoist(nameID(of: declName), declName, from: value)
            nextRegister = nameLimit
        }
        if node.isGenerator { assembler.emit(.createGenerator, .count(nextRegister)) }
        try disposing(node.body, node.program?.lexicals ?? node.declarations.lexicals) { compiler in
            for statement in compiler.node.body {
                try compiler.statement(statement)
                if compiler.canLackThis, statement.isSuperCall { compiler.canLackThis = false }
            }
        }
        assembler.position = nil
        if let completion {
            assembler.emit(returnOpcode, .register(completion))
        } else {
            let result = register()
            assembler.emit(.loadUndefined, .register(result))
            assembler.emit(returnOpcode, .register(result))
        }
        return assembler.finish(
            name: node.name ?? node.inferredName,
            strict: node.strict,
            referrer: node.dynamicImportReferrer,
            registerCount: registerCount,
            parameterCount: parameterCount,
            needsReceiver: needsReceiver,
            environment: environment,
            entry: entry,
            entrySteps: steps
        )
    }

    /// Whether a parameter can get another value than its argument.
    private var changesParameters: Bool {
        let functions = node.declarations.functions
        return node.parameters.contains { name in
            if let id = localNames.lookup(name), names.isAssigned(id) { return true }
            return node.varNames.contains(name) || functions.contains { $0.declarationName == name }
        }
    }

    // MARK: Names and registers

    @inline(__always)
    private mutating func nameID(of identifier: JSIdentifier) -> JSNameID {
        localNames.intern(identifier)
    }

    @inline(__always)
    private mutating func nameID(of name: String) -> JSNameID {
        localNames.intern(name)
    }

    @inline(__always)
    private mutating func nameID(of name: JSString) -> JSNameID {
        localNames.intern(name)
    }

    private mutating func loadCaptured(for identity: ObjectIdentifier) {
        capturedStamp &+= 1
        if capturedStamp == 0 {
            capturedMarks.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            capturedStamp = 1
        }
        capturedCount = 0
        for id in names.capturedSlice(for: identity) { markCaptured(id) }
    }

    @inline(__always)
    private mutating func markCaptured(_ id: JSNameID) {
        let index = Int(id)
        if index >= capturedMarks.count {
            let count = max(64, index + 1, capturedMarks.count * 2)
            capturedMarks.append(contentsOf: repeatElement(0, count: count - capturedMarks.count))
        }
        if capturedMarks[index] != capturedStamp {
            capturedMarks[index] = capturedStamp
            capturedCount += 1
        }
    }

    @inline(__always)
    private var hasCaptured: Bool { capturedCount > 0 }

    @inline(__always)
    private func isCaptured(_ id: JSNameID) -> Bool {
        let index = Int(id)
        return index < capturedMarks.count && capturedMarks[index] == capturedStamp
    }

    @inline(__always)
    private func scopeIndex(of name: JSNameID) -> Int {
        let number = Int(name)
        return number < innermost.count ? Int(innermost[number]) - 1 : -1
    }

    @inline(__always)
    private mutating func setInnermost(_ name: JSNameID, to index: Int) {
        let number = Int(name)
        if number >= innermost.count {
            guard index >= 0 else { return }
            let count = max(64, number + 1, innermost.count * 2)
            innermost.append(contentsOf: repeatElement(0, count: count - innermost.count))
        }
        innermost[number] = Int32(index + 1)
    }

    @inline(__always)
    private mutating func pushScope() {
        scopeStarts.append(scopeEntries.count)
    }

    private mutating func popScope() {
        let start = scopeStarts.removeLast()
        for index in (start..<scopeEntries.count).reversed() {
            let entry = scopeEntries[index]
            setInnermost(entry.name, to: Int(entry.outer))
        }
        scopeEntries.removeLast(scopeEntries.count - start)
    }

    private mutating func declare(_ id: JSNameID, _ info: Name) {
        let scope = Int32(scopeStarts.count - 1)
        let existing = scopeIndex(of: id)
        if existing >= 0, scopeEntries[existing].scope == scope {
            scopeEntries[existing].info = info
            return
        }
        scopeEntries.append(ScopeEntry(name: id, scope: scope, outer: Int32(existing), info: info))
        setInnermost(id, to: scopeEntries.count - 1)
    }

    @inline(__always)
    private func resolveInCurrentScope(_ id: JSNameID) -> Name? {
        let index = scopeIndex(of: id)
        guard index >= 0, scopeEntries[index].scope == Int32(scopeStarts.count - 1) else { return nil }
        return scopeEntries[index].info
    }

    @inline(__always)
    private func resolveInVariableScope(_ id: JSNameID) -> Name? {
        var index = scopeIndex(of: id)
        let target = Int32(variableScope)
        while index >= 0 {
            let entry = scopeEntries[index]
            if entry.scope == target { return entry.info }
            if entry.scope < target { return nil }
            index = Int(entry.outer)
        }
        return nil
    }

    @inline(__always)
    private func findRecordVariable(_ id: JSNameID) -> JSBytecodeAssembler.Variable? {
        let number = Int(id)
        guard number < innermostVariable.count else { return nil }
        let index = Int(innermostVariable[number]) - 1
        guard index >= 0 else { return nil }
        let entry = recordVariables[index]
        return entry.recordDepth == Int32(records.count) ? entry.variable : nil
    }

    private mutating func storeRecordVariable(_ id: JSNameID, _ variable: JSBytecodeAssembler.Variable) {
        let number = Int(id)
        if number >= innermostVariable.count {
            let count = max(64, number + 1, innermostVariable.count * 2)
            innermostVariable.append(contentsOf: repeatElement(0, count: count - innermostVariable.count))
        }
        let outer = innermostVariable[number] - 1
        recordVariables.append(
            RecordVariable(name: id, recordDepth: Int32(records.count), outer: outer, variable: variable)
        )
        innermostVariable[number] = Int32(recordVariables.count)
    }

    @inline(__always)
    private mutating func pushRecordVariables() {
        recordVariableStarts.append(recordVariables.count)
    }

    private mutating func popRecordVariables() {
        let start = recordVariableStarts.removeLast()
        for index in (start..<recordVariables.count).reversed() {
            let entry = recordVariables[index]
            innermostVariable[Int(entry.name)] = entry.outer + 1
        }
        recordVariables.removeLast(recordVariables.count - start)
    }

    private mutating func register() -> Int {
        let index = nextRegister
        nextRegister += 1
        registerCount = max(registerCount, nextRegister)
        return index
    }

    private mutating func temporary() -> Destination { Destination(register: register(), isScratch: true) }

    /// Opens the scope of a body that shares no name with its parameter list. A variable with the name
    /// of a parameter starts with the value of the parameter.
    private mutating func enterBody() {
        loadCaptured(for: ObjectIdentifier(node.bodyScopeLayout()))
        if hasAnyWith {
            for name in node.varNames { markCaptured(nameID(of: name)) }
            for lexical in node.declarations.lexicals { markCaptured(nameID(of: lexical.name)) }
            for function in node.declarations.functions {
                markCaptured(nameID(of: function.declarationName))
            }
        }
        nextRegister = nameLimit
        var seen: Set<JSNameID> = []
        var pending: [(id: JSNameID, info: Name)] = []
        var varInfos: [(id: JSNameID, name: String, register: Int?)] = []
        for name in node.varNames {
            let id = nameID(of: name)
            guard seen.insert(id).inserted else { continue }
            let reg = isCaptured(id) ? nil : register()
            varInfos.append((id, name, reg))
            pending.append((id, Name(register: reg, record: records.count)))
        }
        for lexical in node.declarations.lexicals {
            let id = nameID(of: lexical.name)
            seen.insert(id)
            let info =
                isCaptured(id)
                ? Name(register: nil, record: records.count, isConstant: lexical.isConstant)
                : Name(register: register(), isConstant: lexical.isConstant, isInitialized: false)
            pending.append((id, info))
        }
        for function in node.declarations.functions {
            let id = nameID(of: function.declarationName)
            guard seen.insert(id).inserted else { continue }
            let info =
                isCaptured(id)
                ? Name(register: nil, record: records.count)
                : Name(register: register())
            pending.append((id, info))
        }
        nameLimit = nextRegister
        // The values are read before the names of the body hide those of the list.
        var copies: [(id: JSNameID, name: String, value: Int, isCaptured: Bool)] = []
        for info in varInfos {
            guard let parameter = resolve(info.id) else {
                // The parameter list has used the register of a variable that the body alone has.
                if let own = info.register { assembler.emit(.loadUndefined, .register(own)) }
                continue
            }
            if let register = parameter.register {
                if let own = info.register { move(register, into: own) }
                copies.append((info.id, info.name, info.register ?? register, info.register == nil))
            } else {
                let value = info.register ?? register()
                assembler.emit(.getVariable, .register(value), variable(info.id, info.name))
                copies.append((info.id, info.name, value, info.register == nil))
            }
        }
        pushScope()
        for item in pending { declare(item.id, item.info) }
        variableScope = scopeStarts.count - 1
        if hasCaptured {
            let record = enterRecord(
                node.declarations.lexicals,
                node.declarations.functions,
                variables: node.varNames,
                holdsVariables: true
            )
            assembler.emit(.pushScope, .block(record))
        }
        for copy in copies where copy.isCaptured {
            assembler.emit(.initializeVariable, variable(copy.id, copy.name), .register(copy.value))
        }
        nextRegister = nameLimit
    }

    /// Gives the names of the current scope their places. Those marked captured live in the record
    /// that it is about to enter.
    private mutating func declare(_ lexicals: [JSLexicalName], _ functions: [JSFunctionNode]) {
        for lexical in lexicals {
            let id = nameID(of: lexical.name)
            declare(
                id,
                isCaptured(id)
                    ? Name(register: nil, record: records.count, isConstant: lexical.isConstant)
                    : Name(register: register(), isConstant: lexical.isConstant, isInitialized: false)
            )
        }
        for function in functions {
            let id = nameID(of: function.declarationName)
            guard resolveInCurrentScope(id) == nil else { continue }
            declare(
                id,
                isCaptured(id)
                    ? Name(register: nil, record: records.count)
                    : Name(register: register())
            )
        }
    }

    /// Makes the names marked captured those of the innermost record from here on.
    private mutating func enterRecord(
        _ lexicals: [JSLexicalName],
        _ functions: [JSFunctionNode],
        variables: [String] = [],
        holdsVariables: Bool = false
    ) -> JSBlockEnvironment {
        var capturedVariables: [JSIdentifier] = []
        for name in variables {
            let id = nameID(of: name)
            if isCaptured(id) {
                capturedVariables.append(JSIdentifier(name, packed: localNames.packed(of: id)))
            }
        }
        var capturedLexicals: [JSLexicalName] = []
        for lexical in lexicals where isCaptured(nameID(of: lexical.name)) {
            capturedLexicals.append(lexical)
        }
        var capturedFunctions: [String] = []
        for function in functions {
            let name = function.declarationName
            if isCaptured(nameID(of: name)) { capturedFunctions.append(name) }
        }
        let layout = JSEnvironmentLayout(
            variables: capturedVariables,
            lexicals: capturedLexicals,
            functions: capturedFunctions
        )
        let record = JSBlockEnvironment(
            names: layout,
            layout: JSLayoutToken(),
            holdsVariables: holdsVariables
        )
        records.append(record)
        pushRecordVariables()
        return record
    }

    /// Compiles `body` in a new scope, which gets a record if `identity` has captured names.
    private mutating func scoped(
        _ identity: JSLayoutToken,
        _ lexicals: [JSLexicalName],
        _ functions: [JSFunctionNode] = [],
        _ body: (inout JSBytecodeCompiler, _ hasRecord: Bool) throws -> Void
    ) throws {
        loadCaptured(for: ObjectIdentifier(identity))
        if hasAnyWith {
            for lexical in lexicals { markCaptured(nameID(of: lexical.name)) }
            for function in functions { markCaptured(nameID(of: function.declarationName)) }
        }
        pushScope()
        declare(lexicals, functions)
        nameLimit = nextRegister
        let scopeHasRecord = hasCaptured
        if scopeHasRecord {
            assembler.emit(.pushScope, .block(enterRecord(lexicals, functions)))
        }
        try body(&self, scopeHasRecord)
        if scopeHasRecord {
            assembler.emit(.popScope)
            records.removeLast()
            popRecordVariables()
        }
        popScope()
    }

    /// Function declarations take effect when their scope is entered.
    private mutating func functions(_ functions: [JSFunctionNode]) throws {
        for function in functions {
            let firstTemporary = nextRegister
            defer { nextRegister = firstTemporary }
            let name = function.declarationName
            let id = nameID(of: name)
            let register = resolve(id)?.register ?? register()
            assembler.emit(.newFunction, .register(register), .function(function))
            initialize(id, name, register)
        }
    }

    /// Gives the variable of the function the value that a function of a block has in a register.
    private mutating func hoist(_ id: JSNameID, _ name: String, from register: Int) throws {
        guard let variable = resolveInVariableScope(id) else {
            assert(node.program != nil, "a function of a block has a variable")
            assembler.emit(
                .hoistGlobalFunction,
                .name(localNames.string(of: id), localNames.packed(of: id)),
                .register(register)
            )
            return
        }
        if let target = variable.register {
            move(register, into: target)
        } else {
            assembler.emit(
                .hoistFunction,
                .name(localNames.string(of: id), localNames.packed(of: id)),
                .register(register)
            )
        }
    }

    /// A function of a block also becomes the value of the variable with its name when its declaration is
    /// reached.
    private mutating func hoist(_ function: JSFunctionNode) throws {
        guard function.hoistsToVarScope else { return }
        let name = function.declarationName
        let id = nameID(of: name)
        if let register = resolve(id)?.register { return try hoist(id, name, from: register) }
        let value = register()
        assembler.emit(.getVariable, .register(value), variable(id, name))
        try hoist(id, name, from: value)
    }

    /// The name in the innermost scope that has it, or nil for one from outside of the function.
    @inline(__always)
    private func resolve(_ id: JSNameID) -> Name? {
        let index = scopeIndex(of: id)
        return index >= 0 ? scopeEntries[index].info : nil
    }

    /// The operand for a name that lives in a record.
    private mutating func variable(_ id: JSNameID, _ name: String) -> JSBytecodeAssembler.Operand {
        if let known = findRecordVariable(id) { return .variable(known) }
        let packed = localNames.packed(of: id)
        let identifier = JSIdentifier(name, packed: packed)
        var cache = JSEnvironmentCache(packed)
        if withDepth == 0, let packed, let record = resolve(id)?.record, let start = records.last,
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
        storeRecordVariable(id, variable)
        return .variable(variable)
    }

    private mutating func variable(_ identifier: JSIdentifier) -> JSBytecodeAssembler.Operand {
        variable(nameID(of: identifier), identifier.name)
    }

    /// Gives a name of the innermost scope its first value.
    private mutating func initialize(_ id: JSNameID, _ name: String, _ value: Int) {
        if let register = resolve(id)?.register {
            move(value, into: register)
            markInitialized(id)
        } else {
            assembler.emit(.initializeVariable, variable(id, name), .register(value))
        }
    }

    /// The source can use `name` from here on.
    @inline(__always)
    private mutating func markInitialized(_ id: JSNameID) {
        let index = scopeIndex(of: id)
        if index >= 0 { scopeEntries[index].info.isInitialized = true }
    }

    // MARK: Classes

    /// Evaluates the parts of a class that belong to this function: the superclass and the computed keys.
    private mutating func classDefinition(_ node: JSClassNode, into result: Destination) throws {
        let firstTemporary = nextRegister
        defer { nextRegister = firstTemporary }
        // The members find the private names and the name of the class in a record.
        let hasRecord =
            !node.privateNames.isEmpty || node.keepsNameInRecord
            || names.hasCaptured(in: ObjectIdentifier(node.layout))
        let keys = node.members.compactMap { member -> (key: JSExpression, isStatic: Bool)? in
            guard case .computed(let key) = member.key else { return nil }
            return (key, member.isStatic)
        }
        let parts = keys.map(\.key) + (node.heritage.map { [$0] } ?? [])
        // Only these parts are compiled here and can use a name.
        pushScope()
        if !parts.isEmpty, let name = node.name {
            // The name has no value before the class is complete, so nothing here can read it.
            declare(
                nameID(of: name),
                hasRecord
                    ? Name(register: nil, record: records.count, isConstant: true)
                    : Name(register: register(), isConstant: true, isInitialized: false)
            )
        }
        if hasRecord {
            for name in node.environment.names.privateNames where !parts.isEmpty {
                declare(nameID(of: name.identifier), Name(register: nil, record: records.count))
            }
            assembler.emit(.pushScope, .block(node.environment))
            records.append(node.environment)
            pushRecordVariables()
        }
        let needsStrictCode = !self.node.strict && !isInClass && !parts.allSatisfy(\.onlyReads)
        if needsStrictCode {
            assembler.emit(.setStrict, .count(1))
            isInClass = true
        }
        let window = register()
        _ = register()
        if let heritage = node.heritage {
            try value(heritage, into: Destination(register: window, isScratch: true))
        }
        assembler.emit(.beginClass, .register(window), .count(2), .expression(.class(node)))
        for (key, isStatic) in keys {
            let register = register()
            try value(key, into: Destination(register: register, isScratch: true))
            assembler.emit(.classKey, .register(register), .register(register), .count(isStatic ? 1 : 0))
        }
        if needsStrictCode {
            assembler.emit(.setStrict, .count(0))
            isInClass = false
        }
        assembler.emit(
            .finishClass,
            .register(result.register),
            .register(window),
            .count(2 + keys.count),
            .expression(.class(node))
        )
        if hasRecord {
            assembler.emit(.popScope)
            records.removeLast()
            popRecordVariables()
        }
        popScope()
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
    private mutating func statement(_ statement: JSStatement, labels: [JSNameID] = []) throws {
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
        if completion != nil, statement.startsWithoutValue { forgetCompletion() }
        switch statement {
        case .located(let position, let body):
            let enclosing = assembler.position
            assembler.position = assembler.makePosition(position)
            try self.statement(body, labels: labels)
            assembler.position = enclosing
        case .empty, .debugger: break
        case .function(let node): try hoist(node)
        case .expression(let expression):
            if let completion {
                try value(expression, into: Destination(register: completion, isScratch: true))
            } else {
                try effect(expression)
            }
        case .block(let block): try self.block(block)
        case .variable(let kind, let declarators): try variables(kind, declarators)
        case .return(let expression):
            let result: Int
            if let expression {
                result = try operand(expression)
            } else {
                result = register()
                assembler.emit(.loadUndefined, .register(result))
            }
            leave(.return, records: records.count, value: result)
        case .throw(let expression): assembler.emit(.throw, .register(try operand(expression)))
        case .if: try conditional(statement)
        case .while(let condition, let body):
            try loop(labels) { compiler, end, next in
                try compiler.jump(to: end, if: condition, is: false)
                try compiler.iterations(end, next, while: condition) { try $0.statement(body) }
            }
        case .doWhile(let body, let condition):
            try loop(labels) { compiler, end, next in
                try compiler.iterations(end, next, while: condition) { try $0.statement(body) }
            }
        case .for(let initializer, let test, let update, let body, let perIteration, _):
            func compile(_ compiler: inout JSBytecodeCompiler, copiesRecord: Bool) throws {
                if case .expression(let expression)? = initializer {
                    try compiler.effect(expression)
                } else if let initializer {
                    try compiler.statement(initializer)
                }
                if copiesRecord { compiler.assembler.emit(.copyScope) }
                try compiler.loop(labels) { compiler, end, next in
                    if let test { try compiler.jump(to: end, if: test, is: false) }
                    try compiler.iterations(
                        end,
                        next,
                        while: test,
                        update: update,
                        copiesRecord: copiesRecord
                    ) { try $0.statement(body) }
                }
            }
            if let layout = perIteration.first?.layout {
                try scoped(layout, perIteration) { compiler, hasRecord in
                    // Resources are constants, so all iterations can share their record.
                    let resources = initializer.map { [$0] } ?? []
                    let copiesRecord = hasRecord && resources.first?.isResourceDeclaration != true
                    try compiler.disposing(resources, perIteration) {
                        try compile(&$0, copiesRecord: copiesRecord)
                    }
                }
            } else {
                try compile(&self, copiesRecord: false)
            }
        case .break(let label):
            let labelID = label.map { nameID(of: $0) }
            let target = target { $0.end != nil && (labelID.map($0.labels.contains) ?? $0.isBreakable) }
            guard let target else { preconditionFailure("a jump has a target") }
            leave(.jump(enclosure: target, toNext: false), records: records.count)
        case .continue(let label):
            let labelID = label.map { nameID(of: $0) }
            let target = target { $0.next != nil && labelID.map($0.labels.contains) != false }
            guard let target else { preconditionFailure("a jump has a target") }
            leave(.jump(enclosure: target, toNext: true), records: records.count)
        case .labeled(let name, let body):
            let labelID = nameID(of: name)
            let end = assembler.makeLabel()
            enclosures.append(
                .target(Target(labels: [labelID], end: end, next: nil, recordCount: records.count))
            )
            try self.statement(body, labels: labels + [labelID])
            enclosures.removeLast()
            assembler.bind(end)
        case .classDeclaration(let node):
            guard let name = node.name else { return }
            let register = register()
            try classDefinition(node, into: Destination(register: register, isScratch: true))
            initialize(nameID(of: name), name, register)
        case .forIn(let kind, let target, let object, let body, let iteration, let layout):
            try iterate(kind, target, object, body, iteration, layout, labels)
        case .try(let block, let parameter, let handler, let finalizer):
            try attempt(block, parameter, handler, finalizer)
        case .switch(let subject, let cases, let declarations, _):
            try choose(subject, cases, declarations)
        case .with(let object, let body): try withStatement(object, body)
        case .moduleDefault(let expression):
            initialize(nameID(of: "*default*"), "*default*", try operand(expression))
        }
    }

    private mutating func withStatement(_ object: JSExpression, _ body: JSStatement) throws {
        let value = try operand(object)
        assembler.emit(.pushWith, .register(value))
        let sentinel = JSBlockEnvironment(names: JSEnvironmentLayout(), layout: JSLayoutToken())
        records.append(sentinel)
        pushRecordVariables()
        withDepth += 1
        try apart { try $0.statement(body) }
        withDepth -= 1
        assembler.emit(.popScope)
        records.removeLast()
        popRecordVariables()
    }

    /// A statement that has no value of its own yet hides the one of the statement before it.
    private mutating func forgetCompletion() {
        if let completion { assembler.emit(.loadUndefined, .register(completion)) }
    }

    private mutating func block(_ block: JSBlockNode) throws {
        let declarations = block.declarations
        try scoped(declarations.layout, declarations.lexicals, declarations.functions) { compiler, _ in
            try compiler.functions(declarations.functions)
            try compiler.disposing(block.statements, declarations.lexicals) { compiler in
                for statement in block.statements { try compiler.statement(statement) }
            }
        }
    }

    // MARK: Jumps out of statements

    /// The position in `enclosures` of the innermost target that `matches`.
    private func target(where matches: (Target) -> Bool) -> Int? {
        enclosures.lastIndex { enclosure in
            if case .target(let target) = enclosure { return matches(target) }
            return false
        }
    }

    private mutating func leaveRecords(_ count: Int) {
        for _ in 0..<count { assembler.emit(.popScope) }
    }

    /// Jumps out of the innermost `depth` of `enclosures`, or out of all that there are, to where `exit`
    /// leads. The code here has `records` of them entered, and `value` is the register of a `return`.
    ///
    /// The first `finally` block or iteration on the way takes over: the jump goes there, and what follows
    /// it is compiled behind that block or loop, outside of the statements that the jump has left. An
    /// error of that code then runs none of their handlers.
    private mutating func leave(_ exit: Exit, from depth: Int? = nil, records: Int, value: Int? = nil) {
        var last = -1
        if case .jump(let enclosure, _) = exit { last = enclosure }
        var index = depth ?? enclosures.count
        while index - 1 > last {
            index -= 1
            if case .pattern(let registers) = enclosures[index] {
                assembler.emit(.iteratorClose, .register(registers))
            }
            guard case .detour(let position) = enclosures[index] else { continue }
            let detour = detours[position]
            leaveRecords(records - detour.recordCount)
            if let value { move(value, into: detour.value) }
            var number = detour.exits.firstIndex { $0.exit == exit }
            if number == nil {
                number = detour.exits.count
                detours[position].exits.append((exit, assembler.makeLabel()))
            }
            guard let number else { return }
            if let entry = detour.entry {
                load(.number(Double(Detour.firstExit + number)), into: detour.registers)
                assembler.emit(.jump, .label(entry))
            } else {
                assembler.emit(.jump, .label(detours[position].exits[number].label))
            }
            return
        }
        switch exit {
        case .return:
            guard let value else { preconditionFailure("a return has a value") }
            assembler.emit(returnOpcode, .register(value))
        case .jump(let enclosure, let toNext):
            guard case .target(let target) = enclosures[enclosure],
                let label = toNext ? target.next : target.end
            else { preconditionFailure("a jump has a target") }
            leaveRecords(records - target.recordCount)
            assembler.emit(.jump, .label(label))
        }
    }

    /// Compiles a loop whose `break` and `continue` go to the two labels that `compile` gets.
    private mutating func loop(
        _ labels: [JSNameID],
        _ compile: (inout JSBytecodeCompiler, _ end: Label, _ next: Label) throws -> Void
    ) throws {
        let end = assembler.makeLabel()
        let next = assembler.makeLabel()
        let target = Target(
            labels: labels,
            end: end,
            next: next,
            isBreakable: true,
            recordCount: records.count
        )
        enclosures.append(.target(target))
        try compile(&self, end, next)
        enclosures.removeLast()
        assembler.bind(end)
    }

    /// The iterations of a loop from the start of its first one. The condition is compiled again at the
    /// end, so that an iteration takes one jump.
    private mutating func iterations(
        _ end: Label,
        _ next: Label,
        while condition: JSExpression?,
        update: JSExpression? = nil,
        copiesRecord: Bool = false,
        _ body: (inout JSBytecodeCompiler) throws -> Void
    ) throws {
        let start = assembler.makeLabel()
        assembler.bind(start)
        let steps = try apart(body)
        assembler.bind(next)
        if copiesRecord { assembler.emit(.copyScope) }
        if let update { try effect(update) }
        if let condition { try jump(to: end, if: condition, is: false) }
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
        for declarator in declarators {
            if kind.isResource {
                let resource = Destination(register: nextResource, isScratch: true)
                try value(declarator.initializer ?? .literal(.undefined), into: resource)
                hold(kind)
                initialize(nameID(of: declarator.name), declarator.name, resource.register)
                continue
            }
            if let pattern = declarator.pattern {
                let firstTemporary = nextRegister
                let source = try operand(declarator.initializer ?? .literal(.undefined))
                try destructure(pattern, from: source, kind == .var ? .assign : .declare)
                nextRegister = firstTemporary
                continue
            }
            if kind == .var {
                let firstTemporary = nextRegister
                if let value = declarator.initializer {
                    _ = try assign(value, to: nameID(of: declarator.name), declarator.name)
                }
                nextRegister = firstTemporary
                continue
            }
            let firstTemporary = nextRegister
            defer { nextRegister = firstTemporary }
            let id = nameID(of: declarator.name)
            var source = resolve(id)?.register
            if let register = source {
                let value = declarator.initializer ?? .literal(.undefined)
                try self.value(value, into: Destination(register: register, isScratch: true))
            } else {
                source = try operand(declarator.initializer ?? .literal(.undefined))
            }
            if let source { initialize(id, declarator.name, source) }
        }
    }

    // MARK: Iteration

    /// Enters a record again that the code has left before.
    private mutating func enter(_ record: JSBlockEnvironment) {
        records.append(record)
        pushRecordVariables()
        assembler.emit(.pushScope, .block(record))
    }

    private mutating func leaveRecord() {
        assembler.emit(.popScope)
        records.removeLast()
        popRecordVariables()
    }

    /// `for…of` and `for…in`. The names that the loop declares are new in every iteration, and the
    /// expression in front of the loop sees them without values.
    private mutating func iterate(
        _ kind: JSVariableKind?,
        _ target: JSPattern,
        _ object: JSExpression,
        _ body: JSStatement,
        _ iteration: JSIterationKind,
        _ layout: JSLayoutToken,
        _ labels: [JSNameID]
    ) throws {
        let isOf = iteration != .in
        let isAsync = iteration == .awaitOf
        let isLexical = kind != nil && kind != .var
        let lexicals =
            isLexical
            ? target.boundNames.map { JSLexicalName(name: $0, isConstant: kind?.isConstant == true) } : []
        loadCaptured(for: ObjectIdentifier(layout))
        if hasAnyWith {
            for lexical in lexicals { markCaptured(nameID(of: lexical.name)) }
        }
        pushScope()
        declare(lexicals, [])
        defer { popScope() }
        nameLimit = nextRegister
        var record: JSBlockEnvironment?
        if hasCaptured {
            var capturedLexicals: [JSLexicalName] = []
            for lexical in lexicals where isCaptured(nameID(of: lexical.name)) {
                capturedLexicals.append(lexical)
            }
            let layout = JSEnvironmentLayout(lexicals: capturedLexicals)
            record = JSBlockEnvironment(names: layout, layout: JSLayoutToken())
        }

        if let record { enter(record) }
        let subject = try operand(object)
        let registers = register()
        _ = register()
        assembler.emit(
            isAsync ? .getAsyncIterator : isOf ? .getIterator : .forInStart,
            .register(registers),
            .register(subject)
        )
        if record != nil { leaveRecord() }

        // A name in a register gets the value of each iteration directly.
        var item: Int?
        var itemID: JSNameID?
        let mode = isLexical ? BindingMode.declare : .assign
        if case .target(.identifier(let identifier)) = target {
            let id = nameID(of: identifier)
            if let name = resolve(id), let register = name.register,
                isLexical || name.isInitialized && !name.isConstant
            {
                item = register
                itemID = id
            }
        }
        let value = item ?? register()
        let end = assembler.makeLabel()
        let next = assembler.makeLabel()
        let start = assembler.makeLabel()
        let outer = Target(labels: labels, end: end, next: nil, isBreakable: true, recordCount: records.count)
        enclosures.append(.target(outer))
        var detour: Int?
        if isOf {
            detours.append(
                Detour(registers: registers, value: register(), entry: nil, recordCount: records.count)
            )
            detour = detours.count - 1
            enclosures.append(.detour(detours.count - 1))
        }
        // What an error stores that leaves a loop which waits.
        let completion = isAsync ? register() : 0
        if isAsync { _ = register() }
        let answer = isAsync ? register() : 0
        assembler.bind(start)
        if isAsync {
            assembler.emit(.asyncNext, .register(answer), .register(registers))
            assembler.emit(.await, .register(answer), .count(nextRegister))
            assembler.emit(.iteratorResult, .register(answer), .count(0), .label(end))
            move(answer, into: value)
        } else {
            assembler.emit(
                isOf ? .iteratorNext : .forInNext,
                .register(value),
                .register(registers),
                .label(end)
            )
        }
        let covered = assembler.makeLabel()
        assembler.bind(covered)
        if let record { enter(record) }
        enclosures.append(.target(Target(labels: labels, end: nil, next: next, recordCount: records.count)))
        let hasResource = kind?.isResource == true
        let steps = try disposing(count: hasResource ? 1 : 0, awaits: kind == .awaitUsing) { compiler in
            if let kind, hasResource {
                compiler.move(value, into: compiler.nextResource)
                compiler.hold(kind)
            }
            if let itemID {
                compiler.markInitialized(itemID)
            } else {
                let firstTemporary = compiler.nextRegister
                try compiler.store(value, to: try compiler.target(target, mode), mode)
                compiler.nextRegister = firstTemporary
            }
            return try compiler.apart { try $0.statement(body) }
        }
        enclosures.removeLast()
        assembler.bind(next)
        if record != nil { leaveRecord() }
        assembler.emit(.loop, .label(start), .cost(steps))
        if let detour {
            let uncovered = assembler.makeLabel()
            assembler.bind(uncovered)
            enclosures.removeLast()
            if isAsync {
                closeAfterError(registers, from: covered, to: uncovered, completion, answer)
            } else {
                assembler.addHandler(
                    .close,
                    from: covered,
                    to: uncovered,
                    register: registers,
                    scopeDepth: 0
                )
            }
            // Each jump out of the loop closes the iteration here, where an error of that runs no handler
            // of the loop or of the statements in it.
            for exit in detours[detour].exits {
                assembler.bind(exit.label)
                if isAsync {
                    let closed = assembler.makeLabel()
                    assembler.emit(
                        .asyncClose,
                        .register(answer),
                        .register(registers),
                        .label(closed)
                    )
                    assembler.emit(.await, .register(answer), .count(nextRegister))
                    assembler.emit(.checkClosed, .register(answer), .count(0))
                    assembler.bind(closed)
                } else {
                    assembler.emit(.iteratorClose, .register(registers))
                }
                let carried = exit.exit == .return ? detours[detour].value : nil
                leave(exit.exit, records: records.count, value: carried)
            }
        }
        enclosures.removeLast()
        assembler.bind(end)
    }

    /// Closes an iteration that waits after an error of its loop, and throws the error again. An error of
    /// the closing is ignored.
    private mutating func closeAfterError(
        _ registers: Int,
        from start: Label,
        to end: Label,
        _ completion: Int,
        _ answer: Int
    ) {
        let entry = assembler.makeLabel()
        let ignored = assembler.makeLabel()
        let closed = assembler.makeLabel()
        assembler.bind(entry)
        assembler.addHandler(
            .finally,
            from: start,
            to: end,
            target: entry,
            register: completion,
            scopeDepth: records.count
        )
        assembler.emit(.asyncClose, .register(answer), .register(registers), .label(closed))
        assembler.emit(.await, .register(answer), .count(nextRegister))
        assembler.bind(ignored)
        assembler.addHandler(
            .catch,
            from: entry,
            to: ignored,
            target: closed,
            register: answer,
            scopeDepth: records.count
        )
        assembler.bind(closed)
        assembler.emit(.endFinally, .register(completion))
    }

    // MARK: Try

    private mutating func attempt(
        _ block: JSBlockNode,
        _ parameter: JSPattern?,
        _ handler: JSBlockNode?,
        _ finalizer: JSBlockNode?
    ) throws {
        guard let finalizer else { return try guarded(block, parameter, handler) }
        try finally {
            try $0.guarded(block, parameter, handler)
        } _: { compiler, _ in
            // The value of this block matters only if a jump leaves it.
            let kept = compiler.completion.map { completion in
                let kept = compiler.register()
                compiler.move(completion, into: kept)
                compiler.forgetCompletion()
                return kept
            }
            try compiler.block(finalizer)
            if let kept, let completion = compiler.completion { compiler.move(kept, into: completion) }
        }
    }

    /// A `try` statement up to its `finally` block.
    private mutating func guarded(
        _ block: JSBlockNode,
        _ parameter: JSPattern?,
        _ handler: JSBlockNode?
    ) throws {
        let start = assembler.makeLabel()
        let end = assembler.makeLabel()
        let done = assembler.makeLabel()
        assembler.bind(start)
        try self.block(block)
        assembler.bind(end)
        if let handler {
            assembler.emit(.jump, .label(done))
            let entry = assembler.makeLabel()
            assembler.bind(entry)
            let depth = records.count
            forgetCompletion()
            let caught = try self.handler(handler, parameter)
            assembler.addHandler(
                .catch,
                from: start,
                to: end,
                target: entry,
                register: caught,
                scopeDepth: depth
            )
        }
        assembler.bind(done)
    }

    /// Compiles `body` and a `finally` block that each way out of it goes through. The block is compiled
    /// once. Two registers, which `finalizer` gets, tell the block how it was entered and carry a value
    /// through it, and the code behind the block goes on accordingly.
    private mutating func finally<Value>(
        _ body: (inout JSBytecodeCompiler) throws -> Value,
        _ finalizer: (inout JSBytecodeCompiler, _ registers: Int) throws -> Void
    ) throws -> Value {
        let registers = register()
        let entry = assembler.makeLabel()
        let detour = detours.count
        detours.append(
            Detour(registers: registers, value: register(), entry: entry, recordCount: records.count)
        )
        enclosures.append(.detour(detour))
        let start = assembler.makeLabel()
        assembler.bind(start)
        let value = try body(&self)
        enclosures.removeLast()
        let covered = assembler.makeLabel()
        assembler.bind(covered)
        load(.number(0), into: registers)
        assembler.bind(entry)
        assembler.addHandler(
            .finally,
            from: start,
            to: covered,
            target: entry,
            register: registers,
            scopeDepth: records.count
        )
        try finalizer(&self, registers)
        assembler.emit(.endFinally, .register(registers))
        for (number, exit) in detours[detour].exits.enumerated() {
            let other = assembler.makeLabel()
            assembler.emit(
                .jumpIfStrictlyNotEqualNumber,
                .register(registers),
                .constant(.number(Double(Detour.firstExit + number))),
                .label(other)
            )
            let carried = exit.exit == .return ? detours[detour].value : nil
            leave(exit.exit, records: records.count, value: carried)
            assembler.bind(other)
        }
        return value
    }

    /// Compiles the code of a scope with the names `lexicals` that `statements` declare the resources of.
    /// They are disposed of on each way out.
    private mutating func disposing(
        _ statements: [JSStatement],
        _ lexicals: [JSLexicalName],
        _ body: (inout JSBytecodeCompiler) throws -> Void
    ) throws {
        guard lexicals.contains(where: \.isConstant) else { return try body(&self) }
        var count = 0
        var awaits = false
        for statement in statements where statement.isResourceDeclaration {
            let declared = statement.declaredResources
            count += declared.count
            if declared.awaits { awaits = true }
        }
        try disposing(count: count, awaits: awaits, body)
    }

    private mutating func disposing<Value>(
        count: Int,
        awaits: Bool,
        _ body: (inout JSBytecodeCompiler) throws -> Value
    ) throws -> Value {
        if count == 0 { return try body(&self) }
        let enclosing = (nextResource, awaitsDisposal)
        defer { (nextResource, awaitsDisposal) = enclosing }
        awaitsDisposal = awaits
        if awaits { return try awaitingDisposal(count, body) }
        let resources = register()
        for _ in 1..<(2 * count) { _ = register() }
        nextResource = resources
        // A scope that is entered again starts without resources.
        for index in 0..<count { assembler.emit(.loadUndefined, .register(resources + 2 * index + 1)) }
        return try finally(body) { compiler, registers in
            compiler.assembler.emit(
                .dispose,
                .register(registers),
                .register(resources),
                .count(2 * count)
            )
        }
    }

    /// The same for resources whose disposal can take an `await`. The code of the block takes them one by
    /// one, and an error of a disposal becomes the way in which the block was entered.
    private mutating func awaitingDisposal<Value>(
        _ count: Int,
        _ body: (inout JSBytecodeCompiler) throws -> Value
    ) throws -> Value {
        let window = register()
        for _ in 0..<(1 + 3 * count) { _ = register() }
        nextResource = window + 2
        assembler.emit(.loadFalse, .register(window))
        assembler.emit(.loadFalse, .register(window + 1))
        for index in 0..<count {
            assembler.emit(.loadUndefined, .register(window + 2 + 3 * index + 1))
            assembler.emit(.loadUndefined, .register(window + 2 + 3 * index + 2))
        }
        return try finally(body) { compiler, registers in
            let answer = compiler.register()
            let next = compiler.assembler.makeLabel()
            let waiting = compiler.assembler.makeLabel()
            let waited = compiler.assembler.makeLabel()
            let failed = compiler.assembler.makeLabel()
            let done = compiler.assembler.makeLabel()
            compiler.assembler.bind(next)
            compiler.assembler.emit(
                .disposeNext,
                .register(answer),
                .register(registers),
                .register(window),
                .count(2 + 3 * count),
                .label(done)
            )
            compiler.assembler.bind(waiting)
            compiler.assembler.emit(.await, .register(answer), .count(compiler.nextRegister))
            compiler.assembler.bind(waited)
            compiler.assembler.emit(.loop, .label(next), .cost(1))
            compiler.assembler.bind(failed)
            compiler.assembler.emit(.disposalFailed, .register(registers), .register(answer))
            compiler.assembler.emit(.loop, .label(next), .cost(1))
            compiler.assembler.addHandler(
                .catch,
                from: waiting,
                to: waited,
                target: failed,
                register: answer,
                scopeDepth: compiler.records.count
            )
            compiler.assembler.bind(done)
        }
    }

    /// Finds the method for the value of the next resource, which is in place.
    private mutating func hold(_ kind: JSVariableKind) {
        if awaitsDisposal {
            assembler.emit(
                .getAsyncDisposer,
                .register(nextResource),
                .count(3),
                .count(kind == .awaitUsing ? 1 : 0)
            )
            nextResource += 3
        } else {
            assembler.emit(.getDisposer, .register(nextResource))
            nextResource += 2
        }
    }

    /// Compiles a `catch` block and returns the register that gets the value of the error.
    private mutating func handler(_ block: JSBlockNode, _ parameter: JSPattern?) throws -> Int {
        let lexicals = (parameter?.boundNames ?? []).map { JSLexicalName(name: $0, isConstant: false) }
        // The register is known before the record of the block is entered, because the error arrives
        // in front of that.
        var caught = register()
        var isInPlace = false
        var caughtID: JSNameID?
        if case .target(.identifier(let identifier))? = parameter {
            let id = nameID(of: identifier)
            caughtID = id
            if !hasAnyWith, !names.capturedSlice(for: ObjectIdentifier(block.catchLayout())).contains(id) {
                isInPlace = true
            }
        }
        try scoped(block.catchLayout(), lexicals) { compiler, _ in
            if isInPlace, let id = caughtID, let register = compiler.resolve(id)?.register {
                caught = register
                compiler.markInitialized(id)
            } else if let parameter {
                try compiler.store(caught, to: try compiler.target(parameter, .declare), .declare)
            }
            try compiler.apart { try $0.block(block) }
        }
        return caught
    }

    // MARK: Switch

    private mutating func choose(
        _ subject: JSExpression,
        _ cases: [JSSwitchCase],
        _ declarations: JSDeclarations
    ) throws {
        var value = try operand(subject)
        let numbers = cases.compactMap { $0.test?.knownNumber }
        let isTable =
            numbers.count == cases.count(where: { $0.test != nil }) && !numbers.contains(where: \.isNaN)
        // A test can assign the name that the value is in, and the tests after it compare the old value.
        if !isTable, value >= 0, value < nameLimit {
            let copy = register()
            assembler.emit(.move, .register(copy), .register(value))
            value = copy
        }
        try scoped(declarations.layout, declarations.lexicals, declarations.functions) { compiler, _ in
            try compiler.functions(declarations.functions)
            let end = compiler.assembler.makeLabel()
            let target = Target(
                labels: [],
                end: end,
                next: nil,
                isBreakable: true,
                recordCount: compiler.records.count
            )
            compiler.enclosures.append(.target(target))
            let clauses = cases.map { _ in compiler.assembler.makeLabel() }
            let otherwise = cases.firstIndex { $0.test == nil }.map { clauses[$0] } ?? end
            if isTable {
                compiler.dispatch(
                    value,
                    zip(numbers, cases.indices.filter { cases[$0].test != nil }.map { clauses[$0] }),
                    otherwise
                )
            } else {
                for (index, clause) in cases.enumerated() {
                    guard let test = clause.test else { continue }
                    let firstTemporary = compiler.nextRegister
                    if let number = test.knownNumber {
                        compiler.assembler.emit(
                            .jumpIfStrictlyEqualNumber,
                            .register(value),
                            .constant(.number(number)),
                            .label(clauses[index])
                        )
                    } else {
                        let candidate = try compiler.operand(test)
                        compiler.assembler.emit(
                            .jumpIfStrictlyEqual,
                            .register(value),
                            .register(candidate),
                            .label(clauses[index])
                        )
                    }
                    compiler.nextRegister = firstTemporary
                }
                compiler.assembler.emit(.jump, .label(otherwise))
            }
            for (index, clause) in cases.enumerated() {
                compiler.assembler.bind(clauses[index])
                try compiler.apart {
                    for statement in clause.body {
                        try $0.statement(statement)
                    }
                }
            }
            compiler.enclosures.removeLast()
            compiler.assembler.bind(end)
        }
    }

    /// Jumps to the clause of the number that a register holds. The first of several clauses for one
    /// number is the one that counts.
    private mutating func dispatch(
        _ value: Int,
        _ tests: some Sequence<(Double, Label)>,
        _ otherwise: Label
    ) {
        var entries: [(number: Double, clause: Label)] = []
        var known: Set<Double> = []
        for (number, clause) in tests where known.insert(number).inserted { entries.append((number, clause)) }
        guard !entries.isEmpty else { return assembler.emit(.jump, .label(otherwise)) }
        // A table with an entry for each integer of the range, if that stays in proportion to the tests.
        let integers = entries.compactMap { Int32(exactly: $0.number) }
        if integers.count == entries.count, let low = integers.min(), let high = integers.max(),
            Int(high) - Int(low) < 4 * entries.count + 16
        {
            var clauses = [Label?](repeating: nil, count: Int(high) - Int(low) + 1)
            for (integer, entry) in zip(integers, entries) { clauses[Int(integer) - Int(low)] = entry.clause }
            assembler.emit(
                .switchInteger,
                .register(value),
                .integerTable(low: low, clauses, otherwise: otherwise)
            )
        } else {
            assembler.emit(.switchNumber, .register(value), .numberTable(entries, otherwise: otherwise))
        }
    }

    // MARK: Patterns

    /// `register`, or a copy of it if storing the values of a pattern can change the name that lives there.
    private mutating func stable(_ register: Int, for pattern: JSPattern) -> Int {
        guard register >= 0, register < nameLimit, writes(pattern, register) else { return register }
        let copy = self.register()
        assembler.emit(.move, .register(copy), .register(register))
        return copy
    }

    /// Whether storing the values of a pattern can assign the name in a register.
    private mutating func writes(_ pattern: JSPattern, _ register: Int) -> Bool {
        var rest = [pattern]
        while let pattern = rest.popLast() {
            var elements: [JSPatternElement] = []
            switch pattern {
            case .target(.identifier(let identifier)):
                if resolve(nameID(of: identifier))?.register == register { return true }
            case .target(let expression): if assigns(expression, register) { return true }
            case .object(let properties, let remainder):
                for property in properties {
                    if case .computed(let key) = property.key, assigns(key, register) { return true }
                    elements.append(property.element)
                }
                if let remainder { rest.append(remainder) }
            case .array(let items, let remainder):
                elements += items.compactMap(\.self)
                if let remainder { rest.append(remainder) }
            }
            for element in elements {
                if let initializer = element.initializer, assigns(initializer, register) { return true }
                rest.append(element.pattern)
            }
        }
        return false
    }

    /// Takes the value in a register apart and stores the parts.
    private mutating func destructure(_ pattern: JSPattern, from source: Int, _ mode: BindingMode) throws {
        try checkStack()
        let firstTemporary = nextRegister
        defer { nextRegister = firstTemporary }
        switch pattern {
        case .target: try store(source, to: try target(pattern, mode), mode)
        case .object(let properties, let rest):
            let source = stable(source, for: pattern)
            assembler.emit(.requireObject, .register(source), .count(0))
            // The object for the rest leaves out the keys that the pattern names, which a window holds.
            var keys: Int?
            if rest != nil {
                keys = nextRegister
                for _ in properties { _ = register() }
            }
            for (index, property) in properties.enumerated() {
                let firstTemporary = nextRegister
                defer { nextRegister = firstTemporary }
                switch property.key {
                case .fixed(let name):
                    if let keys { load(.string(name), into: keys + index) }
                    try element(property.element, mode) { compiler, target in
                        let reference = try compiler.reference(
                            to: source,
                            .literal(.string(name)),
                            packed: nil
                        )
                        compiler.read(reference, into: target)
                    }
                case .computed(let expression):
                    let key = try operand(expression)
                    let converted = keys.map { $0 + index } ?? register()
                    assembler.emit(.toPropertyKey, .register(converted), .register(source), .register(key))
                    try element(property.element, mode) { compiler, target in
                        compiler.assembler.emit(
                            .getElement,
                            .register(target),
                            .register(source),
                            .register(converted)
                        )
                    }
                }
            }
            guard let rest, let keys else { return }
            let target = try self.target(rest, mode)
            let remainder = register()
            assembler.emit(
                .restObject,
                .register(remainder),
                .register(source),
                .register(keys),
                .count(properties.count)
            )
            try store(remainder, to: target, mode)
        case .array(let elements, let rest):
            let registers = register()
            _ = register()
            assembler.emit(.getIterator, .register(registers), .register(source))
            let start = assembler.makeLabel()
            let end = assembler.makeLabel()
            assembler.bind(start)
            enclosures.append(.pattern(registers))
            for element in elements {
                guard let element else {
                    let skipped = register()
                    assembler.emit(.iteratorValue, .register(skipped), .register(registers))
                    nextRegister = skipped
                    continue
                }
                try self.element(element, mode) { compiler, target in
                    compiler.assembler.emit(.iteratorValue, .register(target), .register(registers))
                }
            }
            if let rest {
                let target = try self.target(rest, mode)
                let remainder = register()
                assembler.emit(.iteratorRest, .register(remainder), .register(registers))
                try store(remainder, to: target, mode)
            }
            enclosures.removeLast()
            assembler.bind(end)
            // An error in between closes the iteration, unless the iteration itself has failed.
            assembler.addHandler(.close, from: start, to: end, register: registers, scopeDepth: 0)
            assembler.emit(.iteratorClose, .register(registers))
        }
    }

    /// Stores one value of a pattern, or its default. `read` puts the value in the register that it gets.
    private mutating func element(
        _ element: JSPatternElement,
        _ mode: BindingMode,
        read: (inout JSBytecodeCompiler, Int) throws -> Void
    ) throws {
        let firstTemporary = nextRegister
        defer { nextRegister = firstTemporary }
        let target = try self.target(element.pattern, mode)
        // A name in a register gets the value directly, if nothing reads the name in between.
        var value: Int?
        switch target {
        case .declaration(let id, _): value = resolve(id)?.register
        case .variable(let variable):
            if element.initializer == nil, let name = variable.name, name.isInitialized, !name.isConstant {
                value = name.register
            }
        case .member, .pattern, .invalid: break
        }
        let register = value ?? self.register()
        try read(&self, register)
        if let initializer = element.initializer {
            let given = assembler.makeLabel()
            assembler.emit(.jumpIfNotUndefined, .register(register), .label(given))
            try self.value(initializer, into: Destination(register: register, isScratch: true))
            assembler.bind(given)
        }
        try store(register, to: target, mode)
    }

    /// Finds where a pattern stores a value, which happens before the value is read.
    private mutating func target(_ pattern: JSPattern, _ mode: BindingMode) throws -> PatternTarget {
        switch pattern {
        case .target(.identifier(let identifier)):
            let id = nameID(of: identifier)
            if mode == .declare { return .declaration(id, identifier.name) }
            var variable = Variable(name: resolve(id), nameID: id, identifier: identifier.name)
            if variable.name == nil || withDepth > 0 {
                let reference = register()
                assembler.emit(.resolveVariable, .register(reference), self.variable(id, identifier.name))
                variable.reference = reference
            }
            return .variable(variable)
        case .target(.member(let object, let key, let packed)):
            // What runs before the value is stored can assign a name, so the object and the key are
            // copies of any.
            let base = unnamed(try operand(object))
            var reference = Reference.element(object: base, key: 0)
            if case .literal(.string(let name)) = key,
                !JSObject.isCanonicalNumber(name, packed ?? name.packedASCII)
            {
                reference = .named(object: base, name, packed ?? name.packedASCII)
            } else {
                reference = .element(object: base, key: unnamed(try operand(key)))
            }
            assembler.emit(.requireObject, .register(base), .count(1))
            return .member(reference)
        case .target(.privateMember(let object, let name)):
            return .member(.privateName(object: unnamed(try operand(object)), name))
        case .target(.superMember(let key)):
            return .member(try superReference(key, outlivesNames: true))
        case .target(let expression):
            try reject(target: expression)
            return .invalid
        case .object, .array: return .pattern(pattern)
        }
    }

    /// `register`, or a copy of it if a name lives there.
    private mutating func unnamed(_ register: Int) -> Int {
        guard register >= 0, register < nameLimit else { return register }
        let copy = self.register()
        assembler.emit(.move, .register(copy), .register(register))
        return copy
    }

    private mutating func store(_ value: Int, to target: PatternTarget, _ mode: BindingMode) throws {
        switch target {
        case .variable(let variable): write(value, to: variable)
        case .declaration(let id, let name): initialize(id, name, value)
        case .member(let reference): write(value, to: reference)
        case .pattern(let pattern): try destructure(pattern, from: value, mode)
        case .invalid: break
        }
    }

    /// Runs an assignment target that is none, which only a call in code that is not strict can be, and
    /// throws the error for it.
    private mutating func reject(target: JSExpression) throws {
        try effect(target)
        assembler.emit(.throwReferenceError, .constant(.string("invalid assignment target")))
    }

    // MARK: Expressions

    /// The register that has the value of an expression: the one of a name that the expression reads or
    /// assigns, or else the scratch register, or else a new temporary.
    private mutating func operand(_ expression: JSExpression, scratch: Destination? = nil) throws -> Int {
        // An assignment goes on from here without passing `value`.
        try checkStack()
        switch expression {
        case .this: if let this = thisRegister() { return this }
        case .superCall(let arguments): return try superCall(arguments)
        case .newTarget: if let newTargetRegister { return newTargetRegister }
        case .identifier(let identifier):
            if let name = resolve(nameID(of: identifier)), name.isInitialized, let register = name.register {
                return register
            }
        case .assignment(.identifier(let identifier), let operation, let value):
            return try assign(value, operation, to: nameID(of: identifier), identifier.name, scratch: scratch)
        case .update(.identifier(let identifier), let delta, true):
            return update(nameID(of: identifier), identifier.name, by: delta, scratch: scratch)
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

    /// The same for one expression that runs before the operand is used. A list of them is an array, which
    /// the common member would allocate.
    private mutating func operand(
        _ expression: JSExpression,
        ahead sibling: JSExpression,
        scratch: Destination? = nil
    ) throws -> Int {
        try preserved(try operand(expression, scratch: scratch), from: sibling, scratch: scratch)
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
    private mutating func assigns(_ expression: JSExpression, _ register: Int) -> Bool {
        var rest = [expression]
        var visited = 0
        while let expression = rest.popLast() {
            // A long expression is walked to its end only for a name that the function assigns somewhere.
            // Otherwise each level of a deep expression would walk all levels inside it.
            visited += 1
            if visited == 64 {
                var found = false
                for id in names.assignedIDs where resolve(id)?.register == register {
                    found = true
                    break
                }
                if !found { return false }
            }
            switch expression {
            // No other code can reach a name in a register, neither closures nor evaluated syntax.
            case .spread(let operand): rest.append(operand)
            case .literal, .identifier, .this, .function, .regExp, .newTarget, .importMeta: break
            case .unary(_, let operand), .optionalChain(let operand), .superMember(let operand),
                .privateIn(_, let operand),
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
            case .taggedTemplate(let tag, _, let substitutions):
                rest.append(tag)
                rest += substitutions
            case .dynamicImport(let specifier, let options):
                rest.append(specifier)
                if let options { rest.append(options) }
            case .class(let node):
                if let heritage = node.heritage { rest.append(heritage) }
                for case .computed(let key) in node.members.map(\.key) { rest.append(key) }
            case .binary(let left, _, let right): rest += [left, right]
            case .conditional(let condition, let consequent, let alternative):
                rest += [condition, consequent, alternative]
            case .sequence(let items): rest += items
            case .assignment(.identifier(let identifier), _, let value):
                if resolve(nameID(of: identifier))?.register == register { return true }
                rest.append(value)
            case .await(let operand), .yieldStar(let operand): rest.append(operand)
            case .yield(let operand): if let operand { rest.append(operand) }
            case .update(.identifier(let identifier), _, _):
                if resolve(nameID(of: identifier))?.register == register { return true }
            case .assignment(let target, _, let value): rest += [target, value]
            case .call(let callee, let arguments, _):
                rest.append(callee)
                rest += arguments.expressions
            case .superCall(let arguments): rest += arguments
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
        case .literal(let value): load(value, into: result.register)
        case .identifier(let identifier):
            let id = nameID(of: identifier)
            let name = resolve(id)
            if name?.isInitialized == false {
                assembler.emit(.throwUninitialized, .constant(.string(localNames.string(of: id))))
            } else if let register = name?.register {
                move(register, into: result.register)
            } else {
                assembler.emit(.getVariable, .register(result.register), variable(id, identifier.name))
            }
        case .this where readsThisFromRecord: assembler.emit(.getOuterThis, .register(result.register))
        case .newTarget where node.isArrow:
            assembler.emit(.getOuterNewTarget, .register(result.register))
        case .importMeta: assembler.emit(.importMeta, .register(result.register))
        case .this, .newTarget, .superCall, .assignment, .update(_, _, true):
            move(try operand(expression, scratch: result), into: result.register)
        case .update(.identifier(let identifier), let delta, _):
            postUpdate(nameID(of: identifier), identifier.name, by: delta, into: result.register)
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
        case .member, .privateMember, .optionalMember, .optionalPrivateMember, .call, .optionalCall,
            .taggedTemplate:
            try chain(expression, into: result)
        case .superMember(let key):
            read(try superReference(key, scratch: result), into: result.register)
        case .privateIn(let name, let operand):
            assembler.emit(
                .hasPrivate,
                .register(result.register),
                .register(try self.operand(operand, scratch: result)),
                variable(name)
            )
        case .dynamicImport(let specifier, let options):
            let window = try window([specifier] + (options.map { [$0] } ?? []))
            assembler.emit(
                .dynamicImport,
                .register(result.register),
                .register(window),
                .count(options == nil ? 1 : 2)
            )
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
        case .new(let callee, let arguments): try construct(callee, arguments, into: result)
        case .destructure(let pattern, let source):
            // The value of the expression is the one that the pattern takes apart.
            let value = stable(try operand(source, scratch: result), for: pattern)
            try destructure(pattern, from: value, .assign)
            move(value, into: result.register)
        case .yield(let operand):
            let received = result.isScratch ? result : temporary()
            try value(operand ?? .literal(.undefined), into: received)
            let next = assembler.makeLabel()
            if node.isAsync { settle(received.register) }
            assembler.emit(
                node.isAsync ? .yieldAsync : .yield,
                .register(received.register),
                .count(nextRegister),
                .label(next)
            )
            // The value that `return` passes has to settle, and a rejection is thrown at the `yield`.
            if node.isAsync { settle(received.register) }
            returnFromYield(received.register)
            assembler.bind(next)
            move(received.register, into: result.register)
        case .yieldStar(let operand) where node.isAsync: try delegate(operand, into: result)
        case .yieldStar(let operand):
            let received = result.isScratch ? result : temporary()
            let iteration = register()
            _ = register()
            let source = try self.operand(operand, scratch: received)
            nextRegister = iteration + 2
            assembler.emit(.getIterator, .register(iteration), .register(source))
            assembler.emit(.loadUndefined, .register(received.register))
            let next = assembler.makeLabel()
            assembler.emit(
                .yieldStar,
                .register(received.register),
                .register(iteration),
                .count(nextRegister),
                .label(next)
            )
            returnFromYield(received.register)
            assembler.bind(next)
            move(received.register, into: result.register)
        case .await(let operand):
            let received = result.isScratch ? result : temporary()
            try value(operand, into: received)
            settle(received.register)
            move(received.register, into: result.register)
        case .class(let node): try classDefinition(node, into: result)
        case .spread:
            preconditionFailure("the syntax around the expression handles it")
        }
    }

    private var returnOpcode: JSOpcode {
        if node.isAsync { return node.isGenerator ? .returnAsyncGenerator : .returnAsync }
        return node.isGenerator ? .returnGenerator : .return
    }

    /// Replaces the value of a register by what it settles with.
    private mutating func settle(_ register: Int) {
        assembler.emit(.await, .register(register), .count(nextRegister))
    }

    /// Compiles the `yield*` of an async generator. Everything that the iterator returns is waited for, so
    /// its loop is made of instructions that stop the generator one at a time.
    private mutating func delegate(_ operand: JSExpression, into result: Destination) throws {
        let received = (result.isScratch ? result : temporary()).register
        let iteration = register()
        _ = register()
        let operation = register()
        let source = try self.operand(operand, scratch: Destination(register: received, isScratch: true))
        nextRegister = operation + 1
        assembler.emit(.getAsyncIterator, .register(iteration), .register(source))
        assembler.emit(.loadUndefined, .register(received))
        load(.number(JSIteratorOperation.next.delegation), into: operation)
        let start = assembler.makeLabel()
        let missing = assembler.makeLabel()
        let ended = assembler.makeLabel()
        assembler.bind(start)
        assembler.emit(
            .delegate,
            .register(received),
            .register(iteration),
            .register(operation),
            .label(missing)
        )
        settle(received)
        assembler.emit(.iteratorResult, .register(received), .count(1), .label(ended))
        // The generator is resumed here, and passes on how.
        let stopped = assembler.makeLabel()
        let next = assembler.makeLabel()
        let thrown = assembler.makeLabel()
        assembler.bind(stopped)
        assembler.emit(.yieldAsync, .register(received), .count(nextRegister), .label(next))
        settle(received)
        let resumed = assembler.makeLabel()
        assembler.bind(resumed)
        for (label, kind) in [(nil, JSIteratorOperation.return), (next, .next), (thrown, .throw)] {
            if let label { assembler.bind(label) }
            // An error leaves the code of a class as strict as the function is.
            if kind == .throw, isInClass { assembler.emit(.setStrict, .count(1)) }
            load(.number(kind.delegation), into: operation)
            assembler.emit(.loop, .label(start), .cost(1))
        }
        assembler.addHandler(
            .catch,
            from: stopped,
            to: resumed,
            target: thrown,
            register: received,
            scopeDepth: records.count
        )
        // The iterator has no such method. Without a `return` the generator itself returns.
        let returning = JSBytecodeAssembler.Operand.constant(.number(JSIteratorOperation.return.delegation))
        let end = assembler.makeLabel()
        let isThrow = assembler.makeLabel()
        let lacksThrow = assembler.makeLabel()
        assembler.bind(missing)
        assembler.emit(
            .jumpIfStrictlyNotEqualNumber,
            .register(operation),
            returning,
            .label(isThrow)
        )
        settle(received)
        returnFromYield(received)
        assembler.bind(isThrow)
        assembler.emit(.asyncClose, .register(received), .register(iteration), .label(lacksThrow))
        settle(received)
        assembler.emit(.checkClosed, .register(received), .count(0))
        assembler.bind(lacksThrow)
        assembler.emit(.checkClosed, .register(iteration), .count(1))
        assembler.bind(ended)
        assembler.emit(.jumpIfStrictlyNotEqualNumber, .register(operation), returning, .label(end))
        returnFromYield(received)
        assembler.bind(end)
        move(received, into: result.register)
    }

    /// What a generator does at a `yield` where `return` has resumed it.
    private mutating func returnFromYield(_ value: Int) {
        // The statements that a `return` passes are not the parts of a class.
        if isInClass { assembler.emit(.setStrict, .count(0)) }
        leave(.return, records: records.count, value: value)
    }

    /// Runs an expression whose value nothing uses.
    private mutating func effect(_ expression: JSExpression) throws {
        try checkStack()
        let firstTemporary = nextRegister
        defer { nextRegister = firstTemporary }
        switch expression {
        case .literal: break
        case .update(.identifier(let identifier), let delta, _):
            _ = update(nameID(of: identifier), identifier.name, by: delta)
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
                if case .identifier(let identifier) = inner, resolve(nameID(of: identifier))?.register == nil
                {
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
            assembler.emit(.typeOfVariable, .register(result.register), variable(identifier))
            return
        }
        if operation == .delete {
            switch operand {
            case .identifier(let identifier):
                let id = nameID(of: identifier)
                // No declaration of a function can be undone.
                if withDepth == 0, resolve(id) != nil { return load(.boolean(false), into: result.register) }
                assembler.emit(.deleteVariable, .register(result.register), variable(id, identifier.name))
                return
            case .superMember(let key):
                if thisRegister() == nil { assembler.emit(.getOuterThis, .register(register())) }
                try effect(key)
                let message = JSString("a 'super' property cannot be deleted")
                return assembler.emit(.throwReferenceError, .constant(.string(message)))
            case .member(let object, let key, _): return try delete(object, key, into: result)
            case .optionalChain(.member(let object, let key, _)),
                .optionalChain(.optionalMember(let object, let key)):
                // Without an object there is nothing to delete, which counts as done.
                let exit = assembler.makeLabel()
                let end = assembler.makeLabel()
                chainExits.append(exit)
                var isOptional = false
                if case .optionalChain(.optionalMember) = operand { isOptional = true }
                try delete(object, key, isOptional: isOptional, into: result)
                chainExits.removeLast()
                assembler.emit(.jump, .label(end))
                assembler.bind(exit)
                assembler.emit(.loadTrue, .register(result.register))
                assembler.bind(end)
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
        guard let opcode = JSOpcode(operation) else {
            preconditionFailure("\(operation) does not always evaluate its right operand")
        }
        let firstTemporary = nextRegister
        defer { nextRegister = firstTemporary }
        let second = try operand(right)
        assembler.emit(opcode, .register(register), .register(left), .register(second))
    }

    /// Deletes a property. An optional member leaves the chain if there is no object.
    private mutating func delete(
        _ object: JSExpression,
        _ key: JSExpression,
        isOptional: Bool = false,
        into result: Destination
    ) throws {
        let base = try operand(object, ahead: key, scratch: result)
        if isOptional {
            assembler.emit(.jumpIfNullish, .register(base), .label(chainExits[chainExits.count - 1]))
        }
        let name = try operand(key)
        assembler.emit(.deleteMember, .register(result.register), .register(base), .register(name))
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
        case .superMember(let key):
            return try superReference(key, before: sibling, convertsKey: convertsKey)
        default: preconditionFailure("the target is no member")
        }
    }

    /// Evaluates the receiver, the key and the start of the lookup of `super[key]`, in this order. The
    /// base goes into `base` if that is given, and the receiver into `receiver`.
    ///
    /// Out of line, because the callers handle every member, and few are of this kind.
    @inline(never)
    private mutating func superReference(
        _ key: JSExpression,
        before sibling: JSExpression = .literal(.undefined),
        scratch: Destination? = nil,
        base: Int? = nil,
        receiver: Int? = nil,
        convertsKey: Bool = false,
        outlivesNames: Bool = false
    ) throws -> Reference {
        let this: Int
        if let register = thisRegister() {
            this = receiver ?? register
            move(register, into: this)
        } else {
            this = receiver ?? register()
            assembler.emit(.getOuterThis, .register(this))
        }
        let base = base ?? (scratch?.isScratch == true ? scratch?.register : nil) ?? register()
        if case .literal(.string(let name)) = key, !JSObject.isCanonicalNumber(name, name.packedASCII) {
            assembler.emit(.getSuperBase, .register(base))
            return .superNamed(base: base, receiver: this, name, name.packedASCII)
        }
        var name = try operand(key, before: sibling)
        if outlivesNames { name = unnamed(name) }
        assembler.emit(.getSuperBase, .register(base))
        if convertsKey, !key.isLiteral {
            let converted = temporary().register
            assembler.emit(.toPropertyKey, .register(converted), .register(base), .register(name))
            name = converted
        }
        return .superElement(base: base, receiver: this, key: name)
    }

    /// Whether an arrow function around the code or inside of it decides what `this` is there.
    private var readsThisFromRecord: Bool { node.isArrow || canLackThis && names.arrowCallsSuper }

    /// The register that has `this`, or nil if it is only in a record.
    private mutating func thisRegister() -> Int? {
        if readsThisFromRecord { return nil }
        if canLackThis { assembler.emit(.checkThis) }
        return JSBytecode.thisRegister
    }

    /// Compiles `super()` and returns the register that has its value.
    private mutating func superCall(_ arguments: [JSExpression]) throws -> Int {
        let window = register()
        let target = register()
        assembler.emit(.getSuperConstructor, .register(window))
        if let newTargetRegister {
            move(newTargetRegister, into: target)
        } else {
            assembler.emit(.getOuterNewTarget, .register(target))
        }
        let isSpread = arguments.contains(where: \.isSpread)
        if isSpread { try array(arguments, into: temporary()) } else { _ = try self.window(arguments) }
        assembler.emit(
            isSpread ? .superCallWithSpread : .superCall,
            .register(window),
            .register(window),
            .arguments(isSpread ? 1 : arguments.count)
        )
        assembler.emit(node.isArrow ? .bindOuterThis : .bindThis, .register(window))
        nextRegister = window + 1
        return node.isArrow ? window : JSBytecode.thisRegister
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

    /// The same for a target in a chain of assignments, all of which runs before the reference is used.
    /// `assigned` remembers which registers the chain assigns, so that its targets do not each walk it.
    private mutating func reference(
        to target: JSExpression,
        in chain: JSExpression,
        _ assigned: inout [Int: Bool]
    ) throws -> Reference {
        switch target {
        case .member(let object, let key, let packed):
            let base = kept(try operand(object, ahead: key), in: chain, &assigned)
            let reference = try reference(to: base, key, packed: packed)
            guard case .element(let object, let key) = reference else { return reference }
            return .element(object: object, key: kept(key, in: chain, &assigned))
        case .privateMember(let object, let name):
            return .privateName(object: kept(try operand(object), in: chain, &assigned), name)
        case .superMember(let key):
            let reference = try superReference(key)
            guard case .superElement(let base, let receiver, let key) = reference else { return reference }
            return .superElement(base: base, receiver: receiver, key: kept(key, in: chain, &assigned))
        default: preconditionFailure("the target is no member")
        }
    }

    /// `register`, or a copy of it if the chain can assign the name that lives there.
    private mutating func kept(_ register: Int, in chain: JSExpression, _ assigned: inout [Int: Bool]) -> Int
    {
        guard register >= 0, register < nameLimit else { return register }
        let isAssigned = assigned[register] ?? assigns(chain, register)
        assigned[register] = isAssigned
        guard isAssigned else { return register }
        let copy = temporary().register
        assembler.emit(.move, .register(copy), .register(register))
        return copy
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
            assembler.emit(.getPrivate, .register(register), .register(object), variable(name))
        case .superNamed, .superElement: readSuper(reference, into: register)
        }
    }

    /// The operands of an instruction are in an array on the heap where a function has too many of them.
    @inline(never)
    private mutating func readSuper(_ reference: Reference, into register: Int) {
        switch reference {
        case .superNamed(let base, let receiver, let name, let packed):
            assembler.emit(
                .getSuperNamed,
                .register(register),
                .register(base),
                .name(name, packed),
                .register(receiver),
                .cache
            )
        case .superElement(let base, let receiver, let key):
            assembler.emit(
                .getSuper,
                .register(register),
                .register(base),
                .register(key),
                .register(receiver)
            )
        default: preconditionFailure("the member is not one of super")
        }
    }

    private mutating func write(_ register: Int, to reference: Reference) {
        switch reference {
        case .named(let object, let name, let packed):
            assembler.emit(.setNamed, .register(object), .name(name, packed), .register(register), .cache)
        case .element(let object, let key):
            assembler.emit(.setElement, .register(object), .register(key), .register(register))
        case .privateName(let object, let name):
            assembler.emit(.setPrivate, .register(object), variable(name), .register(register))
        case .superNamed(let base, let receiver, let name, _):
            let key = self.register()
            load(.string(name), into: key)
            write(register, to: .superElement(base: base, receiver: receiver, key: key))
        case .superElement(let base, let receiver, let key):
            assembler.emit(
                .setSuper,
                .register(base),
                .register(key),
                .register(receiver),
                .register(register)
            )
        }
    }

    /// Assigns a value to a member and returns the register that has it.
    private mutating func assign(
        _ value: JSExpression,
        _ operation: JSAssignmentOperator,
        to target: JSExpression,
        scratch: Destination?
    ) throws -> Int {
        guard target.isAssignableMember else {
            try reject(target: target)
            return register()
        }
        if operation == .assign {
            guard case .assignment(let second, .assign, _) = value, second.isAssignableMember else {
                let reference = try reference(to: target, before: value)
                let source = try operand(value, scratch: scratch)
                write(source, to: reference)
                return source
            }
            // The length of a chain such as `a.x = b.y = c` does not add to the nesting.
            let chain = value
            var assigned: [Int: Bool] = [:]
            var references = [try reference(to: target, in: chain, &assigned)]
            var value = value
            while case .assignment(let next, .assign, let inner) = value, next.isAssignableMember {
                references.append(try reference(to: next, in: chain, &assigned))
                value = inner
            }
            let source = try operand(value, scratch: scratch)
            for reference in references.reversed() { write(source, to: reference) }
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
        guard target.isAssignableMember else {
            try reject(target: target)
            return register()
        }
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
        guard target.isAssignableMember else { return try reject(target: target) }
        let reference = try reference(to: target, convertsKey: true)
        let new = temporary().register
        read(reference, into: new)
        let old = result.isScratch ? result : temporary()
        assembler.emit(delta > 0 ? .postIncrement : .postDecrement, .register(old.register), .register(new))
        write(new, to: reference)
        move(old.register, into: result.register)
    }

    // MARK: Calls

    /// Compiles a member or a call. The length of a chain such as `a.b(c).d(e)` does not add to the
    /// nesting: its links are listed from the last one to the first, which runs first.
    private mutating func chain(_ expression: JSExpression, into result: Destination) throws {
        let enclosing = assembler.position
        var position = enclosing
        var destination = result
        let last = link(expression, &destination, &position)
        // Most members and calls start from something else, and need no list.
        guard let start = expression.chainStart, start.isLink else {
            try compile(last, from: nil)
            assembler.position = enclosing
            return
        }
        // The links of all chains being compiled share one list.
        let first = links.count
        links.append(last)
        var next = Optional(start)
        while let current = next, current.isLink {
            links.append(link(current, &destination, &position))
            next = current.chainStart
        }
        // The link before each one has left its value where that one starts from.
        var value: Int?
        while links.count > first {
            let link = links.removeLast()
            try compile(link, from: value)
            value = link.result.register
        }
        assembler.position = enclosing
    }

    /// Gives a link of a chain its registers and its source position. `destination` is where its value
    /// goes, and then where the value of the link before it goes.
    private mutating func link(
        _ expression: JSExpression,
        _ destination: inout Destination,
        _ position: inout JSBytecodeAssembler.Position?
    ) -> Link {
        var link = Link(expression: expression, result: destination, firstTemporary: nextRegister)
        switch expression {
        case .call(let callee, _, let site), .optionalCall(let callee, _, let site):
            // A call has a source position of its own, which is also that of what it starts from.
            if let site { position = assembler.makePosition(site) }
            link.function = register()
            let receiver = register()
            destination = Destination(register: callee.isMember ? receiver : link.function, isScratch: true)
        case .taggedTemplate(let tag, _, _):
            link.function = register()
            let receiver = register()
            destination = Destination(register: tag.isMember ? receiver : link.function, isScratch: true)
        case .member(let object, _, _), .optionalMember(let object, _), .privateMember(let object, _),
            .optionalPrivateMember(let object, _):
            if object.isLink, !destination.isScratch { destination = temporary() }
        default: break
        }
        link.position = position
        return link
    }

    /// Compiles one link of a chain. `start` is the register where the link before it has left its
    /// value, or nil for the first link, which evaluates what it starts from.
    private mutating func compile(_ link: Link, from start: Int?) throws {
        let result = link.result
        assembler.position = link.position
        switch link.expression {
        case .member(let object, let key, let packed):
            let base =
                if let start {
                    try preserved(start, from: key, scratch: result)
                } else {
                    try operand(object, ahead: key, scratch: result)
                }
            read(try reference(to: base, key, packed: packed), into: result.register)
        case .optionalMember(let object, let key):
            let base =
                if let start {
                    try preserved(start, from: key, scratch: result)
                } else {
                    try operand(object, ahead: key, scratch: result)
                }
            assembler.emit(.jumpIfNullish, .register(base), .label(chainExits[chainExits.count - 1]))
            read(try reference(to: base, key, packed: nil), into: result.register)
        case .privateMember(let object, let name):
            let base = try start ?? operand(object, scratch: result)
            read(.privateName(object: base, name), into: result.register)
        case .optionalPrivateMember(let object, let name):
            let base = try start ?? operand(object, scratch: result)
            assembler.emit(.jumpIfNullish, .register(base), .label(chainExits[chainExits.count - 1]))
            read(.privateName(object: base, name), into: result.register)
        case .call(let callee, let arguments, _):
            try call(callee, arguments.expressions, link.function, isStarted: start != nil, into: result)
        case .optionalCall(let callee, let arguments, _):
            try call(
                callee,
                arguments,
                isOptional: true,
                link.function,
                isStarted: start != nil,
                into: result
            )
        case .taggedTemplate(let tag, let site, let substitutions):
            try call(tag, substitutions, template: site, link.function, isStarted: start != nil, into: result)
        default: break
        }
        nextRegister = link.firstTemporary
    }

    /// Compiles a call whose window starts at the register `function`. If the call is `isStarted`,
    /// its receiver is in the window, or its function if it has no receiver.
    private mutating func call(
        _ callee: JSExpression,
        _ arguments: [JSExpression],
        isOptional: Bool = false,
        template: JSTemplateSite? = nil,
        _ function: Int,
        isStarted: Bool,
        into result: Destination
    ) throws {
        let receiver = function + 1
        if !isOptional, template == nil, !arguments.contains(where: \.isSpread),
            case .member(let object, .literal(.string(let name)), let packed) = callee,
            name != "length"
        {
            let resolvedPacked = packed ?? name.packedASCII
            let isSpecialApply =
                (arguments.count == 2 || arguments.count == 3) && name == "apply"
                && {
                    if case .array(let elements)? = arguments.last {
                        return elements.allSatisfy({ $0?.isSpread == false })
                    }
                    return false
                }()
            let isSpecialMatch =
                arguments.count == 1 && name == "match"
                && {
                    if case .regExp = arguments[0] { return true }
                    return false
                }()
            if !isSpecialApply, !isSpecialMatch, !JSObject.isCanonicalNumber(name, resolvedPacked),
                arguments.allSatisfy(isPureCallArgument)
            {
                if !isStarted {
                    try value(object, into: Destination(register: receiver, isScratch: true))
                }
                nextRegister = receiver + 1
                _ = try window(arguments)
                assembler.describeCallee(callee)
                assembler.emit(
                    .callNamed,
                    .register(result.register),
                    .register(function),
                    .arguments(arguments.count),
                    .name(name, resolvedPacked),
                    .cache
                )
                return
            }
        }
        let hasReceiver =
            if isStarted {
                try method(callee, function, receiver)
            } else {
                try self.callee(callee, function, receiver)
            }
        // The arguments follow the receiver, where the callee can have had temporary values.
        nextRegister = receiver + 1
        if isOptional {
            assembler.emit(.jumpIfNullish, .register(function), .label(chainExits[chainExits.count - 1]))
        }
        if let template {
            assembler.emit(.templateObject, .register(register()), .template(template))
            _ = try window(arguments)
            let opcode = hasReceiver ? JSOpcode.callMethod : .call
            return enter(opcode, callee, window: function, arguments.count + 1, into: result)
        }
        if arguments.contains(where: \.isSpread) {
            if !hasReceiver { assembler.emit(.loadUndefined, .register(receiver)) }
            let isSingleRawSpread: Bool
            if arguments.count == 1, case .spread(let inner) = arguments[0] {
                try value(inner, into: temporary())
                isSingleRawSpread = true
            } else {
                try array(arguments, into: temporary())
                isSingleRawSpread = false
            }
            return enter(.callWithSpread, callee, window: function, isSingleRawSpread ? 0 : 1, into: result)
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

    /// Whether `expression` evaluates without throwing, mutating state, or observing any getter side effects,
    /// so it may be loaded into the argument window before reading the called method property.
    private func isPureCallArgument(_ expression: JSExpression) -> Bool {
        switch expression {
        case .literal: return true
        case .this: return !readsThisFromRecord && !canLackThis
        case .identifier(let identifier):
            guard let id = localNames.lookup(identifier.name),
                let name = resolve(id), name.register != nil, name.isInitialized
            else {
                return false
            }
            return true
        default: return false
        }
    }

    /// Stores the function of a call and its receiver. Returns false if it has no receiver, and then leaves
    /// that register as it is.
    private mutating func callee(_ callee: JSExpression, _ function: Int, _ receiver: Int) throws -> Bool {
        switch callee {
        case .superMember(let key):
            read(try superReference(key, base: function, receiver: receiver), into: function)
            return true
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
            return true
        default:
            if case .identifier(let identifier) = callee,
                withDepth > 0 || resolve(nameID(of: identifier))?.register == nil
            {
                assembler.emit(
                    .getCallVariable,
                    .register(function),
                    .register(receiver),
                    variable(identifier)
                )
                return true
            }
            let start = callee.isMember ? receiver : function
            if let object = callee.calledObject {
                try value(object, into: Destination(register: start, isScratch: true))
            }
            return try method(callee, function, receiver)
        }
    }

    /// Reads the function of a call from its receiver, which is in place. Returns false for a function
    /// without a receiver, which is in place itself.
    private mutating func method(_ callee: JSExpression, _ function: Int, _ receiver: Int) throws -> Bool {
        switch callee {
        case .member(_, let key, let packed):
            read(try reference(to: receiver, key, packed: packed), into: function)
        case .privateMember(_, let name): read(.privateName(object: receiver, name), into: function)
        case .optionalMember(_, let key):
            assembler.emit(.jumpIfNullish, .register(receiver), .label(chainExits[chainExits.count - 1]))
            read(try reference(to: receiver, key, packed: nil), into: function)
        case .optionalPrivateMember(_, let name):
            assembler.emit(.jumpIfNullish, .register(receiver), .label(chainExits[chainExits.count - 1]))
            read(.privateName(object: receiver, name), into: function)
        default: return false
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
        to id: JSNameID,
        _ identifier: String,
        scratch: Destination? = nil
    ) throws -> Int {
        guard operation == .assign else {
            if let name = resolve(id), let register = name.register {
                return try assign(
                    value,
                    operation,
                    to: Variable(name: name, nameID: id, identifier: identifier),
                    register
                )
            }
            return try assign(value, operation, toRecordOf: id, identifier, scratch: scratch)
        }
        // The length of a chain such as `a = b = c` does not add to the nesting.
        var identifiers: [(id: JSNameID, name: String)] = [(id, identifier)]
        var value = value
        while case .assignment(.identifier(let next), .assign, let inner) = value {
            identifiers.append((nameID(of: next), next.name))
            value = inner
        }
        let isSettled: Bool
        switch value {
        case .literal, .function, .regExp: isSettled = true
        case .identifier(let innerID): isSettled = resolve(nameID(of: innerID))?.register != nil
        default: isSettled = false
        }
        var targets: [Variable] = []
        for entry in identifiers {
            var target = Variable(name: resolve(entry.id), nameID: entry.id, identifier: entry.name)
            // The value can declare or delete a name of the code around the function, or mutate a `with` object.
            if target.name == nil || withDepth > 0, !isSettled {
                let reference = register()
                assembler.emit(.resolveVariable, .register(reference), variable(entry.id, entry.name))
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
                reject(name, variable.nameID)
            }
        } else if let reference = variable.reference {
            assembler.emit(
                .setResolvedVariable,
                self.variable(variable.nameID, variable.identifier),
                .register(reference),
                .register(register)
            )
        } else {
            assembler.emit(
                .setVariable,
                self.variable(variable.nameID, variable.identifier),
                .register(register)
            )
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
        toRecordOf id: JSNameID,
        _ identifier: String,
        scratch: Destination?
    ) throws -> Int {
        let result = if let scratch, scratch.isScratch { scratch } else { temporary() }
        var target = Variable(name: resolve(id), nameID: id, identifier: identifier)
        if target.name == nil || withDepth > 0 {
            let reference = register()
            assembler.emit(
                .resolveAndGetVariable,
                .register(result.register),
                .register(reference),
                variable(id, identifier)
            )
            target.reference = reference
        } else {
            assembler.emit(.getVariable, .register(result.register), variable(id, identifier))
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
    private mutating func reject(_ name: Name, _ id: JSNameID) {
        assembler.emit(
            name.isInitialized ? .throwConstantAssignment : .throwUninitialized,
            .constant(.string(localNames.string(of: id)))
        )
    }

    /// Adds `delta` to a name and returns the register that has the new value.
    private mutating func update(
        _ id: JSNameID,
        _ identifier: String,
        by delta: Double,
        scratch: Destination? = nil
    ) -> Int {
        guard let name = resolve(id), let register = name.register else {
            let result = if let scratch, scratch.isScratch { scratch } else { temporary() }
            assembler.emit(
                delta > 0 ? .incrementVariable : .decrementVariable,
                .register(result.register),
                variable(id, identifier)
            )
            return result.register
        }
        if name.isInitialized, !name.isConstant {
            assembler.emit(delta > 0 ? .increment : .decrement, .register(register))
        } else {
            if name.isInitialized {
                assembler.emit(.toNumeric, .register(self.register()), .register(register))
            }
            reject(name, id)
        }
        return register
    }

    /// The same, but keeps the converted old value.
    private mutating func postUpdate(_ id: JSNameID, _ identifier: String, by delta: Double, into result: Int)
    {
        guard let name = resolve(id), let register = name.register else {
            assembler.emit(
                delta > 0 ? .postIncrementVariable : .postDecrementVariable,
                .register(result),
                variable(id, identifier)
            )
            return
        }
        guard name.isInitialized, !name.isConstant else {
            _ = update(id, identifier, by: delta)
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
    /// Whether this is a value or a property of one, which strict code evaluates like any other.
    fileprivate var onlyReads: Bool {
        switch self {
        case .literal, .identifier, .this, .function: true
        case .member(let object, let key, _): object.onlyReads && key.onlyReads
        default: false
        }
    }

    /// Whether this reads a property, also as the function of a call that gets the object as its receiver.
    fileprivate var isMember: Bool {
        switch self {
        case .member, .privateMember, .optionalMember, .optionalPrivateMember: true
        default: false
        }
    }

    /// Whether this is a member that an assignment can store to.
    fileprivate var isAssignableMember: Bool {
        switch self {
        case .member, .privateMember, .superMember: true
        default: false
        }
    }

    /// Whether this is a member or a call, also one with a template, which `JSBytecodeCompiler.chain` compiles.
    fileprivate var isLink: Bool {
        switch self {
        case .call, .optionalCall, .taggedTemplate: true
        default: isMember
        }
    }

    /// What a member or a call starts from: the object of a member, and for a call the object of the
    /// member that is its function, or else its function. Nil for anything else.
    fileprivate var chainStart: JSExpression? {
        switch self {
        case .call(let callee, _, _), .optionalCall(let callee, _, _), .taggedTemplate(let callee, _, _):
            callee.calledObject
        case .member(let object, _, _), .optionalMember(let object, _), .privateMember(let object, _),
            .optionalPrivateMember(let object, _):
            object
        default: nil
        }
    }

    /// For the function of a call: the expression that the call starts from, which is the object of a
    /// member and else the function. Nil for one that finds its function and receiver in another way.
    fileprivate var calledObject: JSExpression? {
        switch self {
        case .superMember, .optionalChain: nil
        case .member(let object, _, _), .privateMember(let object, _), .optionalMember(let object, _),
            .optionalPrivateMember(let object, _):
            object
        default: self
        }
    }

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
    fileprivate var isLiteral: Bool {
        if case .literal = self { return true }
        return false
    }
}

extension JSStatement {
    /// Whether the value of the statement is `undefined` if no statement in it has one.
    fileprivate var startsWithoutValue: Bool {
        switch self {
        case .if, .while, .doWhile, .for, .forIn, .switch, .try, .with: true
        default: false
        }
    }

    /// The number of names that a declaration of resources has, and whether it is one of `await using`.
    fileprivate var declaredResources: (count: Int, awaits: Bool) {
        var statement = self
        while case .located(_, let body) = statement { statement = body }
        if case .variable(let kind, let declarators) = statement {
            return (declarators.count, kind == .awaitUsing)
        }
        return (0, false)
    }

    /// Whether the statement is a call of `super()`, after which a constructor has its `this`.
    fileprivate var isSuperCall: Bool {
        var statement = self
        while case .located(_, let body) = statement { statement = body }
        if case .expression(.superCall) = statement { return true }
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
